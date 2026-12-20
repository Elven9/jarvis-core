#!/usr/bin/env bash
# setup.sh: deploy jarvis-core on a server from a git clone of this repo.
#
#   setup.sh setup            first-time setup (safe to re-run): .env, compose link,
#                             image of the pinned release; does not start the server
#   setup.sh startup          start the pinned release and wait until it answers
#   setup.sh update           deploy the release pinned in .env (JARVIS_VERSION)
#   setup.sh update --latest  pin the newest release in .env, then deploy it
#   setup.sh rollback [-y]    go back to the version before the last update
#   setup.sh stop             stop and remove the container (the data volume stays)
#   setup.sh logs             follow the server log
#   setup.sh clean-images     remove jarvis-core images the container does not use
#
# Run it from your deployment folder, outside the clone: .env, backups/ and the update
# state (.deploy-state) are kept in the current directory, and a docker-compose.yml
# symlink to the clone is put there, so plain 'docker compose' works in it:
#   cd ~/deployment/jarvis-core && src/deploy/setup.sh setup
#
# Every deploy builds the image from the release tag (git archive v<version>), never from
# the working tree. Before a new version starts, the data volume is backed up: a release
# with a migration upgrades the database on its first start and older versions then
# refuse it, so the backup is the only way back. See docs/deploy.md.

set -euo pipefail

# .env is the only source of the version; a stray value in the shell would win in compose.
unset IMAGE_TAG JARVIS_VERSION

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) # deploy/ in the clone
REPO=$(dirname "$HERE")
DEPLOY_DIR=$(pwd -P)
ENV_FILE=$DEPLOY_DIR/.env
STATE_FILE=$DEPLOY_DIR/.deploy-state
BACKUP_DIR=$DEPLOY_DIR/backups
COMPOSE_FILE=$REPO/docker-compose.yml
IMAGE=jarvis-core
CONTAINER=jarvis-core
export JARVIS_VOLUME=jarvis-data # same name as in docker-compose.yml
HEALTH_URL=http://127.0.0.1:8080/v1/sessions
HEALTH_TIMEOUT=120

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31merror:\033[0m %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
usage: setup.sh <command>

  setup             first-time setup (safe to re-run); does not start the server
  startup           start the pinned release and wait until it answers
  update            deploy the release pinned in .env (JARVIS_VERSION)
  update --latest   pin the newest release in .env, then deploy it
  rollback [-y]     go back to the version before the last update
  stop              stop and remove the container (the data volume stays)
  logs              follow the server log
  clean-images      remove jarvis-core images the container does not use
EOF
}

# --- helpers ----------------------------------------------------------------

