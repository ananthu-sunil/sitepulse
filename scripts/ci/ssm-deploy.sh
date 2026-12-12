#!/usr/bin/env bash
set -Eeuo pipefail

# Deploys one SitePulse release by running the approved SSM command document on the
# production instance, waits for it with a bounded timeout, prints its output and fails
# unless the command succeeded. Used by the "deploy" job in
# .github/workflows/ecr-publish.yml; it can also be run by hand.
#
# Required environment:
#   AWS_REGION    region of the instance and the ECR registry
#   INSTANCE_ID   the production EC2 instance (i-...)
#   RELEASE_SHA   full 40-character lowercase commit SHA; the images are tagged with it
#   ECR_REGISTRY  <account-id>.dkr.ecr.<region>.amazonaws.com
# Optional:
#   SSM_DOCUMENT           command document to run (default sitepulse-production-deploy)
#   POLL_SECONDS           seconds between status checks            (default 10)
#   POLL_TIMEOUT_SECONDS   give up waiting after this long          (default 1500)
#   LOOKUP_GRACE_SECONDS   tolerated "command not found yet" window (default 60)
#   GITHUB_STEP_SUMMARY    when set, a Markdown summary is appended to this file
#
# The SSM document itself runs /opt/sitepulse/scripts/deploy-production.sh on the host with
# the three values above. This script never sees the database URL.
#
# If the wait times out the remote command is NOT cancelled: stopping a deployment halfway
# through a database migration is more dangerous than letting it finish. The error message
# says how to check on it.

readonly SSM_DOCUMENT="${SSM_DOCUMENT:-sitepulse-production-deploy}"
readonly POLL_SECONDS="${POLL_SECONDS:-10}"
readonly POLL_TIMEOUT_SECONDS="${POLL_TIMEOUT_SECONDS:-1500}"
readonly LOOKUP_GRACE_SECONDS="${LOOKUP_GRACE_SECONDS:-60}"

readonly -a FINAL_STATUSES=(Success Failed TimedOut Cancelled)
# Errors that retrying cannot fix: stop immediately instead of waiting out the deadline.
readonly FATAL_ERRORS='AccessDenied|ExpiredToken|InvalidCommandId|InvalidInstanceId|ValidationException|UnrecognizedClient|InvalidClientTokenId'

command_id=""
status="not submitted"
exit_code=""
started_at="$SECONDS"

log() { printf '[deploy] %s\n' "$*"; }

# Never let a database URL reach the job log, even by accident.
mask() { sed -E 's#postgres(ql)?://[^[:space:]"]+#postgresql://***#g'; }

