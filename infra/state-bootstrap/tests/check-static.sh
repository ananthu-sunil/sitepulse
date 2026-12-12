#!/usr/bin/env bash
# Static guards for the state-bootstrap configuration. They cover what `terraform test`
# cannot see at plan time: lifecycle.prevent_destroy, the exact resource list, and the
# provider-level tags. Needs only bash, awk and grep. No Terraform and no AWS access.
#   bash infra/state-bootstrap/tests/check-static.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
ok() { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fail=1; }

# Terraform source without comment lines and trailing comments, so a commented-out
# setting can never satisfy a check.
strip() { sed -e 's/^[[:space:]]*#.*$//' -e 's/^[[:space:]]*\/\/.*$//' "$@"; }
tf_all="$(strip ./*.tf)"

# Body of one top-level block, from its header line to the closing "}" in column 0.
block() { awk -v h="$1" 'index($0,h)==1{p=1} p{print} p&&/^}/{exit}' <(strip "$2"); }

bucket="$(block 'resource "aws_s3_bucket" "state"' main.tf)"
if [[ -n "$bucket" ]]; then ok "aws_s3_bucket.state exists"; else bad "aws_s3_bucket.state is missing"; fi

grep -Eq '^[[:space:]]*force_destroy[[:space:]]*=[[:space:]]*false[[:space:]]*$' <<<"$bucket" &&
  ok "aws_s3_bucket.state has force_destroy = false" || bad "aws_s3_bucket.state must set force_destroy = false"

# prevent_destroy must sit inside a lifecycle block that is inside the bucket resource.
lifecycle="$(awk '/^[[:space:]]*lifecycle[[:space:]]*\{/{p=1} p{print} p&&/^[[:space:]]*}/{exit}' <<<"$bucket")"
grep -Eq '^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true[[:space:]]*$' <<<"$lifecycle" &&
  ok "aws_s3_bucket.state lifecycle has prevent_destroy = true" || bad "aws_s3_bucket.state lifecycle must set prevent_destroy = true"
[[ "$(grep -c 'prevent_destroy' <<<"$tf_all")" -eq 1 ]] && ok "prevent_destroy appears only once (no other resource, no false value)" || bad "unexpected prevent_destroy usage"

# Exactly these managed resources, nothing else. Adding one must be a deliberate change here.
expected=$'aws_s3_bucket\naws_s3_bucket_ownership_controls\naws_s3_bucket_policy\naws_s3_bucket_public_access_block\naws_s3_bucket_server_side_encryption_configuration\naws_s3_bucket_versioning'
actual="$(grep -ho '^resource "[a-z0-9_]*"' <<<"$tf_all" | sed 's/resource "\(.*\)"/\1/' | sort)"
[[ "$actual" == "$expected" ]] && ok "exactly the 6 expected managed resources" || { bad "unexpected resource list:"; echo "$actual" | sed 's/^/       /'; }
[[ "$(grep -c '^resource "aws_s3_bucket" ' <<<"$tf_all")" -eq 1 ]] && ok "exactly one S3 bucket" || bad "there must be exactly one aws_s3_bucket"

# Cost and scope guards.
for pat in aws_dynamodb aws_nat_gateway aws_eip aws_kms aws_instance aws_db_ aws_vpc aws_lambda aws_cloudwatch aws_iam_role aws_iam_user; do
  grep -q "$pat" <<<"$tf_all" && bad "forbidden in state-bootstrap: $pat" || ok "no $pat"
done
grep -Eq 'kms_master_key_id|kms_key_id|"aws:kms"' <<<"$tf_all" && bad "customer-managed KMS must not be used" || ok "no KMS key configuration"
grep -Eq '^[[:space:]]*backend[[:space:]]+"' <<<"$tf_all" && bad "state-bootstrap must use the local backend (no backend block)" || ok "no backend block (local state)"
grep -Eq 'data "terraform_remote_state"|dynamodb_table' <<<"$tf_all" && bad "remote state references are out of scope here" || ok "no remote state or locking-table references"

# Provider-level tags.
grep -Eq 'default_tags' <<<"$(strip providers.tf)" && grep -Eq 'tags[[:space:]]*=[[:space:]]*local\.tags' <<<"$(strip providers.tf)" && ok "provider default_tags use local.tags" || bad "providers.tf must apply local.tags as default_tags"
tags="$(block 'locals {' main.tf)"
for kv in 'Project[[:space:]]*=[[:space:]]*var\.project_name' 'Component[[:space:]]*=[[:space:]]*"terraform-state"' 'ManagedBy[[:space:]]*=[[:space:]]*"terraform"'; do
  grep -Eq "$kv" <<<"$tags" && ok "tag present: ${kv%%[*}" || bad "tag missing: ${kv%%[*}"
done
grep -Eq 'default[[:space:]]*=[[:space:]]*"sitepulse"' <(awk '/variable "project_name"/{p=1} p{print} p&&/^}/{exit}' <(strip variables.tf)) && ok "project_name defaults to sitepulse" || bad "project_name must default to sitepulse"

exit "$fail"