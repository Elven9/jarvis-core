#!/usr/bin/env bash
# volume.sh: save the jarvis-core data volume to a .tgz, or load one into a new volume.
#
#   deploy/volume.sh export [file]   default file: backups/<volume>-<time>.tgz
#   deploy/volume.sh import <file>   refuses when the volume exists
#
# The volume is JARVIS_VOLUME (default jarvis-data). Stop the server first: export refuses
# while a container uses the volume, so the SQLite database is not copied mid-write.
# Used by the justfile and deploy/setup.sh.

set -euo pipefail

VOLUME=${JARVIS_VOLUME:-jarvis-data}
TAR_IMAGE=debian:trixie-slim

die() {
  echo "error: $*" >&2
  exit 1
}

volume_exists() { docker volume inspect "$VOLUME" >/dev/null 2>&1; }

cmd_export() {
  local file=${1:-} dir name
  volume_exists || die "volume $VOLUME does not exist"
  if [[ -n $(docker ps -q --filter "volume=$VOLUME") ]]; then
    die "a running container uses $VOLUME; stop it first"
  fi
  [[ -n $file ]] || file="backups/$VOLUME-$(date +%Y%m%d-%H%M%S).tgz"
  mkdir -p "$(dirname "$file")"
  dir=$(cd "$(dirname "$file")" && pwd)
  name=$(basename "$file")
  docker run --rm -v "$VOLUME":/data:ro -v "$dir":/backup "$TAR_IMAGE" \
    tar --numeric-owner -czf "/backup/$name" -C /data .
  echo "exported $VOLUME to $dir/$name"
}

cmd_import() {
  local file=${1:-} dir name
  [[ -n $file ]] || die "usage: volume.sh import <file>"
  [[ -f $file ]] || die "no such file: $file"
  if volume_exists; then
    die "volume $VOLUME already exists; remove it first (docker volume rm $VOLUME)"
  fi
  dir=$(cd "$(dirname "$file")" && pwd)
  name=$(basename "$file")
  # Compose's labels, so docker compose treats the volume as its own and does not warn.
  docker volume create --label com.docker.compose.project=jarvis-core \
    --label com.docker.compose.volume=jarvis-data "$VOLUME" >/dev/null
  docker run --rm -v "$VOLUME":/data -v "$dir":/backup:ro "$TAR_IMAGE" \
    tar --numeric-owner -xzpf "/backup/$name" -C /data
  echo "imported $dir/$name into $VOLUME"
}

# Without this, a stopped daemon would look like a missing volume.
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon"

case "${1:-}" in
  export) cmd_export "${2:-}" ;;
  import) cmd_import "${2:-}" ;;
  *)
    echo "usage: volume.sh export [file] | import <file>" >&2
    exit 2
    ;;
esac
