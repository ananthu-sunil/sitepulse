#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

# SitePulse EC2 bootstrap for Amazon Linux 2023.
#
# Prepares a host to run SitePulse with Docker Compose. It installs Docker and the
# Compose plugin, creates the SitePulse directories, installs the existing
# deployment files, and enables the boot-time database-secret restore unit.
#
# It does NOT pull images, deploy the application, create the database user or
# the SSM parameter, or touch any credential. It makes no AWS API calls.
#
# It is idempotent: every step checks the current state first, files are only
# replaced when their content differs, and a second run changes nothing.
#
# Usage (run as root):
#   bootstrap-ec2.sh --ref <40-character-commit-sha> [--repo <owner/name>]
#   bootstrap-ec2.sh --source-dir <path-to-a-checked-out-repository>
#
# --ref downloads the five deployment files from GitHub over HTTPS at that exact
# commit. --source-dir installs from a local copy instead.

readonly DEFAULT_REPO="ananthu-sunil/sitepulse"

# Docker Compose v2 plugin. AL2023 does not package it. The SHA-256 values are
# pinned here (taken from the release's published checksums) so the downloaded
# binary is verified against a value reviewed in Git, not one fetched at run time.
readonly COMPOSE_VERSION="v5.8.1"
readonly COMPOSE_SHA256_X86_64="cf2713394ca63900da5d00e0be12045634cea93a504e1ab2f2ae24eed7f2d359"
readonly COMPOSE_SHA256_AARCH64="e169103deb35aa6633a78eca0a2a0658275d573dd689a33c839c71badfa00cce"
readonly COMPOSE_PLUGIN_DIR="/usr/local/lib/docker/cli-plugins"
readonly COMPOSE_PLUGIN="${COMPOSE_PLUGIN_DIR}/docker-compose"

readonly APP_DIR="/opt/sitepulse"
readonly CONF_DIR="/etc/sitepulse"
readonly STATE_DIR="/var/lib/sitepulse"
readonly UNIT_NAME="sitepulse-database-secret.service"
readonly UNIT_DIR="/etc/systemd/system"
readonly DOCKER_DAEMON_JSON="/etc/docker/daemon.json"
# Same lock file the deployment and secret-restore scripts use
# (LOCK_FILE in scripts/lib/sitepulse-secret.sh).
readonly LOCK_FILE="/var/lock/sitepulse-deploy.lock"

# Repository path | install path | mode
readonly -a DEPLOY_FILES=(
  "compose.prod.yml|${APP_DIR}/compose.prod.yml|0644"
  "scripts/deploy-production.sh|${APP_DIR}/scripts/deploy-production.sh|0755"
  "scripts/restore-database-secret.sh|${APP_DIR}/scripts/restore-database-secret.sh|0755"
  "scripts/lib/sitepulse-secret.sh|${APP_DIR}/scripts/lib/sitepulse-secret.sh|0644"
  "deploy/systemd/${UNIT_NAME}|${UNIT_DIR}/${UNIT_NAME}|0644"
)

# Command the deployment scripts need | package that provides it.
readonly -a REQUIRED_COMMANDS=(
  "docker:docker"
  "aws:awscli-2"
  "curl:curl-minimal"
  "flock:util-linux"
)

# Docker's default json-file logs grow without limit; this host has a small disk.
readonly DOCKER_DAEMON_CONFIG='{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
'

staging_dir=""

