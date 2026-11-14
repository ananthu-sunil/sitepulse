
#!/usr/bin/env bash
set -Eeuo pipefail

# SitePulse production deployment executor.
# Usage: deploy-production.sh <release-sha> <aws-region> <ecr-registry>

readonly APP_DIR="/opt/sitepulse"
readonly COMPOSE_FILE="${APP_DIR}/compose.prod.yml"
readonly ENV_FILE="/etc/sitepulse/production.env"
readonly HEALTH_URL="http://127.0.0.1:8080/api/ready"
readonly HEALTH_ATTEMPTS=24
readonly HEALTH_INTERVAL_SECONDS=5

log() {
  printf '[deploy] %s\n' "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

if [[ $# -ne 3 ]]; then
  die "Usage: $0 <40-character-release-sha> <aws-region> <ecr-registry>"
fi

release_sha="$1"
aws_region="$2"
ecr_registry="$3"

[[ "$release_sha" =~ ^[0-9a-f]{40}$ ]] ||
  die "Release SHA must be a full 40-character lowercase commit SHA."

[[ "$aws_region" =~ ^[a-z0-9-]+$ ]] ||
  die "Invalid AWS region format."

[[ "$ecr_registry" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com$ ]] ||
  die "ECR registry must be an AWS commercial-region registry hostname."

[[ -f "$COMPOSE_FILE" ]] ||
  die "Production Compose file not found: $COMPOSE_FILE"

[[ -f "$ENV_FILE" && -r "$ENV_FILE" ]] ||
  die "Production environment file is missing or unreadable."

env_mode="$(stat -c '%a' "$ENV_FILE")"

[[ "$env_mode" == "600" ]] ||
  die "Production environment file must have permissions 600."

[[ "$(id -u)" -eq 0 ]] ||
  die "Run this deployment executor as root through the approved deployment mechanism."

for command in docker aws curl; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required command not found: $command"
done

export RELEASE_SHA="$release_sha"
export ECR_REGISTRY="$ecr_registry"
export AWS_REGION="$aws_region"

compose() {
  docker compose \
    --env-file "$ENV_FILE" \
    --file "$COMPOSE_FILE" \
    "$@"
}

verify_service_running() {
  local service="$1"
  local container_id
  local state

  container_id="$(compose ps -q "$service")"

  [[ -n "$container_id" ]] ||
    die "No container found for service: $service"

  state="$(docker inspect --format '{{.State.Status}}' "$container_id")"

  [[ "$state" == "running" ]] ||
    die "Service $service is not running; state: $state"
}

log "Validating production Compose configuration."
compose config --quiet ||
  die "Production Compose configuration is invalid."

log "Authenticating to ECR using the EC2 AWS identity."
aws ecr get-login-password --region "$aws_region" |
  docker login \
    --username AWS \
    --password-stdin "$ecr_registry" >/dev/null ||
  die "ECR authentication failed."

log "Pulling all application images for release $release_sha."
compose pull server worker client ||
  die "Image pull failed; migration has not been started."

log "Running database migrations."
compose --profile ops run --rm --no-deps migration ||
  die "Database migration failed; application rollout aborted."

log "Starting application services."
compose up -d --no-build server worker client ||
  die "Application service update failed. Inspect service state before recovery."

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
compose ps --all || true
die "Deployment did not pass readiness. No automatic rollback was performed."
