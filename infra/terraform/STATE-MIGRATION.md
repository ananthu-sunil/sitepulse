# Moving the production Terraform state from local storage to S3

This runbook moves the state of `infra/terraform` from the local file
`infra/terraform/terraform.tfstate` to an S3 bucket. **Merging the branch that contains this file
does not migrate anything.** A person runs the steps below, once, by hand, after the change has
been reviewed and merged.

Status when this was written: the S3 bucket has **not** been provisioned and the state has **not**
been migrated. Do not treat either as done until you have done it.

## What is involved

| Root | Backend | Role |
|---|---|---|
| `infra/state-bootstrap` | **Local**, always | Creates the S3 state bucket (6 resources) and nothing else. Never moved to S3. |
| `infra/terraform` | **S3** (`backend "s3" {}` in `versions.tf`, settings in `backend.hcl`) | The production stack: network, EC2, RDS, IAM, deployment role, CloudWatch. |

Only the production root is migrated. The bucket's own state stays local, because the bucket
cannot store the state that created it (see [state-bootstrap/README.md](../state-bootstrap/README.md)).

Locking uses S3 itself (`use_lockfile = true`, a `.tflock` object next to the state). There is no
DynamoDB table. This needs Terraform 1.10 or newer; CI uses 1.17.3.

## Rules for the whole procedure

- Do **not** use `-force-copy`, `-reconfigure` or `terraform state push -force`. Each one skips a
  safety check, and none is needed.
- Do not run `terraform apply` or `terraform destroy` during the migration. Applying to make a
  plan look clean is not allowed; investigate differences first (Phase E).
- Nobody else (no person, no pipeline) may run Terraform against this stack during the migration.
- Keep AWS access keys out of `backend.hcl`. Use your normal credentials (SSO or `AWS_PROFILE`).
- Never commit `backend.hcl`, any `*.tfstate` file or a state backup. `backend.hcl` is git-ignored.

## Permissions

Two different identities' worth of permissions, kept apart on purpose. Neither is added to the EC2
instance role or the GitHub deployment role, and this runbook does not create any IAM resource.
Attach them to whoever does the manual work (your admin role or user).

### To provision the bucket (Phase A only)

The identity that applies `infra/state-bootstrap` must be able to create and configure one S3
bucket. Scope it to that bucket's ARN, `arn:aws:s3:::BUCKET_NAME`:

- `s3:CreateBucket`, and the `Put*` actions the configuration uses: `s3:PutBucketVersioning`,
  `s3:PutEncryptionConfiguration`, `s3:PutBucketPublicAccessBlock`,
  `s3:PutBucketOwnershipControls`, `s3:PutBucketPolicy`, `s3:PutBucketTagging`.
- The matching `Get*` and `s3:ListBucket` actions, because the AWS provider reads each setting back
  and also reads several other bucket settings on every refresh. The simplest correct grant is
  `s3:*` on the bucket ARN only (no `/*`, so no object access). A hand-written narrow list is easy
  to get wrong; if you write one, expect to add a `Get*` action when `plan` reports AccessDenied.

This identity needs no access to the production state and no KMS permissions.

### To use the production backend (Phases B to F, and every day after)

For the default workspace and the key `sitepulse/production/terraform.tfstate`, these follow the
[HashiCorp S3 backend documentation](https://developer.hashicorp.com/terraform/language/backend/s3#s3-bucket-permissions).
Replace `BUCKET_NAME`.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ListTheStatePrefix",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::BUCKET_NAME",
      "Condition": {
        "StringEquals": { "s3:prefix": "sitepulse/production/terraform.tfstate" }
      }
    },
    {
      "Sid": "ReadAndWriteTheStateObject",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject"],
      "Resource": "arn:aws:s3:::BUCKET_NAME/sitepulse/production/terraform.tfstate"
    },
    {
      "Sid": "UseTheLockObject",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::BUCKET_NAME/sitepulse/production/terraform.tfstate.tflock"
    }
  ]
}
```

- `s3:DeleteObject` is needed **only** on the lock object, which Terraform creates and removes on
  every run. Terraform never deletes the state object, so it is not granted there.
- Nothing else in the bucket is reachable with this policy. Do not widen it to `BUCKET_NAME/*`.
- No DynamoDB permissions (no table is used) and no KMS permissions (the bucket uses SSE-S3
  `AES256`, which needs none).
- The operator also needs the permissions to manage the production resources themselves (EC2, RDS,
  IAM, ...). That is unchanged by this migration.
- The bucket policy only denies non-HTTPS requests; access is decided by these identity policies.
- If a workspace other than `default` is ever used, HashiCorp lists more permissions. This stack
  uses only the default workspace.

These policies are copied from the HashiCorp documentation and have not been tested against this
bucket. If an operation fails with AccessDenied, read which action and resource it names and fix
that specific statement.

## Phase A: Provision the S3 bucket

This creates the state bucket and its security settings. It does not create or change any
production infrastructure.

1. `cd infra/state-bootstrap`
2. Copy the example: `cp terraform.tfvars.example terraform.tfvars`
   (PowerShell: `Copy-Item terraform.tfvars.example terraform.tfvars`).
3. Edit `terraform.tfvars` and set `state_bucket_name` to a globally unique name (3 to 63
   lowercase letters, digits and hyphens). `aws_region` defaults to `ap-south-2`. The file is
   git-ignored.
4. `terraform init`. This root uses the default local backend.
5. Check it: `terraform fmt -check`, `terraform validate`, `terraform test`,
   `bash tests/check-static.sh`.
6. `terraform plan -out tfplan` and read it. Expect **6 to add, 0 to change, 0 to destroy**: the
   bucket, versioning, encryption, public access block, ownership controls and bucket policy.
   Anything else means stop.
7. `terraform apply tfplan` (manual).
8. Back up `infra/state-bootstrap/terraform.tfstate` privately, as described in its README. It is
   the only link between that configuration and the bucket.

Do not continue until the bucket exists. If you would like to confirm, run
`aws s3api head-bucket --bucket BUCKET_NAME --region ap-south-2`; no output and exit code 0 means
it exists and you can reach it.

## Phase B: Prepare the production backend settings

1. `cd infra/terraform`
2. `cp backend.hcl.example backend.hcl` (PowerShell: `Copy-Item backend.hcl.example backend.hcl`).
3. Edit `backend.hcl`. Replace only the bucket name:

   ```hcl
   bucket       = "ACTUAL_BUCKET_NAME"
   key          = "sitepulse/production/terraform.tfstate"
   region       = "ap-south-2"
   encrypt      = true
   use_lockfile = true
   ```

   Keep the key, region, `encrypt` and `use_lockfile` as they are. The key is what the IAM policy
   above is written for.
4. `git status` must not list `backend.hcl` (it is git-ignored). Never commit it.

## Phase C: Back up the existing local state

Do this before anything that touches the backend. The production root currently keeps its state in
`infra/terraform/terraform.tfstate`.

1. Check the file is there and looks right: it should be the large file you have been applying
   from. If it is **missing or empty, stop and investigate**. Do not migrate an empty state; the
   next plan would try to create every resource again.
2. Copy it outside the repository (Bash or WSL), from `infra/terraform`:

   ```bash
   cp terraform.tfstate "$HOME/sitepulse-production-terraform-state-backup.json"
   chmod 600 "$HOME/sitepulse-production-terraform-state-backup.json"
   ```

   PowerShell:

   ```powershell
   Copy-Item terraform.tfstate "$HOME\sitepulse-production-terraform-state-backup.json"
   ```

   Do not move or delete the original. Keep a second copy in private, encrypted storage.
3. Record what the state contains, so you can compare after the migration. With `jq`:

   ```bash
   jq '{terraform_version, serial, lineage, resources: (.resources | length)}' terraform.tfstate
   ```

   PowerShell:

   ```powershell
   $s = Get-Content terraform.tfstate -Raw | ConvertFrom-Json
   "$($s.terraform_version) serial=$($s.serial) lineage=$($s.lineage) resources=$($s.resources.Count)"
   ```

   Write the numbers down. They do not contain secrets.
4. The state can contain sensitive infrastructure data (resource IDs, ARNs, the Secrets Manager
   secret ARN). Treat the original and every copy as sensitive. Do not commit, paste or email them.
5. Make sure the remote key is empty, so nothing is overwritten:

   ```bash
   aws s3api head-object --bucket ACTUAL_BUCKET_NAME \
     --key sitepulse/production/terraform.tfstate --region ap-south-2
   ```

   The expected result is a `404` / "Not Found" error. If it returns an object, **stop**: something
   already wrote state there. Find out what it is before you continue, and never overwrite it
   without understanding it.

## Phase D: Migrate the state

From `infra/terraform`, with AWS credentials for the identity in "Permissions" above:

```bash
terraform init -migrate-state -backend-config=backend.hcl
```

What happens: Terraform sees that the configuration now has an S3 backend while the working
directory used local state. It initializes the S3 backend with the settings from `backend.hcl` and
asks whether to copy the existing state to the new backend. **Read the prompt.** It should say the
backend changes from `local` to `s3` and ask "Do you want to copy existing state to the new
backend?". Answer `yes` only if that is what it says. Do not add `-force-copy` to skip the
question. If you see anything unexpected (a different bucket, a prompt about existing remote state,
an error about locking), answer `no` or interrupt and investigate.

Terraform uploads the state to `s3://ACTUAL_BUCKET_NAME/sitepulse/production/terraform.tfstate`.
It may leave the local `terraform.tfstate` file in place. Do not delete it yet.

Only `infra/terraform` is migrated. `infra/state-bootstrap` stays on its local backend.

## Phase E: Verify

Still in `infra/terraform`:

```bash
terraform state list
terraform state pull > "$HOME/remote-state-check.json" && chmod 600 "$HOME/remote-state-check.json"
terraform plan
```

(`state pull` prints the whole state, so write it to a private file instead of the terminal, and
delete that file afterwards.) Check:

1. `terraform state list` lists your production resources (VPC, instance, database, IAM and so on).
   An empty list is a failure.
2. In the pulled file, `lineage` is the same as the one you recorded in Phase C, `serial` is the
   same or higher, and the resource count matches:

   ```bash
   jq '{serial, lineage, resources: (.resources | length)}' "$HOME/remote-state-check.json"
   ```
3. `terraform plan` ends with **"No changes"**: 0 to add, 0 to change, 0 to destroy.

If the plan shows anything else, **stop and investigate. Do not apply.** Differences usually mean
one of two things, and neither is a reason to apply right away:

- The code contains changes that were merged but never applied (for example resources added in a
  recent milestone). That is expected work, not a migration failure; decide separately whether and
  when to apply it.
- The real infrastructure drifted from the state. Find out why first.

State migration and drift are separate problems; settle the migration first. Keep the Phase C
backup until the remote state has worked for a while.

Optionally confirm that locking works: while a `terraform plan` is running, an object named
`sitepulse/production/terraform.tfstate.tflock` exists briefly in the bucket.

After the checks, delete `remote-state-check.json`. Once you are confident, move the stale local
`terraform.tfstate` and `terraform.tfstate.backup` out of the repository directory into your private
backup storage, so nobody mistakes them for the live state.

### If something goes wrong

- Before you confirm the copy, nothing has changed: stop.
- After a failed or interrupted copy, do not retry with `-force-copy` or `state push -force`. Look
  at the remote object (`aws s3api head-object`) and at the error, then ask for review.
- The Phase C backup is your recovery copy of the original state.

## Phase F: Normal operation afterwards

A fresh checkout must be initialized with the backend settings file:

```bash
cd infra/terraform
cp backend.hcl.example backend.hcl     # then put the real bucket name in it (never commit it)
terraform init -backend-config=backend.hcl
```

- `backend.hcl` is local and git-ignored, so each person and machine needs their own copy. Get the
  bucket name from the project owner. The bucket name is not a secret, but the file stays out of git.
- Credentials come from the normal AWS credential chain, for example `AWS_PROFILE` or SSO login.
  Never put access keys in `backend.hcl`.
- After that, `terraform plan` and `terraform apply` work as before, with the state in S3 and
  locking through the `.tflock` object. If a run is killed, a stale lock object can remain;
  `terraform force-unlock` is the tool for that, and only after you are certain nobody is running
  Terraform.
- CI keeps using `terraform init -backend=false`. It never reads or writes this state.
- Versioning is on, so an earlier state version can be restored from the bucket after a mistake.