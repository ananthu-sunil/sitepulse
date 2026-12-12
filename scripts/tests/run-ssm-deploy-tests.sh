#!/usr/bin/env bash
# Tests scripts/ci/ssm-deploy.sh against a fake AWS CLI. Offline; nothing real is contacted.
#
#   docker run --rm -v "$PWD:/repo:ro" debian:12-slim bash /repo/scripts/tests/run-ssm-deploy-tests.sh
#
# Variables such as RC are read inside eval'd expressions.
# shellcheck disable=SC2034
set -u

REPO="${REPO:-/repo}"
SCRIPT="$REPO/scripts/ci/ssm-deploy.sh"
SHA=$(printf 'a%.0s' {1..40})
INSTANCE="i-0123456789abcdef0"
REGISTRY="123456789012.dkr.ecr.eu-west-1.amazonaws.com"
COMMAND_ID="11111111-2222-3333-4444-555555555555"

rm -rf /stubs-bin; mkdir /stubs-bin
cp "$REPO/scripts/tests/ci-stubs/aws" "$REPO/scripts/tests/ci-stubs/sleep" /stubs-bin/
chmod +x /stubs-bin/*
export PATH="/stubs-bin:$PATH"

pass=0; fail=0
okeval() {
  if ( eval "$2" ) >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1))
  else
    echo "FAIL  $1"; fail=$((fail+1))
    if [[ -n "${DEBUG:-}" ]]; then echo "      expression: $2"; sed 's/^/      out: /' /tmp/out | tail -14; fi
  fi
}

# run <scenario> [VAR=value ...]  ->  RC, SECONDS_TAKEN, /tmp/out, /tmp/summary.md, /tmp/argv.log
run() {
  local scenario="$1"; shift
  : > /tmp/argv.log; : > /tmp/lookups.log; : > /tmp/summary.md
  local start=$SECONDS
  env FAKE_SCENARIO="$scenario" \
      AWS_REGION=eu-west-1 INSTANCE_ID="$INSTANCE" RELEASE_SHA="$SHA" ECR_REGISTRY="$REGISTRY" \
      GITHUB_STEP_SUMMARY=/tmp/summary.md GITHUB_RUN_ID=4242 \
      POLL_SECONDS=1 POLL_TIMEOUT_SECONDS=20 LOOKUP_GRACE_SECONDS=20 \
      "$@" timeout 60 bash "$SCRIPT" >/tmp/out 2>&1   # watchdog: a script that polls forever fails the test (RC 124)
  RC=$?
  SECONDS_TAKEN=$((SECONDS - start))
}
lookups() { wc -l < /tmp/lookups.log; }

# ---------------------------------------------------------------------------
echo "== success (one temporary lookup failure, then InProgress, then Success)"
run success
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "submitted exactly one command" '[[ "$(grep -c "ssm send-command" /tmp/argv.log)" -eq 1 ]]'
okeval "uses the SitePulse deploy document, never AWS-RunShellScript" 'grep "ssm send-command" /tmp/argv.log | grep -q -- "--document-name sitepulse-production-deploy" && ! grep -q "AWS-RunShellScript" /tmp/argv.log'
okeval "targets exactly the configured instance and region" 'grep "ssm send-command" /tmp/argv.log | grep -q -- "--instance-ids $INSTANCE" && grep "ssm send-command" /tmp/argv.log | grep -q -- "--region eu-west-1"'
okeval "passes the commit SHA, region and registry as document parameters" 'grep "ssm send-command" /tmp/argv.log | grep -qF "{\"ReleaseSha\":[\"$SHA\"],\"Region\":[\"eu-west-1\"],\"EcrRegistry\":[\"$REGISTRY\"]}"'
okeval "tolerated the temporary lookup failure" 'grep -q "status not available yet" /tmp/out && grep -q "status: InProgress" /tmp/out && grep -q "status: Success" /tmp/out'
okeval "printed the command output" 'grep -q "passed the readiness check" /tmp/out'
okeval "output is wrapped in collapsible log groups" 'grep -q "^::group::Deployment output" /tmp/out && grep -q "^::endgroup::" /tmp/out'
okeval "summary shows SUCCEEDED, the full SHA and the command ID" 'grep -q "SUCCEEDED" /tmp/summary.md && grep -q "$SHA" /tmp/summary.md && grep -q "$COMMAND_ID" /tmp/summary.md'
okeval "summary shows the instance" 'grep -q "$INSTANCE" /tmp/summary.md'
okeval "only the two IAM-allowed API calls were made" '! grep -vE "^aws ssm (send-command|get-command-invocation) " /tmp/argv.log | grep -q .'
okeval "no secret-looking value appears in the log" '! grep -qiE "password|secret|AKIA|postgres(ql)?://[^*]" /tmp/out'

echo "== submission failures"
run send-fails
okeval "send-command API failure: exit 1 with the AWS error" '[[ $RC -ne 0 ]] && grep -q "aws ssm send-command failed" /tmp/out && grep -q "AccessDeniedException" /tmp/out'
okeval "send-command API failure: no polling" '[[ "$(lookups)" -eq 0 ]]'
okeval "send-command API failure: GitHub error annotation and FAILED summary" 'grep -q "^::error title=SitePulse deployment failed::" /tmp/out && grep -q "FAILED" /tmp/summary.md'
run empty-id
okeval "empty CommandId (None): exit 1, clear message, no polling" '[[ $RC -ne 0 ]] && grep -q "did not return a valid CommandId" /tmp/out && [[ "$(lookups)" -eq 0 ]]'
run bad-id
okeval "malformed CommandId: exit 1, no polling" '[[ $RC -ne 0 ]] && grep -q "did not return a valid CommandId" /tmp/out && [[ "$(lookups)" -eq 0 ]]'

echo "== terminal failures (each ends the wait and fails the job)"
run failed
okeval "Failed: exit 1" '[[ $RC -ne 0 ]] && grep -q "did not succeed: SSM status Failed" /tmp/out'
okeval "Failed: standard error and exit code are shown" 'grep -q "Database migration failed" /tmp/out && grep -q "exit code 1" /tmp/out'
okeval "Failed: summary says FAILED with the status" 'grep -q "FAILED" /tmp/summary.md && grep -q "SSM status | Failed" /tmp/summary.md'
run timedout
okeval "TimedOut: exit 1 and the detail is reported" '[[ $RC -ne 0 ]] && grep -q "SSM status TimedOut / ExecutionTimedOut" /tmp/out'
run cancelled
okeval "Cancelled: exit 1" '[[ $RC -ne 0 ]] && grep -q "SSM status Cancelled" /tmp/out'

echo "== bounded waiting"
run stuck POLL_TIMEOUT_SECONDS=3
okeval "stuck InProgress: times out with a useful message" '[[ $RC -ne 0 ]] && grep -q "Timed out after 3 seconds" /tmp/out && grep -q "last status .InProgress" /tmp/out'
okeval "stuck InProgress: stopped within the bound (not forever)" '[[ $SECONDS_TAKEN -le 8 ]]'
okeval "stuck InProgress: the remote command is NOT cancelled and the message says how to check" '! grep -q "cancel-command" /tmp/argv.log && grep -q "was NOT cancelled" /tmp/out && grep -q "get-command-invocation" /tmp/out'
okeval "stuck InProgress: polled more than once" '[[ "$(lookups)" -ge 3 ]]'
run never-found LOOKUP_GRACE_SECONDS=2
okeval "never found: gives up after the grace period" '[[ $RC -ne 0 ]] && grep -q "was not found on $INSTANCE within 2 seconds" /tmp/out && grep -q "InvocationDoesNotExist" /tmp/out'
okeval "never found: does not wait for the overall deadline" '[[ $SECONDS_TAKEN -le 8 ]]'
run lookup-denied
okeval "lookup denied: fails at once with the AWS error" '[[ $RC -ne 0 ]] && grep -q "Cannot read the status of SSM command" /tmp/out && grep -q "AccessDeniedException" /tmp/out && [[ "$(lookups)" -eq 1 ]]'

echo "== no secrets in logs"
run leaky-output
okeval "database URLs in the remote output are masked (stdout and stderr)" '[[ $RC -eq 0 ]] && ! grep -q "Sup3rS3cret" /tmp/out && ! grep -q "p4ssw0rd" /tmp/out && grep -q "postgresql://\*\*\*" /tmp/out'

echo "== remote output cannot inject GitHub workflow commands"
run injection
okeval "injection: the deployment still succeeds" '[[ $RC -eq 0 ]]'
okeval "injection: output is wrapped in a stop-commands token (two regions: stdout and stderr)" '[[ "$(grep -c "^::stop-commands::[0-9a-f]\{32\}$" /tmp/out)" -eq 2 ]]'
okeval "injection: each wrapper is closed by its own token" 'for tok in $(grep "^::stop-commands::[0-9a-f]\{32\}$" /tmp/out | sed "s/^::stop-commands:://"); do grep -qx "::${tok}::" /tmp/out || exit 1; done'
okeval "injection: the two real tokens are 32 hex characters and differ from each other" 'toks=$(grep "^::stop-commands::[0-9a-f]\{32\}$" /tmp/out | sed "s/^::stop-commands:://"); [[ "$(echo "$toks" | sort -u | wc -l)" -eq 2 ]]'
okeval "injection: every forged command sits strictly INSIDE the wrapper" 'start=$(grep -n "^::stop-commands::[0-9a-f]\{32\}$" /tmp/out | head -1 | cut -d: -f1); tok=$(sed -n "${start}p" /tmp/out | sed "s/^::stop-commands:://"); end=$(grep -n "^::${tok}::$" /tmp/out | head -1 | cut -d: -f1); forged=$(grep -n "^::error::forged annotation" /tmp/out | head -1 | cut -d: -f1); [[ -n "$forged" && $forged -gt $start && $forged -lt $end ]]'
okeval "injection: the script's own commands are outside the wrapper" 'grep -q "^::group::Deployment output" /tmp/out && ! sed -n "/^::stop-commands::/,/^::[0-9a-f]\{32\}::$/p" /tmp/out | grep -q "^::group::"'

echo "== input validation: nothing is sent to AWS"
for case in "RELEASE_SHA=main" "RELEASE_SHA=${SHA:0:39}" "RELEASE_SHA=${SHA^^}" "RELEASE_SHA=" "INSTANCE_ID=i-xyz" "INSTANCE_ID=" "ECR_REGISTRY=evil.example.com" "AWS_REGION=not a region" "SSM_DOCUMENT=bad name!" "POLL_SECONDS=abc"; do
  run success "$case"
  okeval "rejects [$case]" '[[ $RC -ne 0 && ! -s /tmp/argv.log ]] && grep -q "::error" /tmp/out'
done

echo "== other"
: > /tmp/argv.log; : > /tmp/lookups.log
env -u GITHUB_STEP_SUMMARY FAKE_SCENARIO=success AWS_REGION=eu-west-1 INSTANCE_ID="$INSTANCE" RELEASE_SHA="$SHA" ECR_REGISTRY="$REGISTRY" POLL_SECONDS=1 bash "$SCRIPT" >/tmp/out 2>&1; RC=$?
okeval "works without a GitHub summary file" '[[ $RC -eq 0 ]]'
okeval "script has no AWS credentials or keys in it" '! grep -qiE "AKIA[0-9A-Z]{12}|aws_secret_access_key|aws_access_key_id" "$SCRIPT"'

echo "== wiring between the workflow, the SSM document, the installer and the host script"
TF="$REPO/infra/terraform/github-deploy.tf"
WF="$REPO/.github/workflows/ecr-publish.yml"
HOST="$REPO/scripts/deploy-production.sh"
tf_code() { tr -d '\r' < "$TF" | grep -v '^[[:space:]]*#'; }      # Terraform without comments (CRLF-tolerant)
wf() { tr -d '\r' < "$WF"; }                                          # workflow text (CRLF-tolerant)
deploy_job() { wf | sed -n '/^  deploy:/,$p'; }                         # deploy is the last job

okeval "Terraform never creates an OIDC provider (the existing one is only looked up)" '! tf_code | grep -q "resource \"aws_iam_openid_connect_provider\"" && tf_code | grep -q "data \"aws_iam_openid_connect_provider\" \"github\""'
okeval "Terraform never references the AWS-RunShellScript document outside comments" '! tf_code | grep -qi "AWS-RunShellScript"'
okeval "the SSM document runs the path that scripts/bootstrap-ec2.sh installs" '[[ "$(tf_code | sed -n "s/^ *deploy_script_path = \"\(.*\)\"/\1/p")" == "/opt/sitepulse/scripts/deploy-production.sh" ]] && grep -qF "scripts/deploy-production.sh|\${APP_DIR}/scripts/deploy-production.sh|0755" "$REPO/scripts/bootstrap-ec2.sh" && grep -qx "readonly APP_DIR=\"/opt/sitepulse\"" "$REPO/scripts/bootstrap-ec2.sh"'
okeval "the SSM parameter patterns match what the host script validates (SHA, region, registry)" 'tfpat=$(tf_code | sed "s/\\\\\\\\/\\\\/g"); for p in "^[0-9a-f]{40}\$" "^[a-z]{2}(-[a-z]+)+-[0-9]+\$" "^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com\$"; do grep -qF "$p" "$HOST" && echo "$tfpat" | grep -qF "$p" || exit 1; done'
okeval "the CI script sends the document the Terraform stack creates (default name)" '[[ "$(sed -n "s/^readonly SSM_DOCUMENT=\"\${SSM_DOCUMENT:-\(.*\)}\"/\1/p" "$SCRIPT")" == "sitepulse-production-deploy" ]] && tf_code | grep -q "name            = \"\${local.name}-deploy\""'
okeval "workflow: deploy needs publish, and runs only on main after success" 'deploy_job | grep -qx "    needs: publish" && deploy_job | grep -qF "if: \${{ success() && github.ref == '"'"'refs/heads/main'"'"' }}"'
okeval "workflow: publish needs validate" 'wf | sed -n "/^  publish:/,/^  deploy:/p" | grep -qx "    needs: validate"'
okeval "workflow: deploy has its own concurrency group that never cancels a running deployment" 'deploy_job | grep -qx "      group: sitepulse-production-deploy" && deploy_job | grep -qx "      cancel-in-progress: false"'
okeval "workflow: deploy uses OIDC with the dedicated deployment role variable (not the publishing role)" 'deploy_job | grep -qF "role-to-assume: \${{ vars.AWS_DEPLOY_ROLE_ARN }}" && ! deploy_job | grep -q "AWS_ROLE_ARN" && deploy_job | grep -qx "      id-token: write"'
okeval "workflow: deploy deploys the exact commit (github.sha) and runs the tested script" 'deploy_job | grep -qF "RELEASE_SHA: \${{ github.sha }}" && deploy_job | grep -qF "ref: \${{ github.sha }}" && deploy_job | grep -qF "run: bash scripts/ci/ssm-deploy.sh"'
okeval "workflow: deploy has a job timeout that is longer than the polling timeout" 'jt=$(deploy_job | sed -n "s/^    timeout-minutes: //p"); pt=$(sed -n "s/^readonly POLL_TIMEOUT_SECONDS=\"\${POLL_TIMEOUT_SECONDS:-\([0-9]*\)}\"/\1/p" "$SCRIPT"); [[ -n "$jt" && -n "$pt" && $((jt * 60)) -gt $pt ]]'
okeval "workflow: no static AWS keys anywhere" '! wf | grep -qiE "AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|aws-access-key-id|aws-secret-access-key"'
okeval "workflow: the validate job has no AWS access (no id-token, no AWS action)" '! wf | sed -n "/^  validate:/,/^  publish:/p" | grep -qiE "id-token|aws-actions|AWS_"'

echo; echo "RESULT: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
