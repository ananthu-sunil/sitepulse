# SitePulse Terraform state bootstrap

This configuration creates **one S3 bucket and its security configuration**. The bucket is
where the state of the main SitePulse configuration (`infra/terraform`) will be stored in a
later step. Nothing here touches SitePulse production resources (EC2, RDS, VPC, IAM, ...),
and `infra/terraform` is not changed or connected to this bucket yet.

## What it creates

| Resource | Purpose |
|---|---|
| `aws_s3_bucket.state` | The bucket. Name comes from `state_bucket_name`. `force_destroy = false` and `lifecycle { prevent_destroy = true }`. |
| `aws_s3_bucket_versioning.state` | Versioning enabled, so earlier state versions can be restored. |
| `aws_s3_bucket_server_side_encryption_configuration.state` | SSE-S3 (AES256). No KMS key. |
| `aws_s3_bucket_public_access_block.state` | All four Block Public Access settings on. |
| `aws_s3_bucket_ownership_controls.state` | `BucketOwnerEnforced`: ACLs are disabled. |
| `aws_s3_bucket_policy.state` | Denies every request that does not use HTTPS (`aws:SecureTransport = false`). |

Not created: DynamoDB, KMS keys, other buckets, NAT Gateways or anything else. Default region
is `ap-south-2`. The bucket carries the tags `Project=sitepulse`, `Component=terraform-state`
and `ManagedBy=terraform`.

## Why it uses local state

The bucket cannot store the state that creates it: there is no bucket yet when the first
`apply` runs. So this configuration uses Terraform's default **local** backend (there is no
`backend` block) and keeps its state in `terraform.tfstate` in this directory. The file is
git-ignored.

## Configure

```bash
cd infra/state-bootstrap
cp terraform.tfvars.example terraform.tfvars    # PowerShell: Copy-Item terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars` and set `state_bucket_name`. S3 bucket names are unique across all AWS
accounts and cannot be renamed, so pick one nobody else has (for example
`sitepulse-tfstate-<random-suffix>`). It must be 3 to 63 lowercase letters, digits and hyphens,
without `--`; the placeholder in the example fails validation on purpose. Do not put the AWS
account ID or secrets in it unless you want to. `terraform.tfvars` is git-ignored.

Use credentials that may create S3 buckets and bucket policies (SSO or `AWS_PROFILE`), not the
GitHub Actions user.

## Initialize, plan and apply (manual)

```bash
terraform init
terraform fmt -check
terraform validate
terraform test          # offline, no AWS access needed
terraform plan -out tfplan
# Read the plan: expect 6 resources to add (the bucket plus its five settings) and nothing else.
terraform apply tfplan
```

Offline checks need no credentials: `terraform init -backend=false`, then `fmt`, `validate`,
`test` and the static guard `bash tests/check-static.sh`. CI does not run this configuration.

## Tests

- `tests/state-bootstrap.tftest.hcl` (mocked provider): bucket name, versioning, SSE-S3, Block Public
  Access, ownership, `force_destroy`, the exact HTTPS-only Deny policy (effect, wildcard principal,
  `s3:*`, bucket and object ARNs, `Bool aws:SecureTransport = false`, no Allow statement), and
  rejection of bad bucket names and regions.
- `tests/check-static.sh` (bash only): `prevent_destroy = true` inside the bucket's `lifecycle` block
  (`terraform test` cannot see it), `force_destroy = false`, exactly the six resources above (so no
  DynamoDB, NAT Gateway, KMS key or second bucket), no backend block, and the SitePulse tags.
  It reads the source text, so it checks the code, not what AWS does.

## Protect and back up the local state

After `apply`, `terraform.tfstate` is the only record that Terraform manages the bucket. It
holds no secrets, but it is the link between this configuration and the bucket.

- Copy `terraform.tfstate` somewhere safe and private (an encrypted password-manager
  attachment or encrypted backup storage), and repeat after every change to this configuration.
- Do not commit it (`*.tfstate` is git-ignored) and do not put it in the state bucket itself.
- Do not delete the directory or use `terraform destroy`. `prevent_destroy` makes destroy fail
  on purpose. Deleting the bucket would delete the history of the production state.

## Recovery if the local state is lost

The bucket is not harmed by losing the file, only Terraform's knowledge of it. Re-import it
with the same `terraform.tfvars` (same `state_bucket_name`):

```bash
cd infra/state-bootstrap
terraform init
B=<your-state-bucket-name>
terraform import aws_s3_bucket.state "$B"
terraform import aws_s3_bucket_versioning.state "$B"
terraform import aws_s3_bucket_server_side_encryption_configuration.state "$B"
terraform import aws_s3_bucket_public_access_block.state "$B"
terraform import aws_s3_bucket_ownership_controls.state "$B"
terraform import aws_s3_bucket_policy.state "$B"
terraform plan          # should report no changes; read any difference before applying
```

(PowerShell: `$B = "<your-state-bucket-name>"` and use `$B` the same way.) Make a new backup of
the restored state.

## Outputs

`state_bucket_name`, `state_bucket_arn` and `aws_region`. None is sensitive.

## Status

Verified offline only (`fmt`, `validate` and mocked-provider `terraform test`). It has not been
applied, so the real S3 behavior is unverified until you run the steps above.