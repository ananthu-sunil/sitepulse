#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# SitePulse production deployment executor.
# Usage: deploy-production.sh <release-sha> <aws-region> <ecr-registry>
#
# The production database URL is read from AWS Systems Manager Parameter Store
# (SecureString) using the EC2 instance role and written to a short-lived,
# root-controlled file on tmpfs. Docker Compose mounts that file read-only into
# the server, worker and migration containers as a secret, and the applications
# read it through DATABASE_URL_FILE. The URL is never placed in a container
# environment variable, so it does not appear in `docker inspect`.
#
# The file is removed when this script exits, on success or failure.

readonly APP_DIR="/opt/sitepulse"
readonly COMPOSE_FILE="${APP_DIR}/compose.prod.yml"
# Optional file for NON-secret configuration (for example SCAN_INTERVAL_MS).
readonly ENV_FILE="/etc/sitepulse/production.env"
readonly LOCK_FILE="/var/lock/sitepulse-deploy.lock"
readonly DATABASE_URL_PARAMETER="/sitepulse/production/database-url"
# Runtime secret storage. /run must be memory backed (tmpfs); verified below.
readonly RUNTIME_DIR="/run"
readonly SECRET_ROOT="${RUNTIME_DIR}/sitepulse"
readonly SECRET_DIR_PREFIX="deploy"
readonly SECRET_FILE_NAME="database-url"
readonly HEALTH_URL="http://127.0.0.1:8080/api/ready"
readonly HEALTH_ATTEMPTS=24
readonly HEALTH_INTERVAL_SECONDS=5
readonly FAILURE_LOG_LINES=50

# Set to "true" once application containers may have been modified.
rollout_started="false"
database_url=""
# Exactly the paths this run created. Cleanup removes nothing else.
secret_dir=""
secret_file=""

