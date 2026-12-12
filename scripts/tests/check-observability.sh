#!/usr/bin/env bash
# Checks that compose.prod.yml ships container logs to the CloudWatch log groups
# defined in infra/terraform/observability.tf, and that the Terraform stays within
# the cost rules. Needs `docker compose` (v2). Run from anywhere.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

fail=0
ok() { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fail=1; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

export ECR_REGISTRY=123456789012.dkr.ecr.ap-south-2.amazonaws.com RELEASE_SHA=abc123
export DATABASE_URL_SECRET_FILE="$PWD/compose.prod.yml"
unset AWS_REGION CLOUDWATCH_LOG_GROUP_PREFIX || true
cfg() { docker compose -p sitepulse-obscheck --env-file /dev/null -f compose.prod.yml --profile ops config "$@"; }

check "compose fails without AWS_REGION" bash -c "! docker compose -p sitepulse-obscheck --env-file /dev/null -f compose.prod.yml config"
rendered="$(AWS_REGION=ap-south-2 cfg --format json)"

tf_services="$(sed -n 's/.*log_services *= *toset(\[\(.*\)\]).*/\1/p' infra/terraform/observability.tf | tr -d '" ' | tr ',' '\n' | sort)"
[[ -n "$tf_services" ]] || bad "could not read log_services from observability.tf"
compose_services="$(printf '%s' "$rendered" | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin)["services"])))')"
[[ "$tf_services" == "$compose_services" ]] && ok "compose services match Terraform log_services (${tf_services//$'\n'/ })" || bad "compose services ($compose_services) differ from Terraform ($tf_services)"

for svc in $tf_services; do
  opts="$(printf '%s' "$rendered" | python3 -c 'import json,sys; l=json.load(sys.stdin)["services"]["'"$svc"'"].get("logging",{}); print(l.get("driver"), "|", json.dumps(l.get("options",{}), sort_keys=True))')"
  [[ "$opts" == awslogs\ \|* ]] && ok "$svc uses awslogs" || bad "$svc does not use awslogs"
  grep -q '"awslogs-create-group": "false"' <<<"$opts" && ok "$svc: create-group false" || bad "$svc: create-group not false"
  grep -q '"awslogs-region": "ap-south-2"' <<<"$opts" && ok "$svc: region from AWS_REGION" || bad "$svc: region not from AWS_REGION"
  grep -q "\"awslogs-group\": \"/sitepulse/production/$svc\"" <<<"$opts" && ok "$svc: group /sitepulse/production/$svc" || bad "$svc: wrong group"
  grep -q '"mode": "non-blocking"' <<<"$opts" && ok "$svc: non-blocking" || bad "$svc: not non-blocking"
  grep -q '"cache-max-size": "10m"' <<<"$opts" && grep -q '"cache-max-file": "3"' <<<"$opts" && ok "$svc: local cache keeps 10m x 3 for docker logs" || bad "$svc: local cache not 10m x 3"
done
check "prefix override applies" bash -c "CLOUDWATCH_LOG_GROUP_PREFIX=/x/y AWS_REGION=ap-south-2 docker compose -p sitepulse-obscheck --env-file /dev/null -f compose.prod.yml --profile ops config | grep -q 'awslogs-group: /x/y/server'"
check "no secret values in logging options" bash -c "! printf '%s' '$rendered' | grep -qi 'postgres://\|postgresql://'"

# Cost guards: nothing outside the standard metrics, logs, alarms, SNS and one dashboard.
for pat in aws_synthetics aws_lambda aws_cloudwatch_log_metric_filter aws_cloudwatch_metric_stream aws_cloudwatch_composite_alarm aws_cloudwatch_log_subscription_filter aws_cloudwatch_query_definition kms_key_id; do
  grep -q "$pat" infra/terraform/*.tf && bad "forbidden in Terraform: $pat" || ok "no $pat in Terraform"
done
grep -rEq '^\s*period\s*=\s*([1-9]|[1-5][0-9])\s*$' infra/terraform/observability.tf && bad "high-resolution alarm period (<60s)" || ok "no high-resolution periods"

# SNS topic authorization: every alarm must wait for the topic policy, and the policy must
# stay limited to CloudWatch (terraform test covers the policy contents, but cannot see depends_on).
alarms="$(grep -c '^resource "aws_cloudwatch_metric_alarm"' infra/terraform/observability.tf)"
deps="$(grep -c 'depends_on = \[aws_sns_topic_policy.alerts\]' infra/terraform/observability.tf)"
if [[ "$alarms" -eq 4 && "$deps" -eq "$alarms" ]]; then ok "all $alarms alarms depend on aws_sns_topic_policy.alerts"; else bad "alarms=$alarms but depends_on aws_sns_topic_policy.alerts=$deps"; fi
awk '/^resource "aws_cloudwatch_metric_alarm"/{r=$3} /depends_on = \[aws_sns_topic_policy.alerts\]/{d[r]=1} /^}/{r=""} END{for(k in d)c++; exit !(c==4)}' infra/terraform/observability.tf && ok "each alarm resource has its own depends_on" || bad "an alarm resource lacks depends_on aws_sns_topic_policy.alerts"
check "SNS topic policy resource exists" grep -q '^resource "aws_sns_topic_policy" "alerts"' infra/terraform/observability.tf
check "SNS topic policy principal is only cloudwatch.amazonaws.com" bash -c "[[ \$(grep -c 'identifiers *= *\[\"cloudwatch.amazonaws.com\"\]' infra/terraform/observability.tf) -eq 1 ]]"
exit "$fail"