#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${CLAUDE_IMAGE:-claude-code}"
CONTAINER_LABEL="app=claude-code"
ENVIRONMENT_LABEL_KEY="claude-code.environment"
PACKAGES_LABEL_KEY="claude-code.packages"
VERSION_LABEL_KEY="claude-code.version"
DEFAULT_ENVIRONMENT="default"
ENVIRONMENT_NAME_PATTERN='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
PACKAGE_NAME_PATTERN='^[A-Za-z0-9][A-Za-z0-9+._~=<>@-]*$'
ENVIRONMENTS_DIR="${CLAUDE_ENVIRONMENTS_DIR:-$SCRIPT_DIR/environments}"
HOME_VOLUME="${CLAUDE_HOME_VOLUME:-claude-home}"
MEMORY_FILE="${CLAUDE_MEMORY_FILE:-$HOME/.claude/CLAUDE.md}"
AGENTS_DIR="${CLAUDE_AGENTS_DIR:-$HOME/.claude/agents}"
MEMORY_FILE_EXPLICIT=false
[[ -n "${CLAUDE_MEMORY_FILE:-}" ]] && MEMORY_FILE_EXPLICIT=true
AGENTS_DIR_EXPLICIT=false
[[ -n "${CLAUDE_AGENTS_DIR:-}" ]] && AGENTS_DIR_EXPLICIT=true
GH_TOKEN_FILE="${CLAUDE_GH_TOKEN_FILE:-$HOME/.config/claude-code/gh-token}"
GH_TOKEN_FILE_EXPLICIT=false
[[ -n "${CLAUDE_GH_TOKEN_FILE:-}" ]] && GH_TOKEN_FILE_EXPLICIT=true
CONTAINER_GH_TOKEN_DIR=/run/secrets/claude-code
WORKSPACE="$(cd "${CLAUDE_WORKSPACE:-$PWD}" && pwd)"
WORKSPACE_LABEL="claude-code.workspace=$WORKSPACE"
ENVIRONMENT=""
SHELL_MODE=false
REBUILD=false

list_environments() {
  local file
  local found=false
  for file in "$ENVIRONMENTS_DIR"/*; do
    if [[ -f "$file" ]]; then
      echo "  ${file##*/}"
      found=true
    fi
  done
  $found || echo "  (none)"
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [--shell] [--rebuild] [--memory-file FILE] [--agents-dir DIR] [ENVIRONMENT]

Starts a Claude Code container for the current directory. If stopped
containers exist for the directory and environment, offers a choice of
resuming one of them or starting a new one. Running containers are left
alone, so each run starts a separate Claude Code session. The current
directory is mounted at /src.

ENVIRONMENT names a file in $ENVIRONMENTS_DIR
listing extra Alpine packages, one per line. Its image is $IMAGE:ENVIRONMENT,
built on demand and rebuilt when the package list changes. Defaults to
"$DEFAULT_ENVIRONMENT".

Environments:
$(list_environments)

Options:
  -s, --shell             Open a bash shell in the container instead of Claude Code.
                          Claude Code keeps running in the background. Running
                          containers are also offered.
  -r, --rebuild           Offer to rebuild the environment's image with the latest
                          Claude Code release, then continue. Existing containers keep
                          the image they were created from.
  -m, --memory-file FILE  Mount FILE read-only as the global CLAUDE.md in new containers.
                          Defaults to ~/.claude/CLAUDE.md, mounted only if it exists.
                          Existing containers keep the memory file they were created with.
  -a, --agents-dir DIR    Mount DIR read-only as the global agents directory
                          (/root/.claude/agents) in new containers. Defaults to
                          ~/.claude/agents, mounted only if it exists. Existing
                          containers keep the agents directory they were created with.
  -h, --help              Show this help.
EOF
}

while (($#)); do
  case "$1" in
    -s | --shell) SHELL_MODE=true ;;
    -r | --rebuild) REBUILD=true ;;
    -m | --memory-file)
      if (($# < 2)); then
        usage >&2
        exit 1
      fi
      MEMORY_FILE="$2"
      MEMORY_FILE_EXPLICIT=true
      shift
      ;;
    -a | --agents-dir)
      if (($# < 2)); then
        usage >&2
        exit 1
      fi
      AGENTS_DIR="$2"
      AGENTS_DIR_EXPLICIT=true
      shift
      ;;
    -h | --help) usage; exit 0 ;;
    -*) usage >&2; exit 1 ;;
    *)
      if [[ -n "$ENVIRONMENT" ]]; then
        usage >&2
        exit 1
      fi
      ENVIRONMENT="$1"
      ;;
  esac
  shift
done
ENVIRONMENT="${ENVIRONMENT:-$DEFAULT_ENVIRONMENT}"