log() {
  printf '[deploy] %s\n' "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

# Replaces the database URL, and the password inside it, with a marker.
redact() {
  local line password=""

  if [[ "$database_url" =~ ^[a-z]+://[^:/@]*:([^@]*)@ ]]; then
    password="${BASH_REMATCH[1]}"
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$database_url" ]]; then
      line="${line//"$database_url"/[REDACTED]}"
    fi
    if [[ -n "$password" ]]; then
      line="${line//"$password"/[REDACTED]}"
    fi
    printf '%s\n' "$line"
  done
}

# Removes only the file and directory created by this run.
# shellcheck disable=SC2329  # Invoked from on_exit.
remove_secret_file() {
  if [[ -n "$secret_file" ]]; then
    rm -f -- "$secret_file" || true

    if [[ -e "$secret_file" ]]; then
      log "WARNING: could not remove the runtime secret file: $secret_file"
      log "Remove it manually: rm -f -- '$secret_file'"
    else
      log "Runtime secret file removed."
    fi
  fi

  if [[ -n "$secret_dir" ]]; then
    rmdir -- "$secret_dir" 2>/dev/null || true
  fi
}

# shellcheck disable=SC2329  # Invoked through the EXIT trap below.
on_exit() {
  local status=$?

  # Never leave the credential on disk, whatever happened.
  remove_secret_file

  if (( status != 0 )) && [[ "$rollout_started" == "true" ]]; then
    log "DEPLOYMENT FAILED AFTER APPLICATION ROLLOUT STARTED (exit ${status})."
    log "Running services may be a mix of old and new releases."
    log "No automatic rollback was performed. Database data was not touched."
    show_failure_diagnostics
  fi
}
trap on_exit EXIT
# Convert signals into a normal exit so the EXIT trap (and cleanup) always runs.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ $# -ne 3 ]]; then
  die "Usage: $0 <40-character-release-sha> <aws-region> <ecr-registry>"
fi

release_sha="$1"
aws_region="$2"
ecr_registry="$3"

# The database URL must only ever arrive through Parameter Store.
unset DATABASE_URL DATABASE_URL_FILE DATABASE_URL_SECRET_FILE

# ---------------------------------------------------------------------------
# 1. Validate configuration (no state is modified).
# ---------------------------------------------------------------------------

[[ "$release_sha" =~ ^[0-9a-f]{40}$ ]] ||
  die "Release SHA must be a full 40-character lowercase commit SHA."

[[ "$aws_region" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ||
  die "Invalid AWS region format."

[[ "$ecr_registry" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com$ ]] ||
  die "ECR registry must be an AWS commercial-region registry hostname."

[[ "$(id -u)" -eq 0 ]] ||
  die "Run this deployment executor as root through the approved deployment mechanism."

for command in docker aws curl flock grep install mktemp stat chown chmod; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required command not found: $command"
done

docker compose version >/dev/null 2>&1 ||
  die "The Docker Compose plugin is not available."

[[ -f "$COMPOSE_FILE" ]] ||
  die "Production Compose file not found: $COMPOSE_FILE"

# The credential must only ever be written to memory-backed storage.
runtime_fs_type="$(stat -f -c '%T' "$RUNTIME_DIR")" ||
  die "Cannot determine the filesystem type of $RUNTIME_DIR."

[[ "$runtime_fs_type" == "tmpfs" || "$runtime_fs_type" == "ramfs" ]] ||
  die "$RUNTIME_DIR is not memory backed (filesystem: $runtime_fs_type). Refusing to write the database credential to disk-backed storage."

compose_env_args=()

if [[ -e "$ENV_FILE" ]]; then
  [[ -f "$ENV_FILE" && -r "$ENV_FILE" ]] ||
    die "Environment file exists but is not a readable regular file: $ENV_FILE"

  env_mode="$(stat -c '%a' "$ENV_FILE")"

  [[ "$env_mode" == "600" ]] ||
    die "Environment file must have permissions 600: $ENV_FILE"

  if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DATABASE_URL(_FILE)?[[:space:]]*=' "$ENV_FILE"; then
    die "DATABASE_URL and DATABASE_URL_FILE must not be defined in $ENV_FILE. The database URL comes from Parameter Store."
  fi

  compose_env_args=(--env-file "$ENV_FILE")
else
  # Explicitly disable Compose's automatic ${APP_DIR}/.env lookup.
  compose_env_args=(--env-file /dev/null)
  log "No environment file at $ENV_FILE; using Compose defaults for non-secret settings."
fi

# ---------------------------------------------------------------------------
# 2. Acquire the deployment lock before any deployment mutation.
#    The lock is tied to file descriptor 9 and is released by the kernel when
#    this process exits, however it exits.
# ---------------------------------------------------------------------------

exec 9>"$LOCK_FILE" ||
  die "Cannot open lock file: $LOCK_FILE"

flock --nonblock 9 ||
  die "Another deployment is already running (lock: $LOCK_FILE). Nothing was changed."

log "Deployment lock acquired."

export AWS_REGION="$aws_region"
export AWS_DEFAULT_REGION="$aws_region"
export RELEASE_SHA="$release_sha"
export ECR_REGISTRY="$ecr_registry"

compose() {
  docker compose \
    ${compose_env_args[@]+"${compose_env_args[@]}"} \
    --file "$COMPOSE_FILE" \
    "$@"
}

verify_service_running() {
  local service="$1"
  local container_id
  local container_env
  local state

  container_id="$(compose ps -q "$service")"

  [[ -n "$container_id" ]] ||
    die "No container found for service: $service"

  state="$(docker inspect --format '{{.State.Status}}' "$container_id")"

  [[ "$state" == "running" ]] ||
    die "Service $service is not running; state: $state"

  # The credential must never be present in container metadata. The variable
  # list is captured first so grep cannot race the pipe under pipefail.
  container_env="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_id")" ||
    die "Could not inspect the environment of service: $service"

  if grep -q '^DATABASE_URL=' <<<"$container_env"; then
    die "Service $service has DATABASE_URL in its container environment. This must never happen."
  fi
}

# shellcheck disable=SC2329  # Invoked from on_exit.
show_failure_diagnostics() {
  log "Container status:"
  compose ps --all 2>&1 | redact || true

  local service
  for service in server worker client; do
    log "Last ${FAILURE_LOG_LINES} log lines for ${service} (credentials redacted):"
    compose logs --no-color --tail "$FAILURE_LOG_LINES" "$service" 2>&1 | redact || true
  done
}

# Prints the numeric UID or GID that an image runs as (flag: -u or -g).
image_identity() {
  local image="$1"
  local flag="$2"
  local value

  value="$(docker run --rm --network none --entrypoint id "$image" "$flag")" ||
    die "Could not determine the runtime user of image: $image"

  [[ "$value" =~ ^[0-9]+$ ]] ||
    die "Unexpected identity output for image: $image"

  printf '%s\n' "$value"
}

# ---------------------------------------------------------------------------
# 3. Prepare private runtime secret storage (still no application changes).
# ---------------------------------------------------------------------------

install -d -m 0700 -o root -g root "$SECRET_ROOT" ||
  die "Cannot create $SECRET_ROOT."

[[ -d "$SECRET_ROOT" && ! -L "$SECRET_ROOT" ]] ||
  die "$SECRET_ROOT must be a real directory, not a symlink."

[[ "$(stat -c '%u:%a' "$SECRET_ROOT")" == "0:700" ]] ||
  die "$SECRET_ROOT must be owned by root with mode 700."

# Remove leftovers from a run that was killed without cleanup (for example
# SIGKILL). Only directories created by this script are touched, and only the
# secret file inside them; rmdir refuses to remove a non-empty directory.
shopt -s nullglob
for stale_dir in "$SECRET_ROOT/${SECRET_DIR_PREFIX}."*; do
  if [[ -d "$stale_dir" && ! -L "$stale_dir" ]]; then
    rm -f -- "${stale_dir}/${SECRET_FILE_NAME}"
    rmdir -- "$stale_dir" 2>/dev/null ||
      log "WARNING: left unexpected contents in stale directory: $stale_dir"
  fi
done
shopt -u nullglob

# ---------------------------------------------------------------------------
# 4. Retrieve the database connection string from Parameter Store.
#    Doubles as the check that the instance identity can read the parameter.
# ---------------------------------------------------------------------------

log "Retrieving database connection string from Parameter Store (${DATABASE_URL_PARAMETER})."

database_url="$(
  aws ssm get-parameter \
    --region "$aws_region" \
    --name "$DATABASE_URL_PARAMETER" \
    --with-decryption \
    --query 'Parameter.Value' \
    --output text
)" ||
  die "Could not read ${DATABASE_URL_PARAMETER}. Check the instance role (ssm:GetParameter, kms:Decrypt) and the region."

[[ -n "$database_url" && "$database_url" != "None" ]] ||
  die "Parameter ${DATABASE_URL_PARAMETER} is empty."

[[ "$database_url" =~ ^postgres(ql)?://[^[:space:]]+$ ]] ||
  die "Parameter ${DATABASE_URL_PARAMETER} is not a postgres:// or postgresql:// URL."

log "Database connection string retrieved."

# Write the secret file. `printf` is a shell builtin, so the value is never
# placed on any command line. The directory is new and unique to this run.
secret_dir="$(mktemp -d "${SECRET_ROOT}/${SECRET_DIR_PREFIX}.XXXXXX")" ||
  die "Cannot create a private directory under $SECRET_ROOT."
secret_file="${secret_dir}/${SECRET_FILE_NAME}"

( set -o noclobber; printf '%s' "$database_url" > "$secret_file" ) ||
  die "Cannot write the runtime secret file."

# Owned by root and unreadable by others until the container user is known.
chmod 0400 "$secret_file" ||
  die "Cannot restrict permissions on the runtime secret file."

# Compose reads the file path (not the value) from this variable.
export DATABASE_URL_SECRET_FILE="$secret_file"

# ---------------------------------------------------------------------------
# 5. Validate the Compose configuration. The rendered configuration contains
#    only the secret file path, never its contents.
# ---------------------------------------------------------------------------

log "Validating production Compose configuration."
compose config --quiet >/dev/null 2>&1 ||
  die "Production Compose configuration is invalid (run 'docker compose config' manually with RELEASE_SHA, ECR_REGISTRY and DATABASE_URL_SECRET_FILE set)."

# ---------------------------------------------------------------------------
# 6. Authenticate to ECR and pull every image before touching running services.
# ---------------------------------------------------------------------------

log "Authenticating to ECR using the EC2 AWS identity."
aws ecr get-login-password --region "$aws_region" |
  docker login \
    --username AWS \
    --password-stdin "$ecr_registry" >/dev/null ||
  die "ECR authentication failed."

log "Pulling all application images for release $release_sha."
compose pull server worker client ||
  die "Image pull failed; migration has not been started and running services are unchanged."

# ---------------------------------------------------------------------------
# 7. Give the secret file to the non-root user the containers run as.
#    Compose bind-mounts the file, so the container sees the host file's
#    ownership. Mode 0400 keeps it unreadable to every other user.
# ---------------------------------------------------------------------------

server_image="${ecr_registry}/sitepulse/server:${release_sha}"
worker_image="${ecr_registry}/sitepulse/worker:${release_sha}"

server_uid="$(image_identity "$server_image" -u)"
server_gid="$(image_identity "$server_image" -g)"
worker_uid="$(image_identity "$worker_image" -u)"
worker_gid="$(image_identity "$worker_image" -g)"

[[ "$server_uid:$server_gid" == "$worker_uid:$worker_gid" ]] ||
  die "Server and worker images run as different users; one secret file cannot serve both."

(( server_uid != 0 )) ||
  die "The application images run as root. Refusing to deploy."

chown "${server_uid}:${server_gid}" "$secret_file" ||
  die "Cannot set ownership of the runtime secret file."
chmod 0400 "$secret_file" ||
  die "Cannot restrict permissions on the runtime secret file."

# ---------------------------------------------------------------------------
# 8. Migrate. A failure here aborts the deployment before any rollout.
# ---------------------------------------------------------------------------

log "Running database migrations."
compose --profile ops run --rm --no-deps -T migration 2>&1 | redact ||
  die "Database migration failed; application rollout was not started and running services are unchanged."

# ---------------------------------------------------------------------------
# 9. Roll out. From here on, failures leave services in an unknown mix.
# ---------------------------------------------------------------------------

rollout_started="true"

log "Starting application services."
compose up -d --no-build server worker client ||
  die "Application service update failed."

log "Verifying application container states."
verify_service_running server
verify_service_running worker
verify_service_running client

log "Waiting for API readiness."
for ((attempt = 1; attempt <= HEALTH_ATTEMPTS; attempt++)); do
  if curl --fail --silent \
      --max-time 4 \
      "$HEALTH_URL" >/dev/null; then
    log "Release $release_sha passed the readiness check."
    exit 0
  fi

  if (( attempt < HEALTH_ATTEMPTS )); then
    sleep "$HEALTH_INTERVAL_SECONDS"
  fi
done

log "ERROR: API readiness check failed after the allotted wait."
die "Deployment did not pass readiness. No automatic rollback was performed."
