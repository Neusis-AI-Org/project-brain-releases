#!/usr/bin/env bash
# Project Brain — build an install bundle for hosts without registry access.
#
# Produces a single tarball containing:
#   - Every image used by the production Compose stack
#   - docker-compose.yml + docker-compose.prod.yml + Caddyfile
#   - install.sh, upgrade.sh, restore.sh, omniroute-maint/
#   - .env.example
#   - SHA256SUMS + MANIFEST.txt
#
# Transfer the bundle to the target host, untar, load images.tar, and run
# install.sh --offline. The running product still needs outbound access.
#
# Usage:
#   scripts/airgap-bundle.sh <tag> [output-dir]
#
# Requires: docker with Compose 2.35.0+, tar, sha256sum.
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: $0 <image-tag> [output-dir]" >&2
  exit 2
fi

TAG="$1"
OUT_DIR="${2:-./airgap-bundles}"
REGISTRY="${IMAGE_REGISTRY:-ghcr.io/neusis-ai-org}"
[[ "$TAG" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || { echo "error: invalid image tag" >&2; exit 2; }
[[ "$REGISTRY" =~ ^[a-zA-Z0-9][a-zA-Z0-9./:_-]*$ ]] || { echo "error: invalid image registry" >&2; exit 2; }
export IMAGE_REGISTRY="$REGISTRY" IMAGE_TAG="$TAG"

compose_version=$(docker compose version --short 2>/dev/null) || {
  echo "error: bundle creation requires Docker Compose 2.35.0 or newer" >&2
  exit 1
}
if [[ ! "$compose_version" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+)([-+][[:alnum:]][[:alnum:]._-]*)?$ ]] ||
   (( 10#${BASH_REMATCH[1]:-0} < 2 ||
      (10#${BASH_REMATCH[1]:-0} == 2 && 10#${BASH_REMATCH[2]:-0} < 35) )); then
  echo "error: bundle creation requires Docker Compose 2.35.0 or newer (found ${compose_version})" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BUNDLE_NAME="project-brain-airgap-$TAG"
STAGE="$WORK/$BUNDLE_NAME"
mkdir -p "$STAGE"

# Production fields are required for interpolation, but images do not depend on
# their values. Do not resolve service env_file before the installer creates .env.
image_list=$(APP_DOMAIN=placeholder ACME_EMAIL=placeholder POSTGRES_PASSWORD=placeholder \
  docker compose -f docker-compose.yml -f docker-compose.prod.yml config --no-env-resolution --images) || exit 1
IMAGES=()
while IFS= read -r image; do
  IMAGES+=("$image")
done < <(printf '%s\n' "$image_list" | sort -u)
[ "${#IMAGES[@]}" -gt 0 ] || { echo "error: Compose returned no images" >&2; exit 1; }

echo "==> [1/4] Pulling $TAG"
for img in "${IMAGES[@]}"; do
  docker pull "$img"
done

echo "==> [2/4] docker save → images.tar (this can be large)"
docker save -o "$STAGE/images.tar" "${IMAGES[@]}"

echo "==> [3/4] Staging compose + scripts + docs"
cp docker-compose.yml docker-compose.prod.yml Caddyfile .env.example "$STAGE/"
mkdir -p "$STAGE/scripts/omniroute-maint" "$STAGE/scripts/router-backup" "$STAGE/docker"
cp scripts/install.sh scripts/upgrade.sh scripts/restore.sh scripts/backup-pre-upgrade.sh "$STAGE/scripts/"
mkdir -p "$STAGE/scripts/postgres-backup"
cp scripts/postgres-backup/Dockerfile scripts/postgres-backup/backup-init scripts/postgres-backup/pg_dump scripts/postgres-backup/encrypt-existing "$STAGE/scripts/postgres-backup/"
mkdir -p "$STAGE/scripts/workspace-backup"
cp scripts/workspace-backup/Dockerfile scripts/workspace-backup/backup-init "$STAGE/scripts/workspace-backup/"
# docker-compose.yml mounts this directory into omniroute-maint.
cp scripts/omniroute-maint/omniroute-maint.mjs "$STAGE/scripts/omniroute-maint/"
# docker-compose.prod.yml mounts this directory into router-backup.
cp scripts/router-backup/router-backup.mjs "$STAGE/scripts/router-backup/"
chmod +x "$STAGE/scripts/"*.sh
# Keep the published documentation paths used by the installer and guides.
mkdir -p "$STAGE/docs"
for doc in INSTALL.md UPGRADE.md BACKUP.md; do
  cp "docs/$doc" "$STAGE/docs/"
done

cat > "$STAGE/MANIFEST.txt" <<EOF
Project Brain install bundle (no image registry access needed)
Tag:       $TAG
Registry:  $REGISTRY
Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)

Contents:
  images.tar             docker save of all images listed below
  docker-compose.yml     base stack
  docker-compose.prod.yml prod overlay (Caddy + backups)
  Caddyfile              auto-TLS reverse proxy
  .env.example           configuration template
  scripts/install.sh     interactive bootstrap
  scripts/upgrade.sh     upgrade flow
  scripts/restore.sh     restore from backup
  scripts/backup-pre-upgrade.sh pre-upgrade snapshot support
  scripts/postgres-backup/ encrypted backup image source
  scripts/workspace-backup/ encrypted workspace image source
  scripts/omniroute-maint/ router volume housekeeping
  scripts/router-backup/ nightly router volume backup
  docs/                  operator guides

Images:
$(printf '  %s\n' "${IMAGES[@]}")

Install without registry access (GitHub, model providers and connected sources still need outbound access):
  1. Transfer this directory to the target host.
  2. cd into it.
  3. sha256sum -c SHA256SUMS
  4. docker load < images.tar
  5. ./scripts/install.sh --offline
EOF

echo "==> [4/4] Computing SHA256SUMS"
( cd "$STAGE" && find . -type f -exec sha256sum {} + ) > "$WORK/SHA256SUMS"
mv "$WORK/SHA256SUMS" "$STAGE/SHA256SUMS"

ARCHIVE="$OUT_DIR/$BUNDLE_NAME.tar.gz"
[ ! -d "$ARCHIVE" ] || { echo "error: bundle destination is a directory: $ARCHIVE" >&2; exit 1; }
TMP_ARCHIVE="$(mktemp "$OUT_DIR/.${BUNDLE_NAME}.XXXXXX")"
trap 'rm -rf "$WORK"; rm -f "$TMP_ARCHIVE"' EXIT
( cd "$WORK" && tar -czf "$TMP_ARCHIVE" "$BUNDLE_NAME" )
[ ! -d "$ARCHIVE" ] || { echo "error: bundle destination is a directory: $ARCHIVE" >&2; exit 1; }
# mktemp uses 0600. Keep the permissions of a replaced bundle, or use the
# caller's umask for a new bundle, before publishing it atomically.
if [ -e "$ARCHIVE" ]; then
  mode=$(stat -L -c %a "$ARCHIVE" 2>/dev/null || stat -L -f %Lp "$ARCHIVE")
else
  printf -v mode '%03o' "$(( 0666 & ~ 8#$(umask) ))"
fi
chmod "$mode" "$TMP_ARCHIVE"
mv -f "$TMP_ARCHIVE" "$ARCHIVE"

SIZE="$(du -h "$ARCHIVE" | cut -f1)"
echo
echo "Bundle ready: $ARCHIVE  ($SIZE)"
echo "SHA256:       $(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
