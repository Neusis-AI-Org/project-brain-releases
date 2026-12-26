#!/usr/bin/env bash
# Project Brain — restore Postgres from a compressed backup.
#
# Usage:
#   RESTORE_AGE_IDENTITY=/path/to/key scripts/restore.sh [--offline] ./backups/postgres/projectbrain-20260429-030000.sql.gz.age
#
# What it does:
#   1. Confirms the backup file exists and looks like a gzipped SQL dump.
#   2. Stages the complete decrypted dump in an unlinked temporary file.
#   3. Stops database clients (postgres + redis stay up for the restore).
#   4. Drops and recreates the projectbrain database.
#   5. Clears BullMQ jobs and restores the staged dump in one transaction.
#   6. Re-runs migrations (defensive — backup may pre-date current schema).
#   7. Restarts app services and the database backup, polls /api/health.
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
DB_CLIENTS=(web worker graphify-sidecar)
if [ -f docker-compose.prod.yml ]; then
  COMPOSE_ARGS+=(-f docker-compose.prod.yml)
  DB_CLIENTS+=(postgres-backup)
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

echo "==> [1/5] Staging the complete backup"
# Keep the decrypted SQL only in an unlinked file. A killed restore then leaves
# no named plaintext dump behind, and psql never reads a partial stream.
sql_file=$(mktemp "${TMPDIR:-/tmp}/projectbrain-restore.XXXXXX") || exit 1
chmod 600 "$sql_file"
exec 3>"$sql_file" 4<"$sql_file"
rm -f -- "$sql_file"
trap 'exec 3>&- 4<&-' EXIT
if ! backup_stream >&3; then
  echo 'error: backup stream failed; nothing was changed. Restore again from a good backup.' >&2
  exit 1
fi
if [ ! -s /dev/fd/4 ]; then
  echo 'error: backup stream was empty; nothing was changed. Restore again from a good backup.' >&2
  exit 1
fi

echo "==> [2/5] Stopping app services and database backup"
docker compose "${COMPOSE_ARGS[@]}" stop "${DB_CLIENTS[@]}"

echo "==> [3/5] Dropping and recreating projectbrain database"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres psql -U brain -d postgres -c "DROP DATABASE IF EXISTS projectbrain WITH (FORCE);"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres psql -U brain -d postgres -c "CREATE DATABASE projectbrain OWNER brain;"

echo "==> Clearing queued jobs"
# One Lua script scans and deletes every bull:* key, so a key containing a
# newline is not split by the shell. The script blocks Redis until it finishes.
# SCAN walks every Redis key and deletes only bull:* keys, and it walks again
# once when the first pass deleted something. Redis holds few keys, and the app
# is stopped during a restore (accepted limit).
if ! docker compose "${COMPOSE_ARGS[@]}" exec -T redis redis-cli -e EVAL '
  local removed
  repeat
    local cursor = "0"
    removed = 0
    repeat
      local scan = redis.call("SCAN", cursor, "MATCH", "bull:*", "COUNT", 500)
      cursor = scan[1]
      for _, key in ipairs(scan[2]) do
        removed = removed + redis.call("DEL", key)
      end
    until cursor == "0"
  until removed == 0
  return 1
' 0 >/dev/null; then
  echo 'error: Redis cleanup failed; the database may be empty or partly restored, the app services are stopped, and restore again from a good backup.' >&2
  exit 1
fi

echo "==> [4/5] Restoring from $BACKUP_FILE"
# The staged dump stays open until the script exits, so its temporary space
# comes back a few minutes after the load. docs/BACKUP.md asks for room for the
# uncompressed dump, and migrations after a restore apply only what the backup
# predates (accepted limit).
if ! docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
    psql -v ON_ERROR_STOP=1 --single-transaction -U brain -d projectbrain <&4 >/dev/null; then
  echo 'error: restore failed; the database may be empty or partly restored, the app services are stopped, and restore again from a good backup.' >&2
  exit 1
fi

echo "==> [5/5] Running migrations (in case backup pre-dates current schema)"
docker compose "${COMPOSE_ARGS[@]}" run --rm "${RUN_PULL[@]}" migrate

echo "==> Starting web + worker + sidecar"
docker compose "${COMPOSE_ARGS[@]}" up -d "${UP_PULL[@]}" web worker graphify-sidecar graphify-egress-proxy graphify-mcp
if [ -f docker-compose.prod.yml ]; then
  docker compose "${COMPOSE_ARGS[@]}" up -d "${UP_PULL[@]}" postgres-backup
fi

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