# Appends the result to the GitHub job summary (if there is one). Printed values are the
# commit, instance and command identifiers only; nothing secret.
write_summary() {
  local result="$1" note="${2:-}"
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || return 0

  {
    echo "## SitePulse production deployment: ${result}"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| Release (commit) | \`${RELEASE_SHA:-unknown}\` |"
    echo "| Instance | \`${INSTANCE_ID:-unknown}\` |"
    echo "| Region | \`${AWS_REGION:-unknown}\` |"
    echo "| SSM document | \`${SSM_DOCUMENT}\` |"
    echo "| SSM command ID | \`${command_id:-none}\` |"
    echo "| SSM status | ${status} |"
    echo "| Exit code | ${exit_code:-n/a} |"
    echo "| Duration | $((SECONDS - started_at)) s |"
    if [[ -n "$note" ]]; then
      echo
      echo "${note}"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
}

fail() {
  local message="$1"
  # An annotation must be a single line.
  echo "::error title=SitePulse deployment failed::${message//$'\n'/ }"
  log "ERROR: ${message}"
  write_summary "FAILED" "**${message}**"
  exit 1
}

# Runs the AWS CLI; sets AWS_CODE and AWS_OUT (stdout and stderr combined).
AWS_CODE=0
AWS_OUT=""
run_aws() {
  set +e
  AWS_OUT="$(aws "$@" 2>&1)"
  AWS_CODE=$?
  set -e
  AWS_OUT="${AWS_OUT%$'\n'}"
}

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

for name in AWS_REGION INSTANCE_ID RELEASE_SHA ECR_REGISTRY; do
  [[ -n "${!name:-}" ]] || fail "Required setting ${name} is empty."
done

[[ "$RELEASE_SHA" =~ ^[0-9a-f]{40}$ ]] ||
  fail "RELEASE_SHA must be a full 40-character lowercase commit SHA."
[[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ||
  fail "AWS_REGION is not a valid region name."
[[ "$INSTANCE_ID" =~ ^i-[0-9a-f]{8,17}$ ]] ||
  fail "INSTANCE_ID is not a valid EC2 instance ID."
[[ "$ECR_REGISTRY" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com$ ]] ||
  fail "ECR_REGISTRY is not a valid ECR registry host name."
[[ "$SSM_DOCUMENT" =~ ^[A-Za-z0-9_.-]{3,128}$ ]] ||
  fail "SSM_DOCUMENT is not a valid document name."
for number in POLL_SECONDS POLL_TIMEOUT_SECONDS LOOKUP_GRACE_SECONDS; do
  [[ "${!number}" =~ ^[0-9]+$ ]] || fail "${number} must be a whole number of seconds."
done

log "Release ${RELEASE_SHA}"
log "Instance ${INSTANCE_ID} (${AWS_REGION}), document ${SSM_DOCUMENT}"

# ---------------------------------------------------------------------------
# 1. Submit
# ---------------------------------------------------------------------------
# The values were validated above, so they contain nothing that needs JSON escaping.
parameters="{\"ReleaseSha\":[\"${RELEASE_SHA}\"],\"Region\":[\"${AWS_REGION}\"],\"EcrRegistry\":[\"${ECR_REGISTRY}\"]}"

run_aws ssm send-command \
  --region "$AWS_REGION" \
  --document-name "$SSM_DOCUMENT" \
  --instance-ids "$INSTANCE_ID" \
  --comment "SitePulse deploy ${RELEASE_SHA:0:12} (GitHub run ${GITHUB_RUN_ID:-manual})" \
  --parameters "$parameters" \
  --query "Command.CommandId" \
  --output text

if (( AWS_CODE != 0 )); then
  fail "aws ssm send-command failed (exit code ${AWS_CODE}): $(printf '%s' "$AWS_OUT" | mask)"
fi

command_id="$AWS_OUT"
if [[ ! "$command_id" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
  command_id=""
  fail "aws ssm send-command did not return a valid CommandId (got '$(printf '%s' "$AWS_OUT" | mask)'). The deployment may not have started."
fi
status="Pending"
log "Submitted SSM command ${command_id}"

# ---------------------------------------------------------------------------
# 2. Wait, but not forever
# ---------------------------------------------------------------------------
seen_once="false"
last_error=""
wait_started="$SECONDS"

while true; do
  run_aws ssm get-command-invocation \
    --region "$AWS_REGION" --command-id "$command_id" --instance-id "$INSTANCE_ID" \
    --query "Status" --output text

  if (( AWS_CODE == 0 )); then
    seen_once="true"
    status="$AWS_OUT"
    log "status: ${status} ($((SECONDS - wait_started)) s)"
    for final in "${FINAL_STATUSES[@]}"; do
      [[ "$status" == "$final" ]] && break 2
    done
  else
    last_error="$(printf '%s' "$AWS_OUT" | mask)"
    log "status not available yet: ${last_error}"
    if [[ "$AWS_OUT" =~ $FATAL_ERRORS ]]; then
      fail "Cannot read the status of SSM command ${command_id}: ${last_error}"
    fi
    if [[ "$seen_once" == "false" ]] && (( SECONDS - wait_started >= LOOKUP_GRACE_SECONDS )); then
      fail "SSM command ${command_id} was not found on ${INSTANCE_ID} within ${LOOKUP_GRACE_SECONDS} seconds. Last error: ${last_error}"
    fi
  fi

  if (( SECONDS - wait_started >= POLL_TIMEOUT_SECONDS )); then
    fail "Timed out after ${POLL_TIMEOUT_SECONDS} seconds waiting for SSM command ${command_id} (last status '${status}'). The deployment may still be running on the host and was NOT cancelled. Check: aws ssm get-command-invocation --region ${AWS_REGION} --command-id ${command_id} --instance-id ${INSTANCE_ID}"
  fi

  sleep "$POLL_SECONDS"
done

# ---------------------------------------------------------------------------
# 3. Results: print standard output and error, then decide
# ---------------------------------------------------------------------------
get_field() {
  run_aws ssm get-command-invocation \
    --region "$AWS_REGION" --command-id "$command_id" --instance-id "$INSTANCE_ID" \
    --query "$1" --output text
  if (( AWS_CODE != 0 )); then
    printf '(could not read %s: %s)' "$1" "$(printf '%s' "$AWS_OUT" | mask)"
  else
    printf '%s' "$AWS_OUT"
  fi
}

exit_code="$(get_field ResponseCode)"
details="$(get_field StatusDetails)"
stdout_text="$(get_field StandardOutputContent)"
stderr_text="$(get_field StandardErrorContent)"

# Remote output is untrusted text (it includes container logs, which can contain content
# from monitored websites). GitHub treats any log line that starts with "::" as a workflow
# command, so output is wrapped in ::stop-commands:: with an unguessable one-time token.
# Nothing inside the wrapper, including a forged "::error::" or "::add-mask::", is executed.
print_remote_output() {
  local title="$1" text="$2" token
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  echo "::group::${title}"
  echo "::stop-commands::${token}"
  printf '%s\n' "$text" | mask
  echo "::${token}::"
  echo "::endgroup::"
}

print_remote_output "Deployment output (standard output)" "$stdout_text"
print_remote_output "Deployment errors (standard error)" "$stderr_text"

log "SSM status: ${status} (${details}), exit code: ${exit_code}"

if [[ "$status" != "Success" ]]; then
  fail "Deployment of ${RELEASE_SHA} did not succeed: SSM status ${status} / ${details} (exit code ${exit_code}). See the output above."
fi

log "Deployment of ${RELEASE_SHA} succeeded in $((SECONDS - started_at)) s."
write_summary "SUCCEEDED" "Release \`${RELEASE_SHA:0:12}\` is live on ${INSTANCE_ID}. The host script verified container health and API readiness."