log() {
  printf '[bootstrap] %s\n' "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

# shellcheck disable=SC2329  # Invoked through the EXIT trap below.
on_exit() {
  if [[ -n "$staging_dir" && -d "$staging_dir" ]]; then
    rm -rf -- "$staging_dir"
  fi
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<'EOF'
Usage:
  bootstrap-ec2.sh --ref <40-character-commit-sha> [--repo <owner/name>]
  bootstrap-ec2.sh --source-dir <path-to-a-checked-out-repository>
EOF
}

file_sha256() {
  sha256sum -- "$1" | cut -d ' ' -f 1
}

# curl with TLS only, retries and timeouts. Usage: fetch <url> <destination>
fetch() {
  curl --fail --silent --show-error --location \
    --proto '=https' --tlsv1.2 \
    --retry 3 --retry-delay 2 \
    --connect-timeout 10 --max-time 300 \
    --output "$2" "$1"
}

# Installs <source> as <destination> with <mode>, root-owned, only when the
# content, mode or owner differ. The replacement is atomic (rename).
# Sets file_changed=true when it replaced something.
file_changed="false"
install_if_changed() {
  local source="$1" destination="$2" mode="$3" temporary

  file_changed="false"

  if [[ -f "$destination" && ! -L "$destination" ]] &&
     [[ "$(file_sha256 "$source")" == "$(file_sha256 "$destination")" ]] &&
     [[ "$(stat -c '%a:%u:%g' "$destination")" == "${mode#0}:0:0" ]]; then
    log "unchanged: $destination"
    return 0
  fi

  temporary="$(mktemp "${destination}.XXXXXX")" ||
    die "Cannot create a temporary file next to $destination."

  if ! install -m "$mode" -o root -g root "$source" "$temporary" ||
     ! mv -fT -- "$temporary" "$destination"; then
    rm -f -- "$temporary"
    die "Cannot install $destination."
  fi

  file_changed="true"
  log "installed: $destination"
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

ref=""
repo="$DEFAULT_REPO"
source_dir=""

while (( $# > 0 )); do
  case "$1" in
    --ref)        [[ $# -ge 2 ]] || { usage; die "--ref needs a value."; }
                  ref="$2"; shift 2 ;;
    --repo)       [[ $# -ge 2 ]] || { usage; die "--repo needs a value."; }
                  repo="$2"; shift 2 ;;
    --source-dir) [[ $# -ge 2 ]] || { usage; die "--source-dir needs a value."; }
                  source_dir="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *)            usage; die "Unknown argument: $1" ;;
  esac
done

if [[ -n "$ref" && -n "$source_dir" ]] || [[ -z "$ref" && -z "$source_dir" ]]; then
  usage
  die "Give exactly one of --ref or --source-dir."
fi

if [[ -n "$ref" ]]; then
  [[ "$ref" =~ ^[0-9a-f]{40}$ ]] ||
    die "--ref must be a full 40-character lowercase commit SHA (a branch or tag name is not accepted: it can move)."
  [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] ||
    die "--repo must look like owner/name."
fi

if [[ -n "$source_dir" ]]; then
  [[ -d "$source_dir" ]] || die "Source directory not found: $source_dir"
fi

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------

[[ "$(id -u)" -eq 0 ]] ||
  die "Run this script as root (for example through SSM Run Command)."

# shellcheck disable=SC1091
os_id="$(. /etc/os-release && printf '%s %s' "${ID:-}" "${VERSION_ID:-}")"
[[ "$os_id" == "amzn 2023" ]] ||
  die "This script supports Amazon Linux 2023 only (found: ${os_id:-unknown})."

case "$(uname -m)" in
  x86_64)  compose_arch="x86_64";  compose_sha256="$COMPOSE_SHA256_X86_64" ;;
  aarch64) compose_arch="aarch64"; compose_sha256="$COMPOSE_SHA256_AARCH64" ;;
  *)       die "Unsupported CPU architecture: $(uname -m)" ;;
esac

for command in dnf systemctl sha256sum install mktemp stat mv; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required system command not found: $command"
done

# ---------------------------------------------------------------------------
# 1. Host packages. Only what is missing is installed; nothing is upgraded.
# ---------------------------------------------------------------------------

for entry in "${REQUIRED_COMMANDS[@]}"; do
  command_name="${entry%%:*}"
  package="${entry##*:}"

  if command -v "$command_name" >/dev/null 2>&1; then
    log "present: $command_name"
  else
    log "installing package $package (provides $command_name)"
    dnf install -y "$package" >/dev/null ||
      die "Could not install package: $package"
    command -v "$command_name" >/dev/null 2>&1 ||
      die "Package $package did not provide $command_name."
  fi
done

# ---------------------------------------------------------------------------
# 2. Do not change deployment files while a deployment is running.
# ---------------------------------------------------------------------------

exec 9>"$LOCK_FILE" ||
  die "Cannot open lock file: $LOCK_FILE"

flock --nonblock 9 ||
  die "A SitePulse deployment or secret restore is running (lock: $LOCK_FILE). Nothing was changed. Retry when it has finished."

# ---------------------------------------------------------------------------
# 3. Obtain and verify the deployment files in a private staging directory.
#    Nothing is installed unless every file is present and sane.
# ---------------------------------------------------------------------------

staging_dir="$(mktemp -d)" ||
  die "Cannot create a staging directory."

for entry in "${DEPLOY_FILES[@]}"; do
  relative="${entry%%|*}"
  mkdir -p -- "${staging_dir}/$(dirname -- "$relative")"

  if [[ -n "$ref" ]]; then
    fetch "https://raw.githubusercontent.com/${repo}/${ref}/${relative}" "${staging_dir}/${relative}" ||
      die "Could not download ${relative} at commit ${ref} from ${repo}."
  else
    [[ -f "${source_dir}/${relative}" ]] ||
      die "Missing in source directory: ${relative}"
    cp -- "${source_dir}/${relative}" "${staging_dir}/${relative}"
  fi

  [[ -s "${staging_dir}/${relative}" ]] ||
    die "Empty file: ${relative}"
done

for entry in "${DEPLOY_FILES[@]}"; do
  relative="${entry%%|*}"
  if grep -q $'\r' "${staging_dir}/${relative}"; then
    die "${relative} has Windows (CRLF) line endings. Install from a Linux checkout or a git ref; the repository's .gitattributes keeps these files LF."
  fi
done

for relative in scripts/deploy-production.sh scripts/restore-database-secret.sh scripts/lib/sitepulse-secret.sh; do
  bash -n "${staging_dir}/${relative}" ||
    die "Syntax error in ${relative}; refusing to install."
done

grep -q '^services:' "${staging_dir}/compose.prod.yml" ||
  die "compose.prod.yml does not look like a Compose file."

grep -qx "ExecStart=${APP_DIR}/scripts/restore-database-secret.sh" "${staging_dir}/deploy/systemd/${UNIT_NAME}" ||
  die "The systemd unit does not run ${APP_DIR}/scripts/restore-database-secret.sh."

# ---------------------------------------------------------------------------
# 4. Directories. Existing contents (production.env, state, secrets) are kept.
# ---------------------------------------------------------------------------

install -d -m 0755 -o root -g root "$APP_DIR" "${APP_DIR}/scripts" "${APP_DIR}/scripts/lib" "$STATE_DIR"
# Holds production.env (non-secret settings); readable by root only.
install -d -m 0750 -o root -g root "$CONF_DIR"
log "directories ready: $APP_DIR $CONF_DIR $STATE_DIR"

# ---------------------------------------------------------------------------
# 5. Docker Engine: log rotation, then enable and start the service.
# ---------------------------------------------------------------------------

install -d -m 0755 -o root -g root "$(dirname -- "$DOCKER_DAEMON_JSON")"

docker_config_written="false"
if [[ ! -e "$DOCKER_DAEMON_JSON" ]]; then
  printf '%s' "$DOCKER_DAEMON_CONFIG" > "${staging_dir}/daemon.json"
  install_if_changed "${staging_dir}/daemon.json" "$DOCKER_DAEMON_JSON" 0644
  docker_config_written="$file_changed"
elif [[ "$(<"$DOCKER_DAEMON_JSON")"$'\n' == "$DOCKER_DAEMON_CONFIG" ]]; then
  log "unchanged: $DOCKER_DAEMON_JSON"
else
  log "WARNING: $DOCKER_DAEMON_JSON already exists with different content; leaving it unchanged."
fi

if systemctl is-active --quiet docker.service; then
  if [[ "$docker_config_written" == "true" ]]; then
    if [[ -n "$(docker ps -q)" ]]; then
      log "WARNING: Docker is running containers; restart it at a convenient time to apply $DOCKER_DAEMON_JSON."
    else
      systemctl restart docker.service ||
        die "Could not restart docker.service."
      log "restarted docker.service to apply log rotation"
    fi
  fi
else
  systemctl enable --now docker.service ||
    die "Could not enable and start docker.service."
  log "enabled and started docker.service"
fi

systemctl is-enabled --quiet docker.service ||
  systemctl enable docker.service ||
  die "Could not enable docker.service."

# ---------------------------------------------------------------------------
# 6. Docker Compose v2 plugin, verified against the pinned SHA-256.
# ---------------------------------------------------------------------------

if [[ -f "$COMPOSE_PLUGIN" && ! -L "$COMPOSE_PLUGIN" && "$(file_sha256 "$COMPOSE_PLUGIN")" == "$compose_sha256" ]]; then
  log "unchanged: Docker Compose ${COMPOSE_VERSION}"
else
  compose_url="https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-${compose_arch}"
  log "downloading Docker Compose ${COMPOSE_VERSION} (${compose_arch})"

  fetch "$compose_url" "${staging_dir}/docker-compose" ||
    die "Could not download Docker Compose from $compose_url"

  [[ "$(file_sha256 "${staging_dir}/docker-compose")" == "$compose_sha256" ]] ||
    die "Docker Compose checksum mismatch; refusing to install it."

  install -d -m 0755 -o root -g root /usr/local/lib/docker "$COMPOSE_PLUGIN_DIR"
  install_if_changed "${staging_dir}/docker-compose" "$COMPOSE_PLUGIN" 0755
fi

docker compose version >/dev/null 2>&1 ||
  die "Docker Compose is installed but 'docker compose version' fails."

# ---------------------------------------------------------------------------
# 7. SitePulse deployment files and the boot-time secret restore unit.
# ---------------------------------------------------------------------------

unit_changed="false"
for entry in "${DEPLOY_FILES[@]}"; do
  IFS='|' read -r relative destination mode <<<"$entry"
  install_if_changed "${staging_dir}/${relative}" "$destination" "$mode"
  if [[ "$relative" == "deploy/systemd/${UNIT_NAME}" ]]; then
    unit_changed="$file_changed"
  fi
done

if [[ "$unit_changed" == "true" ]]; then
  systemctl daemon-reload ||
    die "systemctl daemon-reload failed."
fi

if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify "${UNIT_DIR}/${UNIT_NAME}" ||
    log "WARNING: systemd-analyze reported problems with ${UNIT_NAME} (see above)."
fi

# Enable only. The unit has ConditionPathExists=/var/lib/sitepulse/aws-region, so
# it does nothing until the first deployment has recorded that file. It is not
# started now: the database URL parameter does not exist yet.
if systemctl is-enabled --quiet "$UNIT_NAME"; then
  log "unchanged: ${UNIT_NAME} already enabled"
else
  systemctl enable "$UNIT_NAME" ||
    die "Could not enable ${UNIT_NAME}."
  log "enabled: ${UNIT_NAME}"
fi

# ---------------------------------------------------------------------------
# 8. Verify and summarise.
# ---------------------------------------------------------------------------

systemctl is-active --quiet docker.service ||
  die "docker.service is not active."

for entry in "${REQUIRED_COMMANDS[@]}"; do
  command -v "${entry%%:*}" >/dev/null 2>&1 ||
    die "Required command missing after bootstrap: ${entry%%:*}"
done
for command in grep install mktemp mv stat chown chmod; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required command missing after bootstrap: $command"
done

log "---- summary ----"
log "docker:  $(docker --version)"
log "compose: $(docker compose version)"
for entry in "${DEPLOY_FILES[@]}"; do
  IFS='|' read -r _ destination _ <<<"$entry"
  log "sha256 $(file_sha256 "$destination")  $destination"
done
log "Bootstrap complete. Nothing was pulled or deployed."
log "Next: create the database user and the SSM parameter, then run ${APP_DIR}/scripts/deploy-production.sh."
