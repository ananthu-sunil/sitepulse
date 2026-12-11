#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Recreates the SitePulse runtime database secret after a reboot.
#
# /run is memory backed, so the secret file is gone after every reboot. This
# script runs from systemd (sitepulse-database-secret.service) before
# docker.service, so containers with `restart: unless-stopped` find their
# secret source when Docker restarts them. It can also be run by hand:
#
#   sudo bash /opt/sitepulse/scripts/restore-database-secret.sh
#
# It takes no arguments. The owner (uid:gid of the application images) and the
# AWS region are the non-secret values recorded by the last deployment in
# /var/lib/sitepulse. The credential is fetched from Parameter Store with the
# instance role and never appears on a command line, in the environment, or in
# logs.

readonly FETCH_ATTEMPTS=12
readonly FETCH_INTERVAL_SECONDS=10
readonly LOCK_WAIT_SECONDS=300

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=lib/sitepulse-secret.sh
source "${SCRIPT_DIR}/lib/sitepulse-secret.sh"

# shellcheck disable=SC2329  # Invoked through the EXIT trap below.
on_exit() {
  secret_discard_candidate
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

[[ $# -eq 0 ]] ||
  die "Usage: $0 (no arguments)"

[[ "$(id -u)" -eq 0 ]] ||
  die "Run this script as root."

for command in aws flock grep install mktemp stat chown chmod mv; do
  command -v "$command" >/dev/null 2>&1 ||
    die "Required command not found: $command"
done

# A host that has never completed a deployment has nothing to restore. That is
# expected on first boot, so it is not an error.
if ! secret_load_state; then
  log "No recorded deployment state in $STATE_DIR; nothing to restore."
  exit 0
fi

# Do not race a deployment that is replacing the secret.
exec 9>"$LOCK_FILE" ||
  die "Cannot open lock file: $LOCK_FILE"

flock --wait "$LOCK_WAIT_SECONDS" 9 ||
  die "Timed out waiting for a running deployment to finish (lock: $LOCK_FILE)."

export AWS_REGION="$SECRET_STATE_REGION"
export AWS_DEFAULT_REGION="$SECRET_STATE_REGION"

secret_prepare_root
secret_discard_stale_candidates

# The network and instance credentials can lag shortly after boot.
database_url=""

for ((attempt = 1; attempt <= FETCH_ATTEMPTS; attempt++)); do
  if database_url="$(secret_fetch "$SECRET_STATE_REGION")"; then
    break
  fi

  database_url=""

  if (( attempt < FETCH_ATTEMPTS )); then
    log "Attempt ${attempt}/${FETCH_ATTEMPTS} failed; retrying in ${FETCH_INTERVAL_SECONDS}s."
    sleep "$FETCH_INTERVAL_SECONDS"
  fi
done

[[ -n "$database_url" ]] ||
  die "Could not retrieve the database secret after ${FETCH_ATTEMPTS} attempts. Application containers will not start until it is restored."

secret_stage "$SECRET_STATE_OWNER" "$database_url"
secret_promote "$SECRET_STATE_OWNER"

log "Database secret restored to ${SECRET_FILE} (owner ${SECRET_STATE_OWNER}, mode 0400)."
