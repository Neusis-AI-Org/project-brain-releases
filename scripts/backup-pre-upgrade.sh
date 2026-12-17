#!/usr/bin/env bash
# Sourced by both upgrade entry points after backup settings have been read.
backup_pre_upgrade() {
  BACKUP_DIR="${BACKUP_DIR:-./backups/postgres}"
  local stamp payload_bytes key
  local -a recipients=() keys=()
  if [ -n "${BACKUP_AGE_RECIPIENT:-}" ]; then
    IFS=, read -r -a keys <<< "$BACKUP_AGE_RECIPIENT"
    # Keys are comma-separated on one line: read would drop any key after a newline.
    [[ "$BACKUP_AGE_RECIPIENT" != *, && "$BACKUP_AGE_RECIPIENT" != *$'\n'* ]] || { echo 'error: invalid BACKUP_AGE_RECIPIENT' >&2; return 1; }
    for key in "${keys[@]}"; do
      [[ "$key" =~ ^age1[023456789acdefghjklmnpqrstuvwxyz]{58}$ ]] || { echo 'error: invalid BACKUP_AGE_RECIPIENT' >&2; return 1; }
      recipients+=(-r "$key")
    done
    [ "${#recipients[@]}" -gt 0 ] || { echo 'error: invalid BACKUP_AGE_RECIPIENT' >&2; return 1; }
    command -v age >/dev/null || { echo 'error: age is required for encrypted backups' >&2; return 1; }
  else
    echo 'warning: BACKUP_AGE_RECIPIENT unset; pre-upgrade dump will be plain' >&2
  fi
  for key in PRE_UPGRADE_BACKUP_KEEP_DAYS PRE_UPGRADE_BACKUP_KEEP_COUNT; do
    local value="${!key}"
    if [[ ! "$value" =~ ^[0-9]*[1-9][0-9]*$ ]]; then
      echo "error: $key must be a whole number of 1 or more, got '$value'" >&2
      return 2
    fi
  done
  PRE_UPGRADE_BACKUP_KEEP_COUNT="$(printf '%s\n' "$PRE_UPGRADE_BACKUP_KEEP_COUNT" | sed 's/^0*//')"

  (umask 077; mkdir -p "$BACKUP_DIR")
  chmod 700 "$BACKUP_DIR"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  BACKUP_FILE="$BACKUP_DIR/projectbrain-pre-upgrade-$stamp.sql.gz"
  [ "${#recipients[@]}" -eq 0 ] || BACKUP_FILE+=.age
  if [ -e "$BACKUP_FILE" ] || [ -L "$BACKUP_FILE" ]; then
    echo "error: database snapshot already exists: $BACKUP_FILE" >&2
    return 1
  fi
  echo "==> Snapshotting database to $BACKUP_FILE"
  backup_tmp="$(umask 077; mktemp "$BACKUP_DIR/.projectbrain-pre-upgrade-$stamp.$$.XXXXXX")"
  if [ "${#recipients[@]}" -gt 0 ]; then
    if ! (set -o pipefail; umask 077; docker compose "${COMPOSE_ARGS[@]}" exec -T postgres pg_dump -U brain projectbrain |
      { IFS= read -r -n 1 first || [ -n "$first" ] || exit 1; printf '%s' "$first"; cat; } |
      gzip | age "${recipients[@]}" -o "$backup_tmp"); then
      echo 'error: encrypted database snapshot failed or is empty' >&2
      return 1
    fi
  else
    if ! (set -o pipefail; umask 077; docker compose "${COMPOSE_ARGS[@]}" exec -T postgres pg_dump -U brain projectbrain | gzip > "$backup_tmp"); then
      echo 'error: database snapshot failed' >&2
      return 1
    fi
    if ! payload_bytes="$(gzip -cd -- "$backup_tmp" | wc -c)" || [ "$payload_bytes" -eq 0 ]; then
      echo 'error: database snapshot is empty' >&2
      return 1
    fi
  fi
  if [ ! -s "$backup_tmp" ]; then
    echo 'error: database snapshot is empty' >&2
    return 1
  fi
  if ! (umask 077; mkdir -- "$BACKUP_FILE.lock"); then
    echo "error: database snapshot already exists or could not be published: $BACKUP_FILE" >&2
    return 1
  fi
  backup_lock="$BACKUP_FILE.lock"
  if [ -e "$BACKUP_FILE" ] || [ -L "$BACKUP_FILE" ]; then
    echo "error: database snapshot already exists: $BACKUP_FILE" >&2
    return 1
  fi
  mv -- "$backup_tmp" "$BACKUP_FILE"
  backup_tmp=''
  rmdir -- "$backup_lock"
  backup_lock=''
  prune_pre_upgrade_backups || echo 'warning: pre-upgrade backup prune failed; continuing' >&2
}

prune_pre_upgrade_backups() (
  export LC_ALL=C
  CDPATH= cd "$BACKUP_DIR" || return 1
  local cutoff files=() file sorted kept=0 stamp
  cutoff="$(date -u -d "-${PRE_UPGRADE_BACKUP_KEEP_DAYS} days" +%Y%m%dT%H%M%SZ 2>/dev/null ||
    date -u -v-"${PRE_UPGRADE_BACKUP_KEEP_DAYS}"d +%Y%m%dT%H%M%SZ)" || return 1
  shopt -s nullglob
  for file in .projectbrain-pre-upgrade-*.*.*; do
    if [ -f "$file" ] && [ ! -L "$file" ] &&
      [[ "$file" =~ ^\.projectbrain-pre-upgrade-([0-9]{8}T[0-9]{6}Z)\.[0-9]+\.[A-Za-z0-9]{6}$ ]]; then
      stamp="${BASH_REMATCH[1]}"
      if [[ "$stamp" < "$cutoff" ]]; then rm -f -- "$file" || return 1; fi
    fi
  done
  for file in projectbrain-pre-upgrade-*.sql.gz projectbrain-pre-upgrade-*.sql.gz.age; do
    if [ -f "$file" ] && [ ! -L "$file" ] &&
      [[ "$file" =~ ^projectbrain-pre-upgrade-[0-9]{8}T[0-9]{6}Z\.sql\.gz(\.age)?$ ]]; then
      files+=("$file")
    fi
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  sorted="$(printf '%s\n' "${files[@]}" | sort -r)" || return 1
  while IFS= read -r file; do
    kept=$((kept + 1))
    # Compare decimal strings: a configured count can exceed shell integer range.
    if [ "${#kept}" -lt "${#PRE_UPGRADE_BACKUP_KEEP_COUNT}" ] ||
      { [ "${#kept}" -eq "${#PRE_UPGRADE_BACKUP_KEEP_COUNT}" ] && [[ "$kept" < "$PRE_UPGRADE_BACKUP_KEEP_COUNT" || "$kept" = "$PRE_UPGRADE_BACKUP_KEEP_COUNT" ]]; }; then
      continue
    fi
    stamp="${file#projectbrain-pre-upgrade-}"
    stamp="${stamp%.age}"
    stamp="${stamp%.sql.gz}"
    if [[ "$stamp" < "$cutoff" ]]; then rm -f -- "$file" || return 1; fi
  done <<< "$sorted"
)
