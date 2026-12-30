#!/usr/bin/env bash
# Project Brain — customer-environment upgrade script.
#
# Usage:
#   scripts/upgrade.sh <image-tag>
#   scripts/upgrade.sh v1.4.2
#
# What it does:
#   1. Snapshots the database via pg_dump (the brain repo lives in the
#      customer's GitHub org, so only the DB needs backing up). The
#      postgres-backup sidecar also runs nightly — this is the pre-upgrade
#      snapshot specifically. After a good dump, prunes snapshots older than
#      30 days while always keeping the newest 3.
#   2. Pins IMAGE_TAG and APP_VERSION to the new tag in .env, so /api/health
#      reports the release that runs. Generates GRAPHIFY_MCP_API_KEY when it
#      is missing or blank (an existing key is never changed).
#   3. Optionally verifies the new images with cosign (set COSIGN_VERIFY=true
#      in .env to enable; requires the cosign binary on the host).
#   4. Pulls the requested tag for migrate + web + worker + graphify services.
#   5. Stops the worker, which finishes its active jobs first (up to
#      WORKER_STOP_TIMEOUT seconds, default 900), so the old worker cannot
#      write between the migrations and the restart. A job still running at
#      the timeout is cut, and the new worker runs it again. If the script
#      ends early from here on, it prints how to get the worker back.
#   6. Runs the one-shot `migrate` service. Compose blocks web/worker behind
#      `service_completed_successfully`, so a migration failure aborts the
#      rollout before any traffic hits the new code. On a failure the
#      previous worker is started again, but not if the migrations were
#      interrupted (Ctrl-C, TERM, HUP) or the migrate container may still be
#      running.
#   7. Brings web + worker + sidecar up with the new tag.
#   8. Polls /api/health until readiness=true (DB reachable, migrations
#      applied) or fails after 2 minutes.
#   9. Starts or restarts the nightly router backup (router-backup) when the
#      compose files define it, creating ./backups/omniroute (mode 700) if it
#      is missing. An install from before router-backup existed gets it here.
#      A failure here warns and does not fail the upgrade.
#
# Auto-detects the prod overlay (docker-compose.prod.yml). If present, all
# compose invocations include it.
#
# Rollback: check out the prior release's files (git checkout <prior-tag>)
# and run that release's upgrade.sh with its tag. Newer Compose files can
# name images an older release never published. Releases before local backup
# encryption write plain backups even with BACKUP_AGE_RECIPIENT set, and their
# restore.sh cannot read .age snapshots. Forward-only migrations mean a
# schema-breaking upgrade needs a fix-forward release, not a downgrade —
# but the pre-upgrade snapshot in ./backups/ lets you restore via
# scripts/restore.sh as a last resort.
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: $0 <image-tag>" >&2
  exit 2
fi

NEW_TAG="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -f .env ]; then
  echo "error: .env not found in $REPO_ROOT — run scripts/install.sh first" >&2
  exit 1
fi

# Read required configuration values from .env without sourcing or executing the file.
# The .env file is treated as data, preventing arbitrary command execution (such as custom TLS directives).
pre_upgrade_days_set="${PRE_UPGRADE_BACKUP_KEEP_DAYS+x}"
pre_upgrade_count_set="${PRE_UPGRADE_BACKUP_KEEP_COUNT+x}"
pre_upgrade_days_value="${PRE_UPGRADE_BACKUP_KEEP_DAYS-}"
pre_upgrade_count_value="${PRE_UPGRADE_BACKUP_KEEP_COUNT-}"

