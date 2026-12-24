#!/usr/bin/env bash
# Project Brain — restore Postgres from a compressed backup.
#
# Usage:
#   RESTORE_AGE_IDENTITY=/path/to/key scripts/restore.sh [--offline] ./backups/postgres/projectbrain-20260429-030000.sql.gz.age
#
# What it does:
#   1. Confirms the backup file exists and looks like a gzipped SQL dump.
#   2. Stops web + worker (postgres + redis stay up so we can restore in place).
#   3. Drops and recreates the projectbrain database.
#   4. Pipes the gunzipped SQL into psql.
#   5. Re-runs migrations (defensive — backup may pre-date current schema).
#   6. Restarts web + worker, polls /api/health.
#
# This is destructive — the existing database is wiped. Confirms before
# proceeding unless RESTORE_ASSUME_YES=true is set.
set -euo pipefail

offline=false
if [ "${1:-}" = --offline ]; then
  offline=true
  shift
fi
if [ $# -ne 1 ]; then
  echo "usage: $0 [--offline] <backup-file.sql.gz[.age]> (set RESTORE_AGE_IDENTITY for .age)" >&2
  exit 2
fi

BACKUP_FILE="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

[ -f "$BACKUP_FILE" ] || { echo "error: $BACKUP_FILE not found" >&2; exit 1; }
[ -f .env ] || { echo "error: .env missing" >&2; exit 1; }

# graphify-mcp refuses to start without its key; stop before the database is dropped.
# This reads the .env text, not the value Compose passes: a hand-edited empty value
# with an inline comment, or an empty GRAPHIFY_MCP_API_KEY exported in the shell,
# passes. The restore then completes and web runs, and the graph query service
# restarts until the key is set (accepted limit).
# Only ASCII spaces count as blank here. A key of only non-ASCII spaces (such
# as U+00A0) passes, the entrypoint refuses it, and graphify-mcp restarts while
# web runs; keys are generated as hex (accepted limit).
if [ -z "$(sed -n 's/^GRAPHIFY_MCP_API_KEY=//p' .env | tail -n 1 | tr -d "[:space:]\"'")" ]; then
  echo "error: GRAPHIFY_MCP_API_KEY is empty or missing in .env. Set it to the output of: openssl rand -hex 32" >&2
  exit 1
fi

case "$BACKUP_FILE" in
  *.sql.gz.age)
    [ -f "${RESTORE_AGE_IDENTITY:-}" ] || { echo 'error: RESTORE_AGE_IDENTITY must name an identity file' >&2; exit 1; }
    command -v age >/dev/null || { echo 'error: age is required' >&2; exit 1; }
    backup_stream() { age -d -i "$RESTORE_AGE_IDENTITY" "$BACKUP_FILE" | gzip -dc; }
    if ! (set -o pipefail; age -d -i "$RESTORE_AGE_IDENTITY" "$BACKUP_FILE" | gzip -t) 2>/dev/null; then
      echo "error: $BACKUP_FILE could not be decrypted or is not valid gzip" >&2; exit 1
    fi ;;
  *.sql.gz)
    backup_stream() { gzip -dc "$BACKUP_FILE"; }
    if ! gzip -t "$BACKUP_FILE" 2>/dev/null; then
      echo "error: $BACKUP_FILE is not a valid gzip file" >&2; exit 1
    fi ;;
  *) echo 'error: expected a .sql.gz or .sql.gz.age file' >&2; exit 1 ;;
esac
# Detect prod overlay so we hit the right service set.
COMPOSE_ARGS=(-f docker-compose.yml)
if [ -f docker-compose.prod.yml ]; then
  COMPOSE_ARGS+=(-f docker-compose.prod.yml)
fi
# An explicit offline restore must not fetch a missing migration image.
RUN_PULL=()
UP_PULL=()
if [ "$offline" = true ]; then
  RUN_PULL=(--pull never)
  UP_PULL=(--pull never --no-build)
  # Compose includes dependencies of these services (migrate, postgres, redis,
  # and the sidecar's proxy), without requiring unrelated prod sidecars.
  images=$(docker compose "${COMPOSE_ARGS[@]}" config --images \
    migrate web worker graphify-sidecar graphify-egress-proxy graphify-mcp) || {
    echo 'error: cannot list Compose images for offline restore' >&2; exit 1;
  }
  [ -n "$images" ] || { echo 'error: Compose returned no images for offline restore' >&2; exit 1; }
  missing=()
  while IFS= read -r image; do
    if ! docker image inspect "$image" >/dev/null 2>&1; then
      missing+=("$image")
    fi
  done < <(printf '%s\n' "$images" | sort -u)
  if [ "${#missing[@]}" -gt 0 ]; then
    printf 'error: missing local images for offline restore:\n' >&2
    printf '  %s\n' "${missing[@]}" >&2
    exit 1
  fi
fi

if [ "${RESTORE_ASSUME_YES:-false}" != "true" ]; then
  echo "About to RESTORE $BACKUP_FILE into the running database."
  echo "The existing 'projectbrain' database will be dropped first."
  read -r -p "Type 'restore' to continue: " confirm
  [ "$confirm" = "restore" ] || { echo "aborted."; exit 1; }
fi

echo "==> [1/5] Stopping web + worker"
docker compose "${COMPOSE_ARGS[@]}" stop web worker graphify-sidecar

echo "==> [2/5] Dropping and recreating projectbrain database"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres psql -U brain -d postgres -c "DROP DATABASE IF EXISTS projectbrain;"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres psql -U brain -d postgres -c "CREATE DATABASE projectbrain OWNER brain;"

echo "==> [3/5] Restoring from $BACKUP_FILE"
backup_stream | docker compose "${COMPOSE_ARGS[@]}" exec -T postgres psql -U brain -d projectbrain >/dev/null

echo "==> [4/5] Running migrations (in case backup pre-dates current schema)"
docker compose "${COMPOSE_ARGS[@]}" run --rm "${RUN_PULL[@]}" migrate

echo "==> [5/5] Starting web + worker + sidecar"
docker compose "${COMPOSE_ARGS[@]}" up -d "${UP_PULL[@]}" web worker graphify-sidecar graphify-egress-proxy graphify-mcp

echo "==> Waiting for readiness (120s budget)"
deadline=$(( $(date +%s) + 120 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  body="$(docker compose "${COMPOSE_ARGS[@]}" exec -T web wget -qO- http://127.0.0.1:3000/api/health 2>/dev/null || true)"
  if grep -q '"readiness":true' <<< "$body"; then
    echo "==> Restore complete. App is up."
    exit 0
  fi
  sleep 3
done

echo "error: readiness not reached. Check: docker compose ${COMPOSE_ARGS[*]} logs --tail=200" >&2
exit 1