if [[ "${IMAGE##*/}" == *:* ]]; then
  echo "CLAUDE_IMAGE must be an image name without a tag: $IMAGE" >&2
  exit 1
fi

if [[ ! "$ENVIRONMENT" =~ $ENVIRONMENT_NAME_PATTERN ]]; then
  echo "Invalid environment name: $ENVIRONMENT" >&2
  echo "Use letters, digits, '_', '.' and '-', not starting with '.' or '-'." >&2
  exit 1
fi
IMAGE_REF="$IMAGE:$ENVIRONMENT"
ENVIRONMENT_LABEL="$ENVIRONMENT_LABEL_KEY=$ENVIRONMENT"

# Prints the packages in an environment file, one per line, sorted and
# de-duplicated. Text after '#' is ignored, and several packages may share a line.
read_environment_file() {
  sed -e 's/#.*//' "$1" | tr -s '[:space:]' '\n' | sed '/^$/d' | LC_ALL=C sort -u
}

# Sets ENVIRONMENT_PACKAGES to the environment's packages, space-separated.
# A missing file is an error, except for the default environment, which then
# has no extra packages.
load_environment_packages() {
  local file="$ENVIRONMENTS_DIR/$ENVIRONMENT"
  ENVIRONMENT_PACKAGES=""
  if [[ ! -f "$file" ]]; then
    [[ "$ENVIRONMENT" == "$DEFAULT_ENVIRONMENT" ]] && return
    echo "Environment not found: $file" >&2
    echo "Environments:" >&2
    list_environments >&2
    exit 1
  fi
  local packages invalid_packages
  packages="$(read_environment_file "$file")"
  invalid_packages="$(printf '%s\n' "$packages" | sed '/^$/d' | grep -vE "$PACKAGE_NAME_PATTERN" || true)"
  if [[ -n "$invalid_packages" ]]; then
    echo "Invalid package names in $file:" >&2
    printf '%s\n' "$invalid_packages" | sed 's/^/  /' >&2
    exit 1
  fi
  ENVIRONMENT_PACKAGES="$(printf '%s' "$packages" | tr '\n' ' ')"
}

load_environment_packages

containers_with_status() {
  local status_filters=()
  local status
  for status in "$@"; do
    status_filters+=(--filter "status=$status")
  done
  docker ps --all --quiet \
    --filter "label=$CONTAINER_LABEL" \
    --filter "label=$WORKSPACE_LABEL" \
    --filter "label=$ENVIRONMENT_LABEL" \
    "${status_filters[@]}"
}

user_confirms() {
  local answer
  read -r -p "$1 [Y/n] " answer
  [[ -z "$answer" || "$answer" =~ ^[Yy] ]]
}

latest_claude_code_version() {
  local version
  version="$(
    curl --fail --silent --show-error --location \
      https://registry.npmjs.org/-/package/@anthropic-ai/claude-code/dist-tags |
      sed -nE 's/.*"latest":"([^"]+)".*/\1/p'
  )"
  if [[ -z "$version" ]]; then
    echo "Could not determine the latest Claude Code version from the npm registry." >&2
    exit 1
  fi
  echo "$version"
}

build_image() {
  local version="$1"
  echo "Building $IMAGE_REF with Claude Code $version from $SCRIPT_DIR..."
  docker build \
    --build-arg "CLAUDE_CODE_VERSION=$version" \
    --build-arg "PACKAGES=$ENVIRONMENT_PACKAGES" \
    --label "$ENVIRONMENT_LABEL" \
    --label "$PACKAGES_LABEL_KEY=$ENVIRONMENT_PACKAGES" \
    --label "$VERSION_LABEL_KEY=$version" \
    --tag "$IMAGE_REF" \
    "$SCRIPT_DIR"
}

image_label() {
  docker image inspect --format "{{index .Config.Labels \"$1\"}}" "$IMAGE_REF"
}

# Builds the environment's image if it is missing. If the environment's
# package list no longer matches the one the image was built with, offers to
# rebuild it with the same Claude Code version.
ensure_image_is_current() {
  local version
  if ! docker image inspect "$IMAGE_REF" >/dev/null 2>&1; then
    version="$(latest_claude_code_version)"
    if ! user_confirms "Image '$IMAGE_REF' not found. Build it with Claude Code $version?"; then
      echo "Cannot start a container without an image." >&2
      exit 1
    fi
    build_image "$version"
    return
  fi
  if [[ "$(image_label "$PACKAGES_LABEL_KEY")" == "$ENVIRONMENT_PACKAGES" ]]; then
    return
  fi
  version="$(image_label "$VERSION_LABEL_KEY")"
  [[ -n "$version" ]] || version="$(latest_claude_code_version)"
  echo "The package list for '$ENVIRONMENT' has changed since $IMAGE_REF was built."
  if user_confirms "Rebuild $IMAGE_REF with Claude Code $version?"; then
    build_image "$version"
  else
    echo "Continuing with the existing image."
  fi
}

