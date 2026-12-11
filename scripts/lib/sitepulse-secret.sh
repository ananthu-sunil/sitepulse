# shellcheck shell=bash
#
# Shared helpers for the SitePulse runtime database secret.
# Sourced by deploy-production.sh and restore-database-secret.sh. Never executed.
#
# Secret lifecycle (see README, "Secret lifecycle"):
#   * One stable file, SECRET_FILE, on verified tmpfs. Compose mounts it by path,
#     so a container that restarts always finds it.
#   * It is never edited or deleted in place. A new value is staged as a
#     candidate file in the same directory and swapped in with an atomic
#     rename(2). The path therefore exists at every instant.
#   * It lives only in memory-backed storage and is recreated from SSM after a
#     reboot by restore-database-secret.sh.
#
# The caller must have enabled `set -Eeuo pipefail`.

readonly SECRET_ROOT="/run/sitepulse"
readonly SECRET_FILE="${SECRET_ROOT}/database-url"
readonly SECRET_CANDIDATE_PREFIX=".database-url."
readonly DATABASE_URL_PARAMETER="/sitepulse/production/database-url"
# shellcheck disable=SC2034  # Used by the scripts that source this library.
readonly LOCK_FILE="/var/lock/sitepulse-deploy.lock"
# Non-secret state kept on persistent storage so boot recovery knows which
# owner and region to use before Docker (and its images) are available.
readonly STATE_DIR="/var/lib/sitepulse"
readonly STATE_OWNER_FILE="${STATE_DIR}/secret-owner"
readonly STATE_REGION_FILE="${STATE_DIR}/aws-region"

# Path of a staged, not yet promoted secret file created by this process.
SECRET_CANDIDATE=""

