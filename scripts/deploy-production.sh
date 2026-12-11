#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# SitePulse production deployment executor.
# Usage: deploy-production.sh <release-sha> <aws-region> <ecr-registry>
#
# The production database URL is read from AWS Systems Manager Parameter Store
# (SecureString) using the EC2 instance role. It is written to one stable file,
# /run/sitepulse/database-url, on tmpfs. Docker Compose mounts that file
# read-only into the server, worker and migration containers as a secret and the
# applications read it through DATABASE_URL_FILE. The URL is never placed in a
# container environment variable, so it does not appear in `docker inspect`.
#
# Secret lifecycle:
#   * The stable file is NOT removed when this script exits. Containers that
#     restart (crash, docker restart, daemon restart) re-mount it by path.
#   * A new value is staged as a candidate file, verified by running the
#     migration against it, and only then swapped in with an atomic rename. If
#     any earlier step fails, the existing file is untouched.
#   * After a reboot /run is empty. sitepulse-database-secret.service runs
#     restore-database-secret.sh before Docker starts to recreate the file.

readonly APP_DIR="/opt/sitepulse"
readonly COMPOSE_FILE="${APP_DIR}/compose.prod.yml"
# Optional file for NON-secret configuration (for example SCAN_INTERVAL_MS).
readonly ENV_FILE="/etc/sitepulse/production.env"
readonly HEALTH_URL="http://127.0.0.1:8080/api/ready"
readonly HEALTH_ATTEMPTS=24
readonly HEALTH_INTERVAL_SECONDS=5
readonly FAILURE_LOG_LINES=50

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=lib/sitepulse-secret.sh
source "${SCRIPT_DIR}/lib/sitepulse-secret.sh"

# Set to "true" once application containers may have been modified.
rollout_started="false"
database_url=""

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

# shellcheck disable=SC2329  # Invoked through the EXIT trap below.
on_exit() {
  local status=$?

  # Only an unpromoted candidate is removed. The stable secret file is kept on
  # purpose so containers can restart.
  secret_discard_candidate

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

for command in docker aws curl flock grep install mktemp mv stat chown chmod; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required command not found: $command"
done

docker compose version >/dev/null 2>&1 ||
  die "The Docker Compose plugin is not available."

[[ -f "$COMPOSE_FILE" ]] ||
  die "Production Compose file not found: $COMPOSE_FILE"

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
# Compose reads the secret's PATH (not its value) from this variable. It points
# at the stable file now and is switched to the candidate for the migration.
export DATABASE_URL_SECRET_FILE="$SECRET_FILE"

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
# 3. Prepare secret storage (verifies tmpfs) and retrieve the secret.
#    Nothing here touches the existing secret file or running containers.
# ---------------------------------------------------------------------------

secret_prepare_root
secret_discard_stale_candidates

log "Retrieving database connection string from Parameter Store (${DATABASE_URL_PARAMETER})."

database_url="$(secret_fetch "$aws_region")" ||
  die "Could not obtain the database connection string."

log "Database connection string retrieved."

# ---------------------------------------------------------------------------
# 4. Validate the Compose configuration. The rendered configuration contains
#    only the secret file path, never its contents.
# ---------------------------------------------------------------------------

log "Validating production Compose configuration."
compose config --quiet >/dev/null 2>&1 ||
  die "Production Compose configuration is invalid (run 'docker compose config' manually with RELEASE_SHA, ECR_REGISTRY and DATABASE_URL_SECRET_FILE set)."

# ---------------------------------------------------------------------------
# 5. Authenticate to ECR and pull every image before touching running services.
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
# 6. Stage the secret as a candidate owned by the non-root user the containers
#    run as. Compose bind-mounts the file, so the container sees the host
#    file's owner; mode 0400 keeps it unreadable to every other user.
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

secret_owner="${server_uid}:${server_gid}"

secret_stage "$secret_owner" "$database_url"

# Containers keep the old file mounted, so they only pick up a changed value or
# owner if they are recreated. Decide that now, before the file is replaced.
secret_changed="true"
if [[ -f "$SECRET_FILE" &&
      "$(stat -c '%u:%g' "$SECRET_FILE")" == "$secret_owner" &&
      "$(<"$SECRET_FILE")" == "$database_url" ]]; then
  secret_changed="false"
fi

# ---------------------------------------------------------------------------
# 7. Migrate using the CANDIDATE secret. This proves the new credential works
#    before it replaces the file that restarting containers depend on. A
#    failure aborts the deployment and leaves the existing secret untouched.
# ---------------------------------------------------------------------------

export DATABASE_URL_SECRET_FILE="$SECRET_CANDIDATE"

log "Running database migrations."
compose --profile ops run --rm --no-deps -T migration 2>&1 | redact ||
  die "Database migration failed; application rollout was not started, running services and the existing secret file are unchanged."

# ---------------------------------------------------------------------------
# 8. Promote the candidate with an atomic rename and record the non-secret
#    state that boot recovery needs.
# ---------------------------------------------------------------------------

secret_record_state "$secret_owner" "$aws_region"
secret_promote "$secret_owner"
export DATABASE_URL_SECRET_FILE="$SECRET_FILE"

log "Database secret installed at ${SECRET_FILE} (owner ${secret_owner}, mode 0400, changed: ${secret_changed})."

# ---------------------------------------------------------------------------
# 9. Roll out. From here on, failures leave services in an unknown mix.
# ---------------------------------------------------------------------------

rollout_started="true"

up_args=(-d --no-build)
if [[ "$secret_changed" == "true" ]]; then
  up_args+=(--force-recreate)
fi

log "Starting application services."
compose up "${up_args[@]}" server worker client ||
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
    log "The secret file is kept at ${SECRET_FILE} so containers can restart."
    exit 0
  fi

  if (( attempt < HEALTH_ATTEMPTS )); then
    sleep "$HEALTH_INTERVAL_SECONDS"
  fi
done

log "ERROR: API readiness check failed after the allotted wait."
die "Deployment did not pass readiness. No automatic rollback was performed."