offer_rebuild() {
  local version
  version="$(latest_claude_code_version)"
  if user_confirms "Rebuild $IMAGE_REF with Claude Code $version?"; then
    build_image "$version"
  fi
}

open_shell_in() {
  exec docker exec --interactive --tty "$1" bash
}

start_new_container() {
  local run_options=(
    --interactive --tty
    --label "$CONTAINER_LABEL"
    --label "$WORKSPACE_LABEL"
    --label "$ENVIRONMENT_LABEL"
    --volume "$HOME_VOLUME:/root/.claude"
    --volume "$WORKSPACE:/src"
  )
  if [[ -f "$MEMORY_FILE" ]]; then
    local absolute_memory_file
    absolute_memory_file="$(cd "$(dirname "$MEMORY_FILE")" && pwd)/$(basename "$MEMORY_FILE")"
    run_options+=(--volume "$absolute_memory_file:/root/.claude/CLAUDE.md:ro")
  elif $MEMORY_FILE_EXPLICIT; then
    echo "Memory file not found: $MEMORY_FILE" >&2
    exit 1
  fi
  if [[ -d "$AGENTS_DIR" ]]; then
    local absolute_agents_dir
    absolute_agents_dir="$(cd "$AGENTS_DIR" && pwd)"
    run_options+=(--volume "$absolute_agents_dir:/root/.claude/agents:ro")
  elif $AGENTS_DIR_EXPLICIT; then
    echo "Agents directory not found: $AGENTS_DIR" >&2
    exit 1
  fi
  if [[ -f "$GH_TOKEN_FILE" ]]; then
    local gh_token_dir
    gh_token_dir="$(cd "$(dirname "$GH_TOKEN_FILE")" && pwd)"
    run_options+=(
      --volume "$gh_token_dir:$CONTAINER_GH_TOKEN_DIR:ro"
      --env "GH_TOKEN_FILE=$CONTAINER_GH_TOKEN_DIR/$(basename "$GH_TOKEN_FILE")"
    )
  elif $GH_TOKEN_FILE_EXPLICIT; then
    echo "GitHub token file not found: $GH_TOKEN_FILE" >&2
    exit 1
  fi
  ensure_image_is_current
  echo "Starting a new $ENVIRONMENT Claude Code container for $WORKSPACE..."
  if $SHELL_MODE; then
    open_shell_in "$(docker run --detach "${run_options[@]}" "$IMAGE_REF")"
  fi
  exec docker run "${run_options[@]}" "$IMAGE_REF"
}

describe_container() {
  docker inspect --format '{{.Name}} ({{.State.Status}}, created {{.Created}})' "$1" | sed 's|^/||'
}

choose_container() {
  local containers=("$@")
  local index
  echo "$ENVIRONMENT containers for $WORKSPACE:"
  for index in "${!containers[@]}"; do
    echo "  $((index + 1))) $(describe_container "${containers[$index]}")"
  done
  echo "  n) Start a new container"
  local answer
  while true; do
    read -r -p "Choose a container [1]: " answer
    answer="${answer:-1}"
    if [[ "$answer" =~ ^[Nn]$ ]]; then
      CHOSEN_CONTAINER=""
      return
    fi
    if [[ "$answer" =~ ^[0-9]+$ ]] && ((answer >= 1 && answer <= ${#containers[@]})); then
      CHOSEN_CONTAINER="${containers[$((answer - 1))]}"
      return
    fi
    echo "Enter a number from 1 to ${#containers[@]}, or n." >&2
  done
}

resume_container() {
  local container="$1"
  echo "Starting container $(describe_container "$container")"
  if $SHELL_MODE; then
    docker start "$container" >/dev/null
    open_shell_in "$container"
  fi
  exec docker start --attach --interactive "$container"
}

if $REBUILD; then
  offer_rebuild
fi

if $SHELL_MODE; then
  candidate_statuses=(running exited created)
else
  candidate_statuses=(exited created)
fi
candidate_containers=()
while IFS= read -r container; do
  candidate_containers+=("$container")
done < <(containers_with_status "${candidate_statuses[@]}")

if ((${#candidate_containers[@]} > 0)); then
  choose_container "${candidate_containers[@]}"
  if [[ -n "$CHOSEN_CONTAINER" ]]; then
    resume_container "$CHOSEN_CONTAINER"
  fi
fi

start_new_container