log() {
  printf '[sitepulse] %s\n' "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

# Creates the private secret directory and refuses to continue unless it is
# real, root-owned, mode 0700 and memory backed.
secret_prepare_root() {
  local fs_type

  install -d -m 0700 -o root -g root "$SECRET_ROOT" ||
    die "Cannot create $SECRET_ROOT."

  [[ -d "$SECRET_ROOT" && ! -L "$SECRET_ROOT" ]] ||
    die "$SECRET_ROOT must be a real directory, not a symlink."

  [[ "$(stat -c '%u:%a' "$SECRET_ROOT")" == "0:700" ]] ||
    die "$SECRET_ROOT must be owned by root with mode 700."

  fs_type="$(stat -f -c '%T' "$SECRET_ROOT")" ||
    die "Cannot determine the filesystem type of $SECRET_ROOT."

  [[ "$fs_type" == "tmpfs" || "$fs_type" == "ramfs" ]] ||
    die "$SECRET_ROOT is not memory backed (filesystem: $fs_type). Refusing to write the database credential to disk-backed storage."
}

# Removes candidate files left by a process that was killed without cleanup.
# Only files matching this library's own naming pattern are touched, and the
# promoted SECRET_FILE is never a match.
secret_discard_stale_candidates() {
  local stale

  shopt -s nullglob
  for stale in "$SECRET_ROOT/${SECRET_CANDIDATE_PREFIX}"*; do
    if [[ -f "$stale" && ! -L "$stale" ]]; then
      rm -f -- "$stale"
    fi
  done
  shopt -u nullglob
}

# Prints the database URL on stdout. Diagnostics go to stderr, never the value.
secret_fetch() {
  local region="$1"
  local value

  value="$(
    aws ssm get-parameter \
      --region "$region" \
      --name "$DATABASE_URL_PARAMETER" \
      --with-decryption \
      --query 'Parameter.Value' \
      --output text
  )" || {
    log "Could not read ${DATABASE_URL_PARAMETER}. Check the instance role (ssm:GetParameter, kms:Decrypt) and the region." >&2
    return 1
  }

  if [[ -z "$value" || "$value" == "None" ]]; then
    log "Parameter ${DATABASE_URL_PARAMETER} is empty." >&2
    return 1
  fi

  if [[ ! "$value" =~ ^postgres(ql)?://[^[:space:]]+$ ]]; then
    log "Parameter ${DATABASE_URL_PARAMETER} is not a postgres:// or postgresql:// URL." >&2
    return 1
  fi

  printf '%s' "$value"
}

# Stages the value as a new candidate file next to SECRET_FILE with the final
# owner and mode already applied. `printf` is a shell builtin, so the value
# never appears on a command line. Usage: secret_stage <uid>:<gid> <value>
secret_stage() {
  local owner="$1"
  local value="$2"

  [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] ||
    die "Invalid secret owner: $owner"

  SECRET_CANDIDATE="$(mktemp "${SECRET_ROOT}/${SECRET_CANDIDATE_PREFIX}XXXXXX")" ||
    die "Cannot create a candidate secret file in $SECRET_ROOT."

  printf '%s' "$value" > "$SECRET_CANDIDATE" ||
    die "Cannot write the candidate secret file."

  chown "$owner" "$SECRET_CANDIDATE" ||
    die "Cannot set ownership of the candidate secret file."

  chmod 0400 "$SECRET_CANDIDATE" ||
    die "Cannot restrict permissions on the candidate secret file."
}

# Removes the staged candidate, if it has not been promoted.
secret_discard_candidate() {
  if [[ -n "$SECRET_CANDIDATE" ]]; then
    rm -f -- "$SECRET_CANDIDATE" || true
    SECRET_CANDIDATE=""
  fi
}

# Atomically replaces SECRET_FILE with the staged candidate. rename(2) within
# one directory is atomic: SECRET_FILE always exists, and a concurrent reader
# (or a container restarting) sees either the complete old file or the
# complete new file. Containers that already have the old file mounted keep
# their open reference to it.
secret_promote() {
  local expected_owner="$1"

  [[ -n "$SECRET_CANDIDATE" && -f "$SECRET_CANDIDATE" ]] ||
    die "No staged secret file to promote."

  [[ ! -d "$SECRET_FILE" ]] ||
    die "$SECRET_FILE is a directory."

  mv -fT -- "$SECRET_CANDIDATE" "$SECRET_FILE" ||
    die "Cannot replace $SECRET_FILE."

  SECRET_CANDIDATE=""

  [[ "$(stat -c '%u:%g:%a' "$SECRET_FILE")" == "${expected_owner}:400" ]] ||
    die "Unexpected ownership or mode on $SECRET_FILE after promotion."
}

# Records non-secret facts needed for boot recovery. Each file is replaced
# atomically. Usage: secret_record_state <uid>:<gid> <aws-region>
secret_record_state() {
  local owner="$1"
  local region="$2"

  install -d -m 0755 -o root -g root "$STATE_DIR" ||
    die "Cannot create $STATE_DIR."

  write_state_file "$STATE_OWNER_FILE" "$owner"
  write_state_file "$STATE_REGION_FILE" "$region"
}

write_state_file() {
  local target="$1"
  local content="$2"
  local temporary

  temporary="$(mktemp "${STATE_DIR}/.state.XXXXXX")" ||
    die "Cannot create a temporary state file."

  if ! printf '%s\n' "$content" > "$temporary" ||
     ! chmod 0644 "$temporary" ||
     ! mv -fT -- "$temporary" "$target"; then
    rm -f -- "$temporary"
    die "Cannot write state file: $target"
  fi
}

# Reads and validates the recorded state into SECRET_STATE_OWNER and
# SECRET_STATE_REGION. Returns 1 if no deployment has been recorded yet.
SECRET_STATE_OWNER=""
SECRET_STATE_REGION=""
secret_load_state() {
  if [[ ! -f "$STATE_OWNER_FILE" || ! -f "$STATE_REGION_FILE" ]]; then
    return 1
  fi

  SECRET_STATE_OWNER="$(<"$STATE_OWNER_FILE")"
  SECRET_STATE_REGION="$(<"$STATE_REGION_FILE")"

  [[ "$SECRET_STATE_OWNER" =~ ^[0-9]+:[0-9]+$ && "${SECRET_STATE_OWNER%%:*}" != "0" ]] ||
    die "Invalid recorded secret owner in $STATE_OWNER_FILE."

  [[ "$SECRET_STATE_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ||
    die "Invalid recorded AWS region in $STATE_REGION_FILE."
}