parse_env_var() {
  local key="$1"
  local line val
  # An unreadable .env reads as absent keys, but Compose reads .env before defaults (accepted limit).
  # A key name at the start of a line inside a multiline quoted value would count (accepted limit).
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" .env 2>/dev/null | tail -n 1)" || true
  if [ -z "$line" ]; then
    return 1
  fi
  val="${line#*=}"
  if [[ "$val" == \"* ]]; then
    # A quoted value spanning lines keeps only its first line (accepted limit).
    val="${val#\"}"
    val="${val%%\"*}"
  elif [[ "$val" == \'* ]]; then
    val="${val#\'}"
    val="${val%%\'*}"
  else
    val="${val%%[[:space:]]#*}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
  fi
  val="${val%$'\r'}"
  printf '%s\n' "$val"
  return 0
}

if env_cv="$(parse_env_var COSIGN_VERIFY)"; then
  COSIGN_VERIFY="$env_cv"
  export COSIGN_VERIFY
elif [ -z "${COSIGN_VERIFY+x}" ]; then
  COSIGN_VERIFY="false"
fi

if env_ir="$(parse_env_var IMAGE_REGISTRY)"; then
  IMAGE_REGISTRY="$env_ir"
  export IMAGE_REGISTRY
elif [ -z "${IMAGE_REGISTRY+x}" ]; then
  IMAGE_REGISTRY="ghcr.io/neusis-ai-org"
fi

if env_bar="$(parse_env_var BACKUP_AGE_RECIPIENT)"; then
  BACKUP_AGE_RECIPIENT="$env_bar"
  export BACKUP_AGE_RECIPIENT
fi

PRE_UPGRADE_BACKUP_KEEP_DAYS="$pre_upgrade_days_value"
PRE_UPGRADE_BACKUP_KEEP_COUNT="$pre_upgrade_count_value"
if [ -z "$pre_upgrade_days_set" ]; then
  PRE_UPGRADE_BACKUP_KEEP_DAYS=30
  if grep -q '^PRE_UPGRADE_BACKUP_KEEP_DAYS=' .env; then
    PRE_UPGRADE_BACKUP_KEEP_DAYS="$(sed -n 's/^PRE_UPGRADE_BACKUP_KEEP_DAYS=//p' .env | tail -n 1)"
  fi
fi
if [ -z "$pre_upgrade_count_set" ]; then
  PRE_UPGRADE_BACKUP_KEEP_COUNT=3
  if grep -q '^PRE_UPGRADE_BACKUP_KEEP_COUNT=' .env; then
    PRE_UPGRADE_BACKUP_KEEP_COUNT="$(sed -n 's/^PRE_UPGRADE_BACKUP_KEEP_COUNT=//p' .env | tail -n 1)"
  fi
fi
for key in PRE_UPGRADE_BACKUP_KEEP_DAYS PRE_UPGRADE_BACKUP_KEEP_COUNT; do
  value="${!key}"
  if [[ ! "$value" =~ ^[0-9]*[1-9][0-9]*$ ]]; then
    echo "error: $key must be a whole number of 1 or more, got '$value'" >&2
    exit 2
  fi
done
PRE_UPGRADE_BACKUP_KEEP_COUNT="$(printf '%s\n' "$PRE_UPGRADE_BACKUP_KEEP_COUNT" | sed 's/^0*//')"
# shellcheck source=backup-pre-upgrade.sh
. "$SCRIPT_DIR/backup-pre-upgrade.sh"

WORKER_STOP_TIMEOUT="${WORKER_STOP_TIMEOUT:-900}"
case "$WORKER_STOP_TIMEOUT" in
  '' | *[!0-9]* | ???????*)
    echo "error: WORKER_STOP_TIMEOUT must be a whole number of seconds (at most 6 digits), got '$WORKER_STOP_TIMEOUT'" >&2
    exit 2
    ;;
esac
# Docker would read a leading zero as octal.
WORKER_STOP_TIMEOUT=$((10#$WORKER_STOP_TIMEOUT))

# Auto-detect the prod overlay.
COMPOSE_ARGS=(-f docker-compose.yml)
if [ -f docker-compose.prod.yml ]; then
  COMPOSE_ARGS+=(-f docker-compose.prod.yml)
fi

# Sets KEY=VALUE in .env, replacing the key's line or appending one. The new
# file is written beside .env and renamed over it, so a failure or an
# interruption leaves either the old file or the new one, never a partial one.
# It stays mode 600 and, when root runs the script, keeps its owner.
env_tmp=''
backup_tmp=''
backup_lock=''
# Removes a half-written copy if the script stops inside upsert_env.
trap '[ -z "$env_tmp" ] || rm -f -- "$env_tmp"; [ -z "$backup_tmp" ] || rm -f -- "$backup_tmp"; [ -z "$backup_lock" ] || rmdir -- "$backup_lock"' EXIT
upsert_env() {
  local key="$1" value="$2" owner
  # mktemp creates it mode 600; the same directory keeps the rename atomic.
  env_tmp="$(mktemp .env.upgrade.XXXXXX)"
  if grep -q "^${key}=" .env; then
    sed "s|^${key}=.*|${key}=${value}|" .env > "$env_tmp"
  else
    cp .env "$env_tmp"
    # Without a final newline the new key would join the file's last line.
    if [ -s "$env_tmp" ] && [ -n "$(tail -c 1 "$env_tmp")" ]; then
      printf '\n' >> "$env_tmp"
    fi
    printf '%s=%s\n' "$key" "$value" >> "$env_tmp"
  fi
  if [ "$(id -u)" = 0 ]; then
    owner="$(stat -c '%u:%g' .env 2>/dev/null || stat -f '%u:%g' .env)"
    chown "$owner" "$env_tmp"
  fi
  mv -f "$env_tmp" .env
  env_tmp=''
}

# Removes specified keys from .env if present. Leaves file untouched if none found.
remove_env_keys() {
  local keys_alt="" key
  for key in "$@"; do
    if [ -n "$keys_alt" ]; then
      keys_alt="${keys_alt}|${key}"
    else
      keys_alt="${key}"
    fi
  done
  local pattern="^[[:space:]]*(export[[:space:]]+)?(${keys_alt})="

  if ! grep -qE "$pattern" .env; then
    return 0
  fi

  local owner
  env_tmp="$(mktemp .env.upgrade.XXXXXX)"
  grep -vE "$pattern" .env > "$env_tmp"

  if [ "$(id -u)" = 0 ]; then
    owner="$(stat -c '%u:%g' .env 2>/dev/null || stat -f '%u:%g' .env)"
    chown "$owner" "$env_tmp"
  fi
  chmod 600 "$env_tmp"
  mv -f "$env_tmp" .env
  env_tmp=''
}

# A new random key: openssl when present, else Python's secrets. Printed to
# stdout only, for the caller to store.
new_hex_key() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    python3 -c 'import secrets; print(secrets.token_hex(32))'
  fi
}

backup_pre_upgrade

if [ "$(sed -n 's/^BACKUP_KEEP_MONTHS=//p' .env | tail -n 1)" = 6 ]; then
  echo '==> BACKUP_KEEP_MONTHS=6 was the old default; setting it to 3'
  upsert_env BACKUP_KEEP_MONTHS 3
  export BACKUP_KEEP_MONTHS=3
fi

backup_services=()
if [ -f docker-compose.prod.yml ]; then
  export IMAGE_TAG="$NEW_TAG"
  services="$(docker compose "${COMPOSE_ARGS[@]}" config --services)"
  for service in postgres-backup workspace-backup; do
    if grep -qx "$service" <<<"$services"; then backup_services+=("$service"); fi
  done
fi
# Compare the pulled image's registry digest with the manifest cosign signed.
# A locally cached tag may otherwise refer to a different image.
verify_pulled_image() {
  local image="$1" signed="$2" digest repo_digest tag_id digest_id
  digest="$(printf '%s' "$signed" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["critical"]["image"]["docker-manifest-digest"])')" || return 1
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  repo_digest="${image%:*}@$digest"
  docker image inspect --format '{{join .RepoDigests "\n"}}' "$image" | grep -Fxq "$repo_digest" || return 1
  tag_id="$(docker image inspect --format '{{.Id}}' "$image")" || return 1
  digest_id="$(docker image inspect --format '{{.Id}}' "$repo_digest")" || return 1
  [ -n "$tag_id" ] && [ "$tag_id" = "$digest_id" ]
}
# The signer every release image must carry: release.yml in <owner>/<repo>, run by a push of
# a v* tag. release.yml has no manual trigger since PB#708, so a run on a branch never counts.
cosign_identity_regexp() {
  printf '^https://github\\.com/%s/\\.github/workflows/release\\.yml@refs/tags/v[^/]+$' "$1"
}
if [ "${#backup_services[@]}" -gt 0 ]; then
  registry="${IMAGE_REGISTRY:-ghcr.io/neusis-ai-org}"
  owner_repo="${COSIGN_OIDC_REPO:-Neusis-AI-Org/project-brain}"
  if [ "${COSIGN_VERIFY:-false}" = true ] && command -v cosign >/dev/null 2>&1; then
    for service in "${backup_services[@]}"; do
      cosign verify --certificate-identity-regexp "$(cosign_identity_regexp "$owner_repo")" \
        --certificate-oidc-issuer https://token.actions.githubusercontent.com \
        "$registry/project-brain-$service:$NEW_TAG" >/dev/null
    done
  fi
  # Fetch both replacements before stopping the existing schedules. An offline
  # install may use a loaded release image when signature checks are disabled.
  pull_backups=false
  if [ "${COSIGN_VERIFY:-false}" = true ] && command -v cosign >/dev/null 2>&1; then pull_backups=true; fi
  # A moving tag such as latest may point at a newer release: always pull it.
  if [ "$NEW_TAG" = latest ]; then pull_backups=true; fi
  for service in "${backup_services[@]}"; do
    if ! docker image inspect "$registry/project-brain-$service:$NEW_TAG" >/dev/null 2>&1; then pull_backups=true; fi
  done
  if [ "$pull_backups" = true ]; then docker compose "${COMPOSE_ARGS[@]}" pull "${backup_services[@]}"; fi
  if [ "${COSIGN_VERIFY:-false}" = true ] && command -v cosign >/dev/null 2>&1; then
    for service in "${backup_services[@]}"; do
      image="${IMAGE_REGISTRY:-ghcr.io/neusis-ai-org}/project-brain-$service:$NEW_TAG"
      signed="$(cosign verify --certificate-identity-regexp "$(cosign_identity_regexp "$owner_repo")" --certificate-oidc-issuer https://token.actions.githubusercontent.com "$image")"
      verify_pulled_image "$image" "$signed" || { echo "error: pulled image does not match signed digest: $image" >&2; exit 1; }
    done
  fi
  # Compose starts these images by tag after the check, as it does the app
  # images. Its default pull policy (missing) never re-pulls a cached tag, even
  # latest, so only a retag by someone with Docker access on this host could
  # change the image, and that access already controls the host (accepted
  # limit).
  docker compose "${COMPOSE_ARGS[@]}" stop "${backup_services[@]}"
  echo '==> Starting encrypted backup sidecars'
  # Convert older plain files first, as checked steps: a failure stops the
  # script here, before IMAGE_TAG or the schema changes.
  if [[ " ${backup_services[*]} " == *' postgres-backup '* ]]; then
    docker compose "${COMPOSE_ARGS[@]}" run --rm --no-deps --entrypoint /hooks/10-encrypt-existing postgres-backup pre-backup
  fi
  if [[ " ${backup_services[*]} " == *' workspace-backup '* ]]; then
    docker compose "${COMPOSE_ARGS[@]}" run --rm --no-deps workspace-backup --convert-only
  fi
  # --no-deps: leave postgres to the app restart below, even when its definition changed.
  docker compose "${COMPOSE_ARGS[@]}" up -d --force-recreate --no-deps "${backup_services[@]}"
fi

echo "==> [2/9] Pinning IMAGE_TAG and APP_VERSION to $NEW_TAG in .env (and removing obsolete metadata)"
upsert_env IMAGE_TAG "$NEW_TAG"
# web and worker read APP_VERSION from .env (env_file), and /api/health
# reports it. install.sh writes it once, so without this it stays at the
# install tag after every upgrade.
upsert_env APP_VERSION "$NEW_TAG"
remove_env_keys GIT_SHA BUILD_TIME

# Compose prefers a variable exported in the caller's shell over .env, so keep
# Compose on the newly pinned tag immediately; otherwise the first upgrade
# attempt still pulls the previous release.
export IMAGE_TAG="$NEW_TAG"
export APP_VERSION="$NEW_TAG"

# The graph query service refuses to start without its key. Generated once;
# an existing non-blank key is never changed.
# Only ASCII spaces count as blank here. A key of only non-ASCII spaces (such
# as U+00A0) passes, the entrypoint refuses it, and graphify-mcp restarts while
# web runs; keys are generated as hex (accepted limit).
if [ -z "$(sed -n 's/^GRAPHIFY_MCP_API_KEY=//p' .env | tail -n 1 | tr -d "[:space:]\"'")" ]; then
  echo "==> Generating GRAPHIFY_MCP_API_KEY (graph query service key)"
  # A quoted-empty value ("" or '') counts as blank (compose reads it as empty),
  # and upsert_env replaces it (its pattern is `^key=.*`). An
  # `export GRAPHIFY_MCP_API_KEY=` line is not matched; a plain line is then
  # appended and, being later, wins when .env is parsed. That only
  # rotates the internal key web and graphify-mcp both read from this .env
  # (accepted limit).
  graphify_mcp_key="$(new_hex_key)"
  upsert_env GRAPHIFY_MCP_API_KEY "$graphify_mcp_key"
  # Compose prefers a variable exported in the caller's shell over .env, so
  # export the new value or Compose still passes an empty one.
  export GRAPHIFY_MCP_API_KEY="$graphify_mcp_key"
  unset graphify_mcp_key
fi

# Cosign verification (optional). Verifies the four published images against
# the GitHub Actions OIDC issuer. Only runs if COSIGN_VERIFY=true and cosign
# is installed — otherwise warn and continue.
if [ "${COSIGN_VERIFY:-false}" = "true" ]; then
  if ! command -v cosign >/dev/null 2>&1; then
    echo "warning: COSIGN_VERIFY=true but cosign not installed — skipping signature check" >&2
  else
    echo "==> [3/9] Verifying image signatures (cosign keyless)"
    REGISTRY="${IMAGE_REGISTRY:-ghcr.io/neusis-ai-org}"
    OWNER_REPO="${COSIGN_OIDC_REPO:-Neusis-AI-Org/project-brain}"
    for image in web worker migrate graphify-sidecar graphify-egress-proxy graphify-mcp; do
      signed="$(cosign verify \
        --certificate-identity-regexp "$(cosign_identity_regexp "$OWNER_REPO")" \
        --certificate-oidc-issuer https://token.actions.githubusercontent.com \
        "$REGISTRY/project-brain-$image:$NEW_TAG")"
      [ -n "$signed" ] || { echo "error: missing signed digest for $image" >&2; exit 1; }
      echo "    ok: $REGISTRY/project-brain-$image:$NEW_TAG"
    done
  fi
else
  echo "==> [3/9] Skipping image signature check (COSIGN_VERIFY is not true)"
fi

echo "==> [4/9] Pulling images for tag $NEW_TAG"
pull_apps=false
if [ "${COSIGN_VERIFY:-false}" = true ] && command -v cosign >/dev/null 2>&1; then pull_apps=true; fi
if [ "$NEW_TAG" = latest ]; then pull_apps=true; fi
# Check the images of the services pulled here (and the images they depend
# on), so an unrelated uncached image does not force a pull on an offline host.
app_services=(migrate web worker graphify-sidecar graphify-egress-proxy graphify-mcp)
if ! docker compose "${COMPOSE_ARGS[@]}" config --images "${app_services[@]}" | while IFS= read -r image; do
  docker image inspect "$image" >/dev/null 2>&1 || exit 1
done; then pull_apps=true; fi
if [ "$pull_apps" = true ]; then
  docker compose "${COMPOSE_ARGS[@]}" pull "${app_services[@]}"
fi
if [ "${COSIGN_VERIFY:-false}" = true ] && command -v cosign >/dev/null 2>&1; then
  for service in web worker migrate graphify-sidecar graphify-egress-proxy graphify-mcp; do
    image="$REGISTRY/project-brain-$service:$NEW_TAG"
    signed="$(cosign verify --certificate-identity-regexp "$(cosign_identity_regexp "$OWNER_REPO")" --certificate-oidc-issuer https://token.actions.githubusercontent.com "$image")"
    verify_pulled_image "$image" "$signed" || { echo "error: pulled image does not match signed digest: $image" >&2; exit 1; }
  done
fi

# A migration can rewrite rows the old worker also writes (0034 withdraws
# scope-exit deletes and closes staged runs), so the old worker must not run
# while it applies. On SIGTERM the worker stops taking jobs and waits for its
# active ones (apps/worker/src/index.ts); Compose's default 10 s grace would
# cut a sync or graph build short.
# Captured first: under pipefail a grep -q that exits early would fail the pipe.
running="$(docker compose "${COMPOSE_ARGS[@]}" ps --status running --services 2>/dev/null || true)"
worker_was_running=false
if grep -qx worker <<<"$running"; then
  worker_was_running=true
fi
# From here until the new services are up, the worker is stopped. An early exit
# (an error, Ctrl-C, a dropped SSH session) says so, and how to recover.
phase=''
on_exit() {
  local rc=$?
  case "$phase" in
    stopping)
      echo "error: the upgrade ended before the migrations finished; the worker is stopped or stopping." >&2
      echo "  Run the upgrade again, or keep the previous release with: docker compose ${COMPOSE_ARGS[*]} start worker" >&2
      ;;
    migrating)
      echo "error: the upgrade stopped during the migrations; the worker is stopped." >&2
      echo "  The migrations may still be running. Wait until this lists nothing: docker compose ${COMPOSE_ARGS[*]} ps -a --status running migrate" >&2
      echo "  Then run the upgrade again." >&2
      ;;
    migrated)
      echo "error: the migrations finished but the services did not restart; the worker is stopped." >&2
      echo "  Start the new release with: docker compose ${COMPOSE_ARGS[*]} up -d web worker graphify-sidecar graphify-egress-proxy graphify-mcp" >&2
      ;;
  esac
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 129' HUP
trap 'exit 143' TERM

echo "==> [5/9] Stopping the worker (it finishes active jobs first, up to ${WORKER_STOP_TIMEOUT}s)"
phase=stopping
docker compose "${COMPOSE_ARGS[@]}" stop --timeout "$WORKER_STOP_TIMEOUT" worker

echo "==> [6/9] Running migrations"
phase=migrating
migrate_rc=0
docker compose "${COMPOSE_ARGS[@]}" run --rm migrate || migrate_rc=$?
# Ctrl-C or a TERM/HUP reaches docker compose, which exits 130 or 129 while the
# migrate container can keep running, and bash skips its own trap when the
# child handles the signal. So the previous worker is not started here; the
# exit trap says what to do.
case "$migrate_rc" in
  129 | 130 | 143) exit "$migrate_rc" ;;
esac
if [ "$migrate_rc" -ne 0 ]; then
  # The container can also outlive a Compose client that was killed (137 from
  # the OOM killer). Start the previous worker only once Compose confirms that
  # no migrate container is running.
  if ! still="$(docker compose "${COMPOSE_ARGS[@]}" ps -a --status running -q migrate 2>/dev/null)" ||
    [ -n "$still" ]; then
    echo "error: docker compose exited with status $migrate_rc, and the migrate container may still be running" >&2
    exit "$migrate_rc"
  fi
  phase=''
  echo "error: migrations failed" >&2
  # `start` restarts the stopped container, so this is the previous release's
  # worker, as before the upgrade began. `up` would create one from the new tag.
  if [ "$worker_was_running" = true ]; then
    echo "==> Starting the previous worker again" >&2
    docker compose "${COMPOSE_ARGS[@]}" start worker ||
      echo "warning: the previous worker did not start; start it with: docker compose ${COMPOSE_ARGS[*]} start worker" >&2
  fi
  exit 1
fi
phase=migrated

echo "==> [7/9] Restarting web + worker + sidecar"
docker compose "${COMPOSE_ARGS[@]}" up -d web worker graphify-sidecar graphify-egress-proxy graphify-mcp
phase=''

echo "==> [8/9] Waiting for readiness (120s budget)"
ready=false
body=''
deadline=$(( $(date +%s) + 120 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  body="$(docker compose "${COMPOSE_ARGS[@]}" exec -T web wget -qO- http://127.0.0.1:3000/api/health 2>/dev/null)" || {
    rc=$?
    # An interrupt lands on docker compose; stop waiting (see step 6).
    case "$rc" in 129 | 130 | 143) exit "$rc" ;; esac
    body=''
  }
  if grep -q '"readiness":true' <<<"$body"; then
    ready=true
    break
  fi
  sleep 3
done

if [ "$ready" != true ]; then
  echo "error: readiness not reached within 120s. Inspect:" >&2
  echo "  docker compose ${COMPOSE_ARGS[*]} logs --tail=200 web worker" >&2
  echo "  docker compose ${COMPOSE_ARGS[*]} ps" >&2
  exit 1
fi
echo "==> Readiness confirmed."
echo "$body"

# Nightly router volume backup (scripts/router-backup/), production overlay
# only. Started here so an install from before it existed gets it. Never fails
# the upgrade.
# Captured first: under pipefail a grep -q that exits early would fail the pipe.
services="$(docker compose "${COMPOSE_ARGS[@]}" config --services 2>/dev/null || true)"
if grep -qx router-backup <<<"$services"; then
  echo "==> [9/9] Starting the nightly router backup"
  if [ ! -d backups/omniroute ]; then
    # Created here so Docker does not create the mount source as root.
    # router-backup hands each archive to this directory's owner, so when the
    # script runs as root the directory goes to the owner of ./backups.
    if (umask 077 && mkdir -p backups/omniroute); then
      chmod 700 backups/omniroute
      if [ "$(id -u)" = 0 ]; then
        owner="$(stat -c '%u:%g' backups 2>/dev/null || stat -f '%u:%g' backups 2>/dev/null || true)"
        if [ -n "$owner" ]; then
          chown "$owner" backups/omniroute || echo "warning: could not hand backups/omniroute to $owner" >&2
        fi
      fi
    else
      echo "warning: could not create backups/omniroute" >&2
    fi
  fi
  if [ ! -f scripts/router-backup/router-backup.mjs ]; then
    # up -d would succeed with the script missing (the container then
    # restart-loops), and Docker would create the mount source as an empty dir.
    echo "warning: scripts/router-backup/router-backup.mjs missing; router-backup not started" >&2
  elif [ ! -d backups/omniroute ]; then
    echo "warning: backups/omniroute missing; router-backup not started" >&2
  # Recreated so a router-backup.mjs changed by the release takes effect: the
  # script is bind-mounted and read once at start.
  elif ! docker compose "${COMPOSE_ARGS[@]}" up -d --force-recreate router-backup; then
    echo "warning: router-backup did not start; continuing" >&2
  fi
else
  echo "==> [9/9] No router-backup service in the Compose files; skipped"
fi