# Last KEY=value of an env-style file ($2), without surrounding quotes. The files are
# not sourced: .env is a Docker env file, not shell.
kv_get() {
  local v
  v=$(grep -E "^$1=" "$2" 2>/dev/null | tail -n1 | cut -d= -f2-) || true
  v=${v%\"}
  v=${v#\"}
  v=${v%\'}
  v=${v#\'}
  printf '%s' "$v"
}

# Set KEY ($1) to VALUE ($2) in .env, keeping every other line and the file mode.
env_set() {
  local tmp
  tmp=$(mktemp)
  if grep -qE "^$1=" "$ENV_FILE"; then
    awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$ENV_FILE" >"$tmp"
  else
    cat "$ENV_FILE" >"$tmp"
    printf '%s=%s\n' "$1" "$2" >>"$tmp"
  fi
  cat "$tmp" >"$ENV_FILE"
  rm -f "$tmp"
}

state_get() { kv_get "$1" "$STATE_FILE"; }

# What the last update or rollback did, for rollback: state_write PREVIOUS CURRENT BACKUP MIGRATED
state_write() {
  printf 'PREVIOUS_VERSION=%s\nCURRENT_VERSION=%s\nBACKUP=%s\nMIGRATED=%s\n' "$1" "$2" "$3" "$4" >"$STATE_FILE"
}

require_tools() {
  command -v git >/dev/null || die "git is not installed"
  command -v curl >/dev/null || die "curl is not installed"
  command -v docker >/dev/null || die "docker is not installed"
  docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (is your user in the docker group?)"
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is missing ('docker compose')"
  git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    die "$REPO is not a git clone: clone the repo and run its deploy/setup.sh"
  [[ $DEPLOY_DIR != "$REPO" && $DEPLOY_DIR != "$REPO"/* ]] ||
    die "run setup.sh from your deployment folder, not inside the clone ($REPO)"
}

load_config() {
  [[ -f $ENV_FILE ]] || die "no .env in $DEPLOY_DIR: run this in your deployment folder ('setup.sh setup' creates it)"
  VERSION=$(kv_get JARVIS_VERSION "$ENV_FILE")
  [[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "JARVIS_VERSION in .env must be a release like 0.6.0, got '$VERSION'"
}

dc() { docker compose --project-directory "$DEPLOY_DIR" -f "$COMPOSE_FILE" "$@"; }

fetch_tags() {
  info "fetching release tags"
  git -C "$REPO" fetch --quiet --tags --force origin
}

# Newest release version (tag vX.Y.Z without the v); empty when there is none.
latest_release() {
  git -C "$REPO" tag -l 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 | sed 's/^v//' || true
}

# Check out the tag of a version in the clone, so the compose file and this script match
# the release. Releases from before this script cannot be deployed with it.
checkout_version() {
  git -C "$REPO" rev-parse -q --verify "refs/tags/v$1" >/dev/null ||
    die "no release v$1 (newest: v$(latest_release))"
  git -C "$REPO" cat-file -e "v$1:deploy/setup.sh" 2>/dev/null ||
    die "v$1 has no deploy/setup.sh and cannot be deployed with it; pick a newer release ('rollback' can still return to an older one)"
  [[ -z $(git -C "$REPO" status --porcelain --untracked-files=no) ]] ||
    die "$REPO has local changes; the clone must stay clean (git -C $REPO status)"
  if [[ $(git -C "$REPO" rev-parse HEAD) != $(git -C "$REPO" rev-parse "v$1^{commit}") ]]; then
    info "checking out v$1 in $REPO"
    git -C "$REPO" -c advice.detachedHead=false checkout --quiet "v$1"
  fi
}

link_compose_file() {
  ln -sfn "$COMPOSE_FILE" "$DEPLOY_DIR/docker-compose.yml"
}

image_exists() { docker image inspect "$IMAGE:$1" >/dev/null 2>&1; }

# Build jarvis-core:<version> from the release tag, unless it exists. The context is the
# tag's tree, so local files in the clone never end up in the image.
build_image() {
  if image_exists "$1"; then
    info "image $IMAGE:$1 exists"
    return 0
  fi
  info "building $IMAGE:$1 from v$1 (the running server is not touched)"
  git -C "$REPO" archive --format=tar "v$1" | docker build -t "$IMAGE:$1" -
}

# Version of the existing container (its image tag); empty when there is no container.
container_version() {
  local ref
  ref=$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null) || return 0
  printf '%s' "${ref#"$IMAGE":}"
}

show_logs() {
  warn "last lines of the $CONTAINER log:"
  docker logs --tail 25 "$CONTAINER" 2>&1 | sed 's/^/    /' >&2 || true
}

# Wait until the server answers 200 on HEALTH_URL. Fails early when the container
# stops or restarts.
wait_healthy() {
  local start=$SECONDS code status restarts restarts0
  restarts0=$(docker inspect -f '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || echo 0)
  info "waiting for $HEALTH_URL to answer (up to ${HEALTH_TIMEOUT}s)"
  while :; do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$HEALTH_URL" || true)
    if [[ $code == 200 ]]; then
      info "jarvis-core $(container_version) answers after $((SECONDS - start))s"
      return 0
    fi
    status=$(docker inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null || echo missing)
    restarts=$(docker inspect -f '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || echo 0)
    if [[ $status != running ]] || ((restarts > restarts0)) || ((SECONDS - start >= HEALTH_TIMEOUT)); then
      show_logs
      warn "jarvis-core did not come up (container: $status, restarts: $((restarts - restarts0)), last HTTP code: $code)"
      return 1
    fi
    sleep 2
  done
}

# "<schema_version> <previous_version>" from the server's "database schema ready" log
# line; empty when it has not logged it.
schema_versions() {
  local line
  line=$(docker logs "$CONTAINER" 2>&1 | grep '"database schema ready"' | tail -n1) || true
  [[ -n $line ]] || return 0
  printf '%s %s' \
    "$(sed -nE 's/.*"schema_version":([0-9]+).*/\1/p' <<<"$line")" \
    "$(sed -nE 's/.*"previous_version":([0-9]+).*/\1/p' <<<"$line")"
}

# Variable names set (not commented out) in an env file.
env_keys() { grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$1" | tr -d = | sort -u; }

# Settings deploy/.env.example has that .env lacks. .env is only listed, never changed.
report_new_env_vars() {
  local missing key
  missing=$(comm -23 <(env_keys "$HERE/.env.example") <(env_keys "$ENV_FILE"))
  if [[ -z $missing ]]; then
    return 0
  fi
  warn "$ENV_FILE lacks settings that deploy/.env.example now has; copy the ones you want:"
  while read -r key; do
    grep -E "^$key=" "$HERE/.env.example" | tail -n1 | sed 's/^/    /' >&2
  done <<<"$missing"
}

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || die "aborted, nothing changed"
}

# --- commands ---------------------------------------------------------------

cmd_setup() {
  require_tools
  if [[ ! -f $ENV_FILE ]]; then
    fetch_tags
    local latest
    latest=$(latest_release)
    [[ -n $latest ]] || die "the clone has no release tags"
    cp "$HERE/.env.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    env_set JARVIS_VERSION "$latest"
    info "created $ENV_FILE pinned to $latest"
  else
    fetch_tags
  fi
  load_config
  checkout_version "$VERSION"
  # Continue with the script of the release just checked out.
  exec "$HERE/setup.sh" _setup
}

cmd_finish_setup() {
  require_tools
  load_config
  report_new_env_vars
  mkdir -p "$BACKUP_DIR"
  link_compose_file
  info "checking docker-compose.yml and .env"
  dc config -q
  build_image "$VERSION"
  info "setup done for $VERSION"
  if [[ -n $(container_version) ]]; then
    info "a jarvis-core container exists ($(container_version)); switch to $VERSION with: $HERE/setup.sh update"
  else
    info "start it with: $HERE/setup.sh startup"
  fi
}

cmd_startup() {
  require_tools
  load_config
  image_exists "$VERSION" || die "no image $IMAGE:$VERSION; run 'setup.sh update' to build and deploy it"
  info "starting jarvis-core $VERSION"
  dc up -d --remove-orphans
  wait_healthy || die "jarvis-core did not start; full log: docker compose logs jarvis"
}

cmd_update() {
  require_tools
  load_config
  fetch_tags
  local target=$VERSION
  if [[ ${1:-} == --latest ]]; then
    target=$(latest_release)
    [[ -n $target ]] || die "the clone has no release tags"
    info "newest release: $target (pinned: $VERSION)"
  elif [[ -n ${1:-} ]]; then
    die "unknown option '$1' (usage: setup.sh update [--latest])"
  fi
  checkout_version "$target"
  if [[ $target != "$VERSION" ]]; then
    env_set JARVIS_VERSION "$target"
    info "pinned JARVIS_VERSION=$target in $ENV_FILE"
  fi
  # Continue with the script of the release just checked out.
  exec "$HERE/setup.sh" _apply-update
}

cmd_apply_update() {
  require_tools
  load_config
  report_new_env_vars
  mkdir -p "$BACKUP_DIR"
  link_compose_file
  info "checking docker-compose.yml and .env"
  dc config -q
  build_image "$VERSION"

  local current
  current=$(container_version)
  if [[ $current == "$VERSION" ]]; then
    info "$VERSION is already deployed; applying compose changes"
    dc up -d --remove-orphans
    wait_healthy || die "jarvis-core did not come up; full log: docker compose logs jarvis"
    return 0
  fi

  # From here the server is down until the new version is up (about a minute).
  if [[ -n $current ]]; then
    info "stopping jarvis-core $current"
    dc down --remove-orphans
    [[ -z $(container_version) ]] || die "container $CONTAINER still exists and is not part of this compose project; remove it (docker rm -f $CONTAINER)"
  fi

  local backup=""
  if docker volume inspect "$JARVIS_VOLUME" >/dev/null 2>&1; then
    backup="$BACKUP_DIR/$JARVIS_VOLUME-pre-$VERSION-$(date +%Y%m%d-%H%M%S).tgz"
    info "backing up $JARVIS_VOLUME"
    "$HERE/volume.sh" export "$backup" ||
      die "backup failed and the server is stopped; nothing else changed. Start ${current:-it} again with: IMAGE_TAG=$current docker compose up -d"
  else
    info "no volume $JARVIS_VOLUME yet: first deploy, nothing to back up"
  fi
  state_write "$current" "$VERSION" "$backup" unknown

  info "starting jarvis-core $VERSION"
  dc up -d --remove-orphans
  if ! wait_healthy; then
    die "jarvis-core $VERSION did not come up; full log: docker compose logs jarvis.${current:+ Go back to $current with: $HERE/setup.sh rollback}"
  fi

  local schema migrated=unknown
  schema=$(schema_versions)
  if [[ -n $schema ]]; then
    read -r new old <<<"$schema"
    if ((new > old)); then
      migrated=yes
      info "database schema migrated: $old -> $new (older versions refuse it now; rollback restores the backup)"
    else
      migrated=no
      info "database schema unchanged ($new)"
    fi
  else
    warn "no 'database schema ready' line in the log; rollback will restore the backup to be safe"
  fi
  state_write "$current" "$VERSION" "$backup" "$migrated"
  info "deployed $VERSION${backup:+; backup: $backup}"
  info "old images can be removed with: $HERE/setup.sh clean-images"
}

cmd_rollback() {
  local yes=0
  [[ ${1:-} == -y || ${1:-} == --yes ]] && yes=1
  require_tools
  load_config
  [[ -f $STATE_FILE ]] || die "no update recorded in $STATE_FILE; nothing to roll back"
  local prev cur backup migrated
  prev=$(state_get PREVIOUS_VERSION)
  cur=$(state_get CURRENT_VERSION)
  backup=$(state_get BACKUP)
  migrated=$(state_get MIGRATED)
  [[ -n $prev ]] || die "no version before $cur recorded; nothing to roll back to"
  [[ $cur == "$VERSION" ]] || warn ".env pins $VERSION, but the last update deployed $cur"

  local restore=0
  if [[ $migrated != no ]]; then
    restore=1
    [[ -f $backup ]] || die "the update may have migrated the database, and its backup is missing: '$backup'"
  fi

  info "rollback: $cur -> $prev"
  if ((restore)); then
    info "the database will be restored from $backup: everything uploaded since that update is lost"
  else
    info "the database schema did not change: the data stays as is"
  fi
  ((yes)) || confirm "Proceed?"

  if ! image_exists "$prev"; then
    fetch_tags
    build_image "$prev"
  fi
  dc down --remove-orphans
  if ((restore)); then
    docker volume rm "$JARVIS_VOLUME" >/dev/null
    "$HERE/volume.sh" import "$backup"
  fi
  env_set JARVIS_VERSION "$prev"
  info "pinned JARVIS_VERSION=$prev in $ENV_FILE"
  # Use the compose file of the old release when it has one for this script; releases
  # from before deploy/setup.sh run with the newer file, which still fits them.
  if git -C "$REPO" cat-file -e "v$prev:deploy/setup.sh" 2>/dev/null; then
    checkout_version "$prev"
  else
    warn "v$prev predates deploy/setup.sh: it runs with the compose file of v$cur"
  fi
  dc up -d --remove-orphans
  wait_healthy || die "jarvis-core $prev did not come up; full log: docker compose logs jarvis"
  state_write "" "$prev" "" ""
  info "rolled back to $prev"
}

cmd_stop() {
  require_tools
  load_config
  info "stopping jarvis-core (the data volume stays)"
  dc down --remove-orphans
}

cmd_logs() {
  require_tools
  load_config
  dc logs -f --tail 100
}

cmd_clean_images() {
  command -v docker >/dev/null || die "docker is not installed"
  local current ref removed=0
  current=$(container_version)
  while read -r ref; do
    [[ $ref == "$IMAGE:$current" || $ref == *"<none>"* ]] && continue
    info "removing $ref"
    docker rmi "$ref" >/dev/null
    removed=1
  done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' "$IMAGE")
  ((removed)) || info "no unused $IMAGE images"
  if [[ -n $current ]]; then
    info "kept $IMAGE:$current (in use); rollback rebuilds a removed version"
  fi
}

main() {
  case "${1:-}" in
    setup) cmd_setup ;;
    _setup) cmd_finish_setup ;;
    startup | start) cmd_startup ;;
    update) cmd_update "${2:-}" ;;
    _apply-update) cmd_apply_update ;;
    rollback) cmd_rollback "${2:-}" ;;
    stop) cmd_stop ;;
    logs) cmd_logs ;;
    clean-images) cmd_clean_images ;;
    "" | -h | --help | help) usage ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
