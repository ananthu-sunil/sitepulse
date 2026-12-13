# SitePulse AWS shutdown and reactivation runbook

Operational guide for pausing SitePulse development: destroy the AWS infrastructure that costs
money, keep everything needed to rebuild it, and bring it back later.

Commands are for **Windows PowerShell** (tested quoting rules: Windows PowerShell 5.1). Run them
from the repository root unless a step says otherwise.

> [!CAUTION]
> **This procedure permanently deletes the production database and all its data.**
> With `db_skip_final_snapshot = true` no final snapshot is taken, and the automated backups are
> deleted together with the instance. Nothing in AWS can restore the data afterwards. If the data
> matters, stop here and read [Keeping the data instead](#keeping-the-data-instead).
>
> **Never delete the Terraform state bucket `sitepulse-tfstate-ap-south-2-m8q2v7k9`, the state
> object in it, or the `infra/state-bootstrap` configuration as part of a SitePulse shutdown.**

## Contents

1. [Purpose and scope](#1-purpose-and-scope)
2. [What is kept and what is destroyed](#2-what-is-kept-and-what-is-destroyed)
3. [Prerequisites](#3-prerequisites)
4. [Shutdown procedure](#4-shutdown-procedure)
   - [A. Pre-shutdown checklist](#a-pre-shutdown-checklist)
   - [B. RDS preparation (deletion protection)](#b-rds-preparation-deletion-protection)
   - [C. Terraform destruction](#c-terraform-destruction)
   - [D. External resource review and cleanup](#d-external-resource-review-and-cleanup)
   - [E. Post-shutdown verification](#e-post-shutdown-verification)
   - [F. Billing verification](#f-billing-verification)
5. [Reactivation procedure](#5-reactivation-procedure)
6. [Troubleshooting](#6-troubleshooting)
7. [Final shutdown checklist](#7-final-shutdown-checklist)
8. [Final reactivation checklist](#8-final-reactivation-checklist)
9. [Facts, sources and what is unverified](#9-facts-sources-and-what-is-unverified)

---

## 1. Purpose and scope

**Use this when** development pauses for days, weeks or months and the running costs of EC2, RDS,
the public IPv4 address, CloudWatch alarms and similar should stop.

**In scope:** the Terraform root `infra/terraform` (state in S3), and a review of the AWS resources
around it that Terraform does not manage.

**Out of scope:** the local Kind/Helm/Argo CD environment (`infra/kubernetes`, `infra/helm`,
`infra/argocd`) and Docker Compose. They run on your machine and cost nothing in AWS.

**Why destroy instead of stop:** a stopped EC2 instance still pays for its EBS volume, and RDS
starts a stopped database again automatically after seven days. `terraform destroy` removes the
compute, database, network and monitoring completely. Terraform can recreate all of it from Git
later.

## 2. What is kept and what is destroyed

### Managed by `infra/terraform`: destroyed by `terraform destroy`

All names use `local.name = "${var.project_name}-${var.environment}"`, which is
`sitepulse-production` with the default variables.

| File | Resources (Terraform address → AWS name) |
|---|---|
| `network.tf` | `aws_vpc.main` (`sitepulse-production-vpc`), `aws_internet_gateway.main`, `aws_subnet.public`, `aws_subnet.private[0..1]`, `aws_route_table.public`, `aws_route_table.private`, `aws_route_table_association.public`, `aws_route_table_association.private[0..1]`. **No NAT Gateway, no Elastic IP.** |
| `security-groups.tf` | `aws_security_group.app` (`sitepulse-production-app`), `aws_security_group.database` (`sitepulse-production-database`), ingress rule `app_http` (one per `allowed_app_cidrs` entry), egress rules `app_https`, `app_http_scan`, `app_to_database`, ingress `database_from_app` |
| `iam.tf` | `aws_iam_role.ec2` and `aws_iam_instance_profile.ec2` (both `sitepulse-production-ec2`), attachments of the AWS managed policies `AmazonSSMManagedInstanceCore` and `AmazonEC2ContainerRegistryReadOnly`, inline policies `read-database-url-parameter` and `write-container-logs` |
| `ec2.tf` | `aws_instance.app` (`sitepulse-production-app`, `t3.small`), with its encrypted gp3 root volume (`delete_on_termination = true`) |
| `rds.tf` | `aws_db_subnet_group.main` (`sitepulse-production-db`), `aws_db_instance.main` (`sitepulse-production-postgres`) |
| `github-deploy.tf` | `aws_ssm_document.deploy` (`sitepulse-production-deploy`), `aws_iam_role.github_deploy` (`sitepulse-production-github-deploy`), `aws_iam_role_policy.github_deploy` |
| `observability.tf` | `aws_cloudwatch_log_group.app` (`/sitepulse/production/server`, `/worker`, `/client`, `/migration`, **including their logs**), `aws_sns_topic.alerts` (`sitepulse-production-alerts`), `aws_sns_topic_policy.alerts`, `aws_sns_topic_subscription.alerts_email` (only if `alert_email` is set), alarms `sitepulse-production-ec2-cpu-high`, `-ec2-status-check-failed`, `-rds-cpu-high`, `-rds-free-storage-low`, dashboard `sitepulse-production-overview` |

That is about 40 resources, plus one ingress rule per allowed CIDR. `terraform state list` shows
the exact list.

Things that go away *with* those resources, without being separate Terraform resources:

- **The EC2 root EBS volume** (deleted on termination).
- **The RDS automated backups** (deleted with the instance; see [B](#b-rds-preparation-deletion-protection)).
- **The RDS-managed master password secret** in Secrets Manager (`manage_master_user_password = true`).
  RDS owns it and removes it when the instance is deleted. *Check this in [D](#d-external-resource-review-and-cleanup).*

### Not managed by `infra/terraform`: survives `terraform destroy`

| Resource | Where it comes from | Keep or delete during a shutdown |
|---|---|---|
| **S3 bucket `sitepulse-tfstate-ap-south-2-m8q2v7k9`** and the object `sitepulse/production/terraform.tfstate` (plus `...tflock` while Terraform runs) | `infra/state-bootstrap` (its own **local** state) | **KEEP. Never delete.** Costs cents. |
| `infra/state-bootstrap/terraform.tfstate` | Local file | **KEEP**, backed up privately (see `infra/state-bootstrap/README.md`). |
| GitHub OIDC provider `token.actions.githubusercontent.com` | Account-wide, only *read* by `github-deploy.tf` (`data "aws_iam_openid_connect_provider"`) | **KEEP.** Free. Other repositories may use it. |
| IAM role for ECR publishing (GitHub secret `AWS_ROLE_ARN`, used by `ecr-publish.yml`) | Created outside this repository | **KEEP.** Free. |
| ECR repositories `sitepulse/server`, `sitepulse/worker`, `sitepulse/client` and their images | Created before Terraform; not managed here | **Review.** Image storage is billed per GB-month. |
| SSM parameter `/sitepulse/production/database-url` (SecureString) | Created by hand (README, "Database credentials") | Review. A standard parameter is free; it points at a database that will no longer exist. |
| Manual RDS snapshots, EBS snapshots | Only if someone created them | Review. Snapshot storage is billed. |
| AWS managed KMS keys (`aws/rds`, `aws/ebs`, `aws/ssm`, `aws/secretsmanager`) | AWS | Leave alone. No monthly fee. Terraform creates **no** customer-managed key. |

### Kept locally and in Git

| Item | Why it matters |
|---|---|
| `infra/terraform/*.tf`, `.terraform.lock.hcl`, Git history | The infrastructure definition. The lock file pins the AWS provider (`hashicorp/aws` **6.75.0**), so the rebuild uses the same provider. |
| `infra/terraform/terraform.tfvars` (git-ignored) | Your region, allowed CIDRs, OIDC subject prefix, alert email. Needed for the rebuild. Back it up. |
| `infra/terraform/backend.hcl` (git-ignored) | Tells `terraform init` where the state is. Recreate from `backend.hcl.example` if lost. |

### Why the state bucket must survive

After the destroy, the state in S3 is (nearly) empty, but it is still the record that says
"nothing is deployed". Keeping it, and the bucket, means:

- **Reactivation is a plain `terraform init` + `terraform apply`.** If the state were deleted while
  resources still existed (for example after a partial destroy), Terraform would try to create
  duplicates and fail on existing names, and you would have to import or delete things by hand.
- **The bucket is versioned.** Every earlier state version, including the full pre-shutdown state,
  stays recoverable from S3. That only works if the bucket is kept.
- **Locking keeps working.** `use_lockfile = true` stores the lock as an object in the same bucket.
- **The bucket is protected on purpose** (`prevent_destroy = true`, `force_destroy = false` in
  `infra/state-bootstrap`). Removing that protection is never part of this procedure.

## 3. Prerequisites

| Tool | Version | Check |
|---|---|---|
| Terraform | 1.17.3 (`required_version = ">= 1.10.0"`) | `terraform version` |
| AWS CLI | v2 | `aws --version` |
| Git, GitHub CLI (`gh`) | any recent | `git --version`, `gh auth status` |

AWS credentials for a person/role that may delete EC2, RDS, VPC, IAM, CloudWatch, SNS and SSM
resources (your admin profile), **not** the GitHub Actions identities. Set the profile once per
terminal:

```powershell
$env:AWS_PROFILE = "<your-admin-profile>"     # skip if you use the default profile
$env:AWS_REGION  = "ap-south-2"
```

**PowerShell quoting rule used throughout this document:** Windows PowerShell 5.1 splits a native
argument such as `-out=shutdown.tfplan` at the dot (Terraform receives `-out=shutdown` and
`.tfplan`). Always write such arguments in quotes: `"-out=shutdown.tfplan"`. See
[Troubleshooting](#too-many-command-line-arguments).

---

## 4. Shutdown procedure

### A. Pre-shutdown checklist

**A1. Clean Git working tree**

```powershell
Set-Location D:\Projects\Devops\Sitepulse
git status
git log --oneline -1
```

*Why:* the destroy uses the code on disk. Uncommitted changes to `.tf` files would change what is
destroyed. Commit or stash them first. Also look for state files listed as untracked (`??`); see
[A7](#a7-back-up-the-state-and-keep-backups-out-of-git).

**A2. Confirm the AWS account and identity**

```powershell
aws sts get-caller-identity --query "[Account,Arn]" --output table
```

*Why:* the destroy acts on whatever account the credentials belong to. Check that the account ID is
the SitePulse account and the ARN is your admin identity.

**A3. Confirm the region**

```powershell
aws configure get region
Select-String -Path infra\terraform\terraform.tfvars -Pattern '^\s*aws_region'
```

Both must say `ap-south-2` (Hyderabad). *Why:* Terraform uses `aws_region` from `terraform.tfvars`.
The AWS CLI checks later in this document use `--region ap-south-2` explicitly, so a different
default region cannot make a check look empty.

**A4. Go to the Terraform directory**

```powershell
Set-Location D:\Projects\Devops\Sitepulse\infra\terraform
Test-Path .\versions.tf, .\backend.hcl, .\terraform.tfvars
```

All three must be `True`. *Why:* running Terraform in the wrong directory (for example
`infra/state-bootstrap`) would act on a different configuration. If `backend.hcl` is missing,
recreate it from `backend.hcl.example` with the bucket name `sitepulse-tfstate-ap-south-2-m8q2v7k9`.

**A5. Initialize and confirm the backend is S3**

```powershell
terraform init -backend-config=backend.hcl
(Get-Content .terraform\terraform.tfstate -Raw | ConvertFrom-Json).backend | Select-Object type, @{n='bucket';e={$_.config.bucket}}, @{n='key';e={$_.config.key}}
```

Expected: `type` = `s3`, `bucket` = `sitepulse-tfstate-ap-south-2-m8q2v7k9`, `key` =
`sitepulse/production/terraform.tfstate`. *Why:* if the backend were `local`, Terraform would read
the (now empty, 0-byte) local `terraform.tfstate`. It would believe nothing exists and destroy
nothing. Never answer `yes` to a prompt about migrating or copying state during a shutdown.

**A6. Confirm the workspace and inspect the state**

```powershell
terraform workspace show            # must print: default
terraform state list
terraform state list | Measure-Object | Select-Object -ExpandProperty Count
```

*Why:* the state key belongs to the `default` workspace. `state list` shows exactly what Terraform
will destroy. Expect the resources from [section 2](#managed-by-infraterraform-destroyed-by-terraform-destroy)
(about 40, plus data sources that start with `data.`). No `aws_s3_bucket` may appear. The state
bucket is not in this state.

#### A7. Back up the state and keep backups out of Git

Make a byte-exact copy of the remote state **outside the repository**. Copying the object straight
from S3 avoids PowerShell re-encoding the file: Windows PowerShell 5.1 writes `>` output as UTF-16,
which corrupts a state file.

```powershell
$backupDir = Join-Path $HOME "sitepulse-backups"
New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backup = Join-Path $backupDir "sitepulse-state-before-shutdown-$stamp.tfstate"

aws s3 cp "s3://sitepulse-tfstate-ap-south-2-m8q2v7k9/sitepulse/production/terraform.tfstate" $backup --region ap-south-2

# Only your Windows user may read it.
icacls $backup /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null

# Sanity check without printing contents: serial, lineage and number of resources.
$s = Get-Content $backup -Raw | ConvertFrom-Json
"serial=$($s.serial) lineage=$($s.lineage) resources=$($s.resources.Count)"
```

*Why:* the state contains resource IDs, ARNs, the RDS endpoint, the Secrets Manager secret ARN and
other infrastructure details. It is not needed for a rebuild, but it records what existed and helps
with any partial-destroy cleanup. The bucket's versioning keeps old versions too. This copy is a
second, independent one.

**Rules for state backups:**

- Never inside the repository, never committed, never pasted into chats or issues.
- `sitepulse-state-before-shutdown.json`, made during an earlier shutdown attempt, is in
  `infra/terraform/` and is **not** covered by `.gitignore` (Git lists it as untracked, so
  `git add .` would commit it). Move it out of the repository now:

  ```powershell
  Move-Item D:\Projects\Devops\Sitepulse\infra\terraform\sitepulse-state-before-shutdown.json (Join-Path $HOME "sitepulse-backups\")
  git -C D:\Projects\Devops\Sitepulse status --short
  ```

**`.gitignore` coverage** (repository root `.gitignore`, checked with `git check-ignore -v`):

| Pattern | Covers | Status |
|---|---|---|
| `*.tfstate` | `terraform.tfstate` | present |
| `*.tfstate.*` | `terraform.tfstate.backup`, `*.tfstate.<n>.backup` | present |
| `*.tfplan` | `shutdown.tfplan`, `tfplan` with extension | present |
| `tfplan` | the extension-less `tfplan` file | present |
| `/infra/terraform/backend.hcl` | real backend settings | present |
| `*.tfvars` (except `*.tfvars.example`) | `terraform.tfvars` | present |
| **`sitepulse-state-*.json`** | state backups saved as `.json` | **missing, recommended** |
| **`*.tfstate.json`, `*state-backup*`** | other backup names | **missing, recommended** |

Recommended addition to `.gitignore` (in a normal pull request, not during the shutdown):

```gitignore
# Local Terraform state backups, whatever they are called.
sitepulse-state-*.json
*.tfstate.json
*state-backup*
```

Also back up `infra/terraform/terraform.tfvars`, `infra/terraform/backend.hcl` and
`infra/state-bootstrap/terraform.tfstate` to the same private folder. They are git-ignored, so Git
does not keep them.

**A8. Make sure nothing is deploying, and stop deployments during the pause**

```powershell
gh run list --workflow ecr-publish.yml --limit 5
aws ssm list-commands --region ap-south-2 --filters "key=DocumentName,value=sitepulse-production-deploy" --max-items 5 --query "Commands[].[CommandId,Status,RequestedDateTime]" --output table
```

No run or command may be `in_progress` / `InProgress`. *Why:* destroying the instance in the middle
of a deployment leaves a confusing failed run.

During the pause, every push to `main` would still run `ecr-publish.yml`. It would push new images
to ECR (storage cost) and then fail in its `deploy` job, because `SITEPULSE_INSTANCE_ID` points at a
terminated instance. Disable the workflow for the pause:

```powershell
gh workflow disable ecr-publish.yml
gh workflow list
```

`ci.yml` and `terraform-ci.yml` need no AWS access and can stay enabled.

### B. RDS preparation (deletion protection)

This is the step that failed in the first shutdown attempt.

**What happened (historical, from the earlier shutdown attempt):** `terraform destroy` stopped with

```text
Cannot delete protected DB Instance, please disable deletion protection and try again.
```

The destroy plan at that time showed, for `aws_db_instance.main`:

```hcl
deletion_protection      = true
skip_final_snapshot      = false
delete_automated_backups = true
```

The instance `sitepulse-production-postgres` was observed as PostgreSQL 17, `db.t4g.micro`,
20 GB gp3, backup retention 7 days, deletion protection on, encrypted, master password managed by
Secrets Manager. These values match the variable defaults in `variables.tf` and the settings in
`rds.tf`. The live values are historical observations.

**Why it fails.** `rds.tf` takes both settings from variables:

```hcl
deletion_protection       = var.db_deletion_protection
skip_final_snapshot       = var.db_skip_final_snapshot
final_snapshot_identifier = var.db_skip_final_snapshot ? null : "${local.name}-postgres-final"
```

`db_deletion_protection` defaults to `true` and `db_skip_final_snapshot` to `false` (keep data by
default). With deletion protection on, AWS refuses the delete API call itself, whatever Terraform
plans. With `skip_final_snapshot = false`, Terraform would create the snapshot
`sitepulse-production-postgres-final` and keep it after the database is gone, billed as snapshot
storage.

**Decision taken:** no final snapshot is needed for this temporary production deployment.

**B1. Set the variables** in `infra/terraform/terraform.tfvars`:

```hcl
db_deletion_protection = false
db_skip_final_snapshot = true
```

(At the time of writing, the local `terraform.tfvars` already contains these two lines.)

> [!WARNING]
> `db_skip_final_snapshot = true` means **the database contents are permanently discarded** when
> the instance is deleted. There is no undo.

**B2. Turn off deletion protection on the running instance.**

*Why a separate step:* changing the variable only changes Terraform's *desired* state. During
`terraform destroy`, Terraform does not first apply `deletion_protection = false` to the live
instance and then delete it. It calls the delete API against the instance as it is, so AWS refuses
again. (`terraform apply` could make the change first, but that would also apply any other
pending changes. The CLI call below changes exactly one setting.)

```powershell
aws rds modify-db-instance `
  --db-instance-identifier sitepulse-production-postgres `
  --no-deletion-protection `
  --apply-immediately `
  --region ap-south-2
```

Wait until the change is done:

```powershell
aws rds wait db-instance-available `
  --db-instance-identifier sitepulse-production-postgres `
  --region ap-south-2
```

Verify:

```powershell
aws rds describe-db-instances `
  --db-instance-identifier sitepulse-production-postgres `
  --region ap-south-2 `
  --query "DBInstances[0].[DBInstanceStatus,DeletionProtection]"
```

Expected:

```text
[
  "available",
  false
]
```

**B3. Automated backups.** `aws_db_instance` deletes automated backups together with the instance
by default (`delete_automated_backups = true` in the earlier plan; the code does not override it).
So the 7 days of automated backups and point-in-time recovery disappear with the database. They
are **not** a safety net here. Check afterwards in [D](#d-external-resource-review-and-cleanup)
that none were retained.

#### Keeping the data instead

If the data matters, do not skip the final snapshot. Leave `db_skip_final_snapshot = false` (only
set `db_deletion_protection = false` and run B2). The destroy then creates
`sitepulse-production-postgres-final`, which stays and is billed per GB-month until you delete it.
Restoring from it later is a manual step that this repository does not automate.

### C. Terraform destruction

All commands in `infra/terraform`.

**C1. Create and save a destroy plan**

```powershell
Set-Location D:\Projects\Devops\Sitepulse\infra\terraform
terraform plan -destroy "-out=shutdown.tfplan"
Test-Path .\shutdown.tfplan        # must be True
```

*Why a saved plan:* `terraform apply shutdown.tfplan` later executes **exactly** what you reviewed,
with no new prompt for a different plan. The quotes around `-out=...` are required in Windows
PowerShell (see [Troubleshooting](#too-many-command-line-arguments)). `shutdown.tfplan` is
git-ignored (`*.tfplan`) and contains state data. Delete it after the shutdown.

**C2. Review the plan before executing it**

```powershell
terraform show -no-color shutdown.tfplan | Select-String -Pattern "will be destroyed|^Plan:"
terraform show -no-color shutdown.tfplan | Select-String -Pattern "deletion_protection|skip_final_snapshot|delete_automated_backups"
terraform show -no-color shutdown.tfplan | Select-String -Pattern "aws_s3_bucket|tfstate"
```

Check:

| Check | Expected |
|---|---|
| Summary line | `Plan: 0 to add, 0 to change, N to destroy.` N equals the `terraform state list` count without the `data.` entries. |
| RDS settings | `deletion_protection = false`, `skip_final_snapshot = true` |
| S3 / state bucket | **no output** from the third command. The backend bucket is not in this state and must never appear. |
| Anything to add or change | none. "to add" or "to change" means this is not a pure destroy. Stop. |

If the plan still shows `deletion_protection = true`, the plan was made before B1 or with another
`tfvars` file. Fix it and plan again.

**C3. Execute**

```powershell
terraform apply shutdown.tfplan
```

A saved plan runs **without** a confirmation prompt: reviewing it in C2 was the confirmation.
The alternative is `terraform destroy` without a saved plan. It plans again and asks:

```text
Do you really want to destroy all resources?
  ...
  Enter a value:
```

Only the exact word `yes` continues. Never use `-auto-approve` for this.

Expect several minutes. The RDS deletion is the longest part (typically 5 to 15 minutes; not
measured for this stack).

**C4. If the destroy stops part-way**

Never assume a failed destroy deleted nothing, or everything. Terraform removes each resource from
the state as soon as AWS confirms its deletion, so the state is the truth:

```powershell
terraform state list
terraform plan -destroy "-out=shutdown.tfplan"     # plan again from the current state
```

Read the error, fix the cause (for example deletion protection, B2), review the new plan (C2) and
apply it (C3). A saved plan becomes **stale** after a failed apply and is refused (`Saved plan is
stale`). Always create a fresh one. Do not use `terraform state rm` to "get past" an error: that
leaves the resource running and billed, with nothing tracking it.

**C5. Confirm the state is empty and clean up local files**

```powershell
terraform state list               # must print nothing
Remove-Item .\shutdown.tfplan, .\tfplan -ErrorAction SilentlyContinue
```

*Why delete the plan files:* they contain the full prior state, including resource details.

### D. External resource review and cleanup

An empty Terraform state only proves that Terraform's resources are gone. These commands check the
rest of the account in `ap-south-2`. Review first, delete only what you are sure about.

```powershell
$r = "ap-south-2"
```

| What | Command | Cost if left | Normal result after shutdown |
|---|---|---|---|
| EC2 instances (not terminated) | `aws ec2 describe-instances --region $r --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[].Instances[].[InstanceId,State.Name,Tags[?Key=='Name']|[0].Value]" --output table` | compute + EBS | empty |
| EBS volumes | `aws ec2 describe-volumes --region $r --query "Volumes[].[VolumeId,State,Size,Tags[?Key=='Name']|[0].Value]" --output table` | per GB-month | empty (root volume is deleted on termination) |
| EBS snapshots (yours) | `aws ec2 describe-snapshots --region $r --owner-ids self --query "Snapshots[].[SnapshotId,VolumeSize,StartTime,Description]" --output table` | per GB-month | empty unless you made some |
| RDS instances | `aws rds describe-db-instances --region $r --query "DBInstances[].[DBInstanceIdentifier,DBInstanceStatus]" --output table` | instance + storage | empty |
| RDS automated backups (retained) | `aws rds describe-db-instance-automated-backups --region $r --query "DBInstanceAutomatedBackups[].[DBInstanceIdentifier,Status,AllocatedStorage]" --output table` | per GB-month | empty |
| RDS snapshots (manual, incl. final) | `aws rds describe-db-snapshots --region $r --snapshot-type manual --query "DBSnapshots[].[DBSnapshotIdentifier,Status,AllocatedStorage]" --output table` | per GB-month | empty (no `sitepulse-production-postgres-final` with `skip_final_snapshot = true`) |
| NAT Gateways | `aws ec2 describe-nat-gateways --region $r --filter "Name=state,Values=pending,available" --query "NatGateways[].[NatGatewayId,State,VpcId]" --output table` | hourly + data | empty (this stack never had one) |
| Elastic IPs | `aws ec2 describe-addresses --region $r --query "Addresses[].[PublicIp,AllocationId,AssociationId]" --output table` | hourly per public IPv4 | empty (this stack uses an auto-assigned public IP, released on termination) |
| Load balancers | `aws elbv2 describe-load-balancers --region $r --query "LoadBalancers[].[LoadBalancerName,Type,State.Code]" --output table` and `aws elb describe-load-balancers --region $r --query "LoadBalancerDescriptions[].LoadBalancerName"` | hourly | empty (none in this stack) |
| ECR repositories | `aws ecr describe-repositories --region $r --query "repositories[].repositoryName" --output table` | storage only | `sitepulse/server`, `sitepulse/worker`, `sitepulse/client` (expected, outside Terraform) |
| CloudWatch log groups | `aws logs describe-log-groups --region $r --log-group-name-prefix /sitepulse --query "logGroups[].[logGroupName,storedBytes]" --output table` | per GB stored | empty (Terraform deleted the four groups and their logs) |
| Secrets Manager | `aws secretsmanager list-secrets --region $r --include-planned-deletion --query "SecretList[].[Name,OwningService,DeletedDate]" --output table` | per secret-month | no active `rds!db-...` secret for the deleted instance. One with a `DeletedDate` is already scheduled for deletion. |
| SSM parameters | `aws ssm describe-parameters --region $r --parameter-filters "Key=Name,Option=BeginsWith,Values=/sitepulse/" --query "Parameters[].[Name,Type,Tier,LastModifiedDate]" --output table` | free (Standard tier) | `/sitepulse/production/database-url` (expected, outside Terraform) |
| Customer-managed KMS keys | `aws kms list-aliases --region $r --query "Aliases[?!starts_with(AliasName,'alias/aws/')].[AliasName,TargetKeyId]" --output table` | per key-month | empty (Terraform creates none) |

**ECR images: decide.** Storage is the only cost. See how much there is:

```powershell
foreach ($repo in "sitepulse/server","sitepulse/worker","sitepulse/client") {
  $bytes = aws ecr describe-images --region $r --repository-name $repo --query "sum(imageDetails[].imageSizeInBytes)" --output text
  $count = aws ecr describe-images --region $r --repository-name $repo --query "length(imageDetails)" --output text
  "{0,-18} images={1,4}  size={2:N1} MB" -f $repo, $count, ([double]$bytes / 1MB)
}
```

Keeping a few images is cheap and makes reactivation faster. Delete old images only if you want
zero storage cost. The publishing workflow rebuilds and pushes them on the next push to `main`.
Deleting the **repositories** themselves is not recommended: they were created outside Terraform,
and `ecr-publish.yml` expects them.

**SSM parameter `/sitepulse/production/database-url`.** It still holds the connection string for
the deleted database, including the application user's password. That user no longer exists
anywhere. Keeping the parameter is free and harmless. Reactivation overwrites it (section 5). If
you prefer to remove it, `aws ssm delete-parameter --region $r --name /sitepulse/production/database-url`.

**Do not delete during a SitePulse shutdown:**

- the GitHub OIDC provider (account-wide, free, read by `github-deploy.tf`);
- the ECR-publishing IAM role (GitHub secret `AWS_ROLE_ARN`) or other shared IAM resources;
- any customer-managed KMS key you did not create for SitePulse (deleting a key makes everything
  encrypted with it unreadable);
- the state bucket `sitepulse-tfstate-ap-south-2-m8q2v7k9`, its objects or its versions;
- anything in `infra/state-bootstrap`. Never run `terraform destroy` there.

### E. Post-shutdown verification

```powershell
$r = "ap-south-2"
Set-Location D:\Projects\Devops\Sitepulse\infra\terraform

# Terraform: nothing left, and the next plan has nothing to destroy.
terraform state list
terraform plan -destroy -no-color | Select-String "No changes|^Plan:"

# EC2 instance terminated (or gone after about an hour).
aws ec2 describe-instances --region $r --filters "Name=tag:Name,Values=sitepulse-production-app" --query "Reservations[].Instances[].[InstanceId,State.Name]" --output table

# RDS instance deleted (DBInstanceNotFound is the expected result).
aws rds describe-db-instances --region $r --db-instance-identifier sitepulse-production-postgres

# Networking removed.
aws ec2 describe-vpcs --region $r --filters "Name=tag:Name,Values=sitepulse-production-vpc" --query "Vpcs[].VpcId"
aws ec2 describe-security-groups --region $r --filters "Name=group-name,Values=sitepulse-production-app,sitepulse-production-database" --query "SecurityGroups[].GroupId"

# IAM roles removed (NoSuchEntity is the expected result for each).
aws iam get-role --role-name sitepulse-production-ec2
aws iam get-role --role-name sitepulse-production-github-deploy
aws iam get-instance-profile --instance-profile-name sitepulse-production-ec2

# Monitoring removed.
aws cloudwatch describe-alarms --region $r --alarm-name-prefix sitepulse-production --query "MetricAlarms[].AlarmName"
aws cloudwatch list-dashboards --region $r --dashboard-name-prefix sitepulse-production --query "DashboardEntries[].DashboardName"
aws sns list-topics --region $r --query "Topics[?contains(TopicArn,'sitepulse-production-alerts')]"
aws ssm describe-document --region $r --name sitepulse-production-deploy   # InvalidDocument expected

# The state bucket and state object are STILL there (this is required).
aws s3api head-object --region $r --bucket sitepulse-tfstate-ap-south-2-m8q2v7k9 --key sitepulse/production/terraform.tfstate --query "[ContentLength,LastModified]"
```

Then run the NAT Gateway, Elastic IP, ECR, log group, backup and snapshot commands from
[D](#d-external-resource-review-and-cleanup) once more and note the results.

Expected outcome: empty lists, or `NotFound` / `NoSuchEntity` / `InvalidDocument` errors for
everything except the state object, the ECR repositories and the SSM parameter.

> **An empty Terraform state does not mean zero AWS charges.** Snapshots, retained backups, ECR
> images, log groups created outside Terraform, Secrets Manager secrets, customer-managed KMS keys
> and resources in other regions are all invisible to this state.

### F. Billing verification

1. **AWS Billing and Cost Management → Bills** (console). Check the current month by service.
   EC2, RDS, VPC (public IPv4) and CloudWatch should stop growing after the shutdown day.
2. **Cost Explorer**: *Group by* **Service**, filter *Region* = `ap-south-2`, granularity **Daily**.
   The days after the shutdown should show only small storage items. Also group by **Region**
   once, to catch anything accidentally created in another region.
3. **Free Tier** page: shows usage that the Free Tier still covers, which can hide costs.
4. Optional: **Budgets → Create budget** with a small monthly amount (for example 1 USD) and an
   email alert, so a forgotten resource is noticed.

Billing data lags: Cost Explorer typically updates within 24 hours, and some items take longer.
The shutdown day itself still shows partial charges. Expected residual charges: the S3 state bucket
(cents), ECR image storage, and any snapshots or backups you chose to keep. Check again 2 to 3
days after the shutdown.

---

## 5. Reactivation procedure

`terraform apply` recreates the infrastructure, but **not** its data: the database comes back
**empty**, deleted ECR images are not restored, and old logs are gone. The steps below rebuild
everything in order.

**R1. Check that the backend and state still exist**

```powershell
$r = "ap-south-2"
aws sts get-caller-identity --query "[Account,Arn]" --output table
aws s3api head-bucket --region $r --bucket sitepulse-tfstate-ap-south-2-m8q2v7k9
aws s3api head-object --region $r --bucket sitepulse-tfstate-ap-south-2-m8q2v7k9 --key sitepulse/production/terraform.tfstate --query "[ContentLength,LastModified]"
```

*Why:* if the bucket were gone, `terraform init` would fail. Recreate it from `infra/state-bootstrap`
(see its README) before continuing. Do **not** let Terraform create an empty local state instead.

**R2. Go to the Terraform directory and update the code**

```powershell
Set-Location D:\Projects\Devops\Sitepulse
git switch main
git pull
Set-Location infra\terraform
Test-Path .\backend.hcl, .\terraform.tfvars      # restore them from your private backup if False
```

**R3. Initialize**

```powershell
terraform version          # 1.17.3 or newer, at least 1.10.0
terraform init -backend-config=backend.hcl
```

*Why:* downloads the provider version pinned in `.terraform.lock.hcl` (`hashicorp/aws` 6.75.0) and
connects to the S3 backend. If `init` asks to migrate or copy state, answer **no** and check
`backend.hcl`.

**R4. Confirm workspace and state**

```powershell
terraform workspace show        # default
terraform state list            # empty after a complete shutdown
```

If the state still lists resources, the shutdown was incomplete. Find out what still exists before
applying.

**R5. Review `terraform.tfvars`**

| Variable | Set to | Why |
|---|---|---|
| `aws_region` | `"ap-south-2"` | Same region as the state bucket and ECR. |
| `allowed_app_cidrs` | `["<your current IP>/32"]` | Your public IP has probably changed. Get it with `(Invoke-RestMethod https://checkip.amazonaws.com).Trim()`. |
| `github_oidc_subject_prefix` | unchanged | Must match the repository's OIDC `sub` (`gh api repos/ananthu-sunil/sitepulse/actions/oidc/customization/sub`). |
| `alert_email` | your address | Alarm notifications. |
| `db_deletion_protection` | **`true`** (recommended while running) | Puts the protection back. Remember B2 at the next shutdown. |
| `db_skip_final_snapshot` | **`false`** (recommended while running) | A later destroy keeps a final snapshot unless you decide otherwise. |

**R6. Check the GitHub OIDC provider still exists**

```powershell
aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[].Arn" --output text
```

It must contain `token.actions.githubusercontent.com`. *Why:* `github-deploy.tf` looks it up and
the plan fails if it is missing. Recreate it manually (audience `sts.amazonaws.com`, see
`docs/automated-deployment.md`) only if it is really gone.

**R7. Check the ECR repositories and images**

```powershell
aws ecr describe-repositories --region $r --query "repositories[].repositoryName" --output table
aws ecr describe-images --region $r --repository-name sitepulse/server --query "sort_by(imageDetails,&imagePushedAt)[-3:].[imageTags[0],imagePushedAt]" --output table
```

If the repositories are missing, recreate `sitepulse/server`, `sitepulse/worker` and
`sitepulse/client` before deploying. They are not created by Terraform.

**R8. Plan**

```powershell
terraform plan "-out=reactivate.tfplan"
```

**R9. Review the plan**

```powershell
terraform show -no-color reactivate.tfplan | Select-String "^Plan:"
```

Expected: `Plan: N to add, 0 to change, 0 to destroy.` N is about 40 (one more per allowed CIDR,
one fewer without `alert_email`). Anything **to destroy** or **to change** means the state is not
empty. Stop and investigate. Review the cost section of `infra/terraform/README.md` before applying.

**R10. Apply**

```powershell
terraform apply reactivate.tfplan
Remove-Item .\reactivate.tfplan
terraform output app_url
terraform output github_actions_variables
```

The RDS instance takes the longest (often 10 minutes or more).

**R11. Confirm the alert email again.** The SNS subscription is new: AWS sends a confirmation email
to `alert_email`. Click "Confirm subscription", otherwise no alarm reaches you.

**R12. Update the GitHub repository variables.** The new instance has a **new instance ID**:

```powershell
$vars = terraform output -json github_actions_variables | ConvertFrom-Json
gh variable set SITEPULSE_INSTANCE_ID     --body $vars.SITEPULSE_INSTANCE_ID
gh variable set AWS_DEPLOY_ROLE_ARN       --body $vars.AWS_DEPLOY_ROLE_ARN
gh variable set SITEPULSE_DEPLOY_DOCUMENT --body $vars.SITEPULSE_DEPLOY_DOCUMENT
gh variable list
```

(The role ARN and document name are derived from fixed names and usually do not change. Setting
them again is harmless.)

**R13. Prepare the EC2 host.** The new instance is empty. Run the bootstrap through SSM, exactly as
in [`docs/ec2-bootstrap.md`](../../docs/ec2-bootstrap.md), section "Run the bootstrap through SSM
Run Command (PowerShell)". It installs Docker, the Compose file, the deployment scripts and the
secret-restore unit. Then do its "Check the host afterwards" step.

**R14. Initialize the fresh database.** The new RDS instance contains only the empty database
`sitepulse` and the RDS master user. It has **no application user and no data**:

1. Follow `infra/terraform/README.md`, section **"Database credentials: required before the first
   deployment" → "Steps"**. Open the Session Manager tunnel, create the application user
   (`sitepulse_app`), and write the new connection string to the SSM SecureString
   `/sitepulse/production/database-url` with `Overwrite: true`. The old parameter value is useless:
   it names a user and password that no longer exist.
2. Get the endpoint from `terraform output rds_address`. Do not reuse the old one from memory.

**R15. Database migrations.** You do not run them separately. Every deployment runs the migration
container first (`scripts/deploy-production.sh`: pull → migrate → start), and the empty database
gets the full schema (`001_create_monitoring_tables.sql`, `002_add_scan_error.sql`). If the
migration step fails, the deployment stops before the new containers start. Check the SSM command
output.

**R16. Images and first deployment.** Enable the publishing workflow again, then deploy:

```powershell
gh workflow enable ecr-publish.yml
```

- **If ECR images were deleted, or you want a fresh build:** push a commit to `main`, or run the
  workflow by hand (`gh workflow run ecr-publish.yml --ref main`). It validates, builds, pushes the
  images tagged with the commit SHA, and deploys.
- **If the images are still in ECR:** run the same workflow on `main`, or deploy a specific SHA by
  hand as in `docs/automated-deployment.md`, section "Triggering a deployment by hand".

```powershell
gh run watch                 # pick the ecr-publish run
```

**R17. Verify the application**

```powershell
$ip = terraform output -raw ec2_public_ip
Invoke-RestMethod "http://${ip}:8080/api/health"      # status: ok
Invoke-RestMethod "http://${ip}:8080/api/ready"       # status: ready (database reachable)
Start-Process "http://${ip}:8080"
```

If the requests time out, your IP is not in `allowed_app_cidrs`. Fix `terraform.tfvars` and apply.

**R18. Verify the deployment workflow.** The last `ecr-publish.yml` run must show the `validate`,
`publish` and `deploy` jobs green (`gh run list --workflow ecr-publish.yml --limit 3`). Then check
the CloudWatch dashboard (`terraform output cloudwatch_dashboard_url`) and that log streams appear
in `/sitepulse/production/server` and `/worker`.

---

## 6. Troubleshooting

### RDS: `Cannot delete protected DB Instance`

Deletion protection is still on for the live instance. Do [B2](#b-rds-preparation-deletion-protection):
`modify-db-instance --no-deletion-protection --apply-immediately`, wait for `available`, verify
`DeletionProtection = false`, then plan again (C1) and apply. Setting the variable alone is not
enough.

### `Too many command line arguments`

Seen during the earlier shutdown. Cause (reproduced on this machine): **Windows PowerShell 5.1**
splits unquoted native arguments that start with `-` and contain a dot. So

```powershell
terraform plan -destroy -out=shutdown.tfplan
```

reaches Terraform as `plan -destroy -out=shutdown .tfplan`. Terraform treats `.tfplan` as an
unexpected extra argument and stops. Fix: quote the argument, or separate the value:

```powershell
terraform plan -destroy "-out=shutdown.tfplan"
terraform plan -destroy -out shutdown.tfplan
```

The same applies to `-var-file=...`, `-backend-config=...tfvars` and similar options with a dot.
(PowerShell 7 was not checked.)

### `shutdown.tfplan` does not exist

Usually the same quoting problem. Either the plan command failed (no file written), or a plan was
written to a file named `shutdown` instead. Check:

```powershell
Get-ChildItem shutdown*
```

Delete any stray `shutdown` file (`Remove-Item .\shutdown`). It contains state data and is **not**
matched by the `*.tfplan` ignore pattern. Then create the plan again with the quoted argument.

### `Saved plan is stale`

The state changed after the plan was made, for example by a partial destroy. Create a new plan.
A saved plan is only valid for the state it was made from.

### Partial destroy

See [C4](#c-terraform-destruction). Inspect `terraform state list`, fix the cause, create a new
destroy plan, review it, apply it. Typical causes: deletion protection; a resource still in use for
a short time (wait, then retry); a resource changed by hand in the console (Terraform refreshes
and continues); missing IAM permissions for your identity.

### State lock: `Error acquiring the state lock`

The backend locks with an object `sitepulse/production/terraform.tfstate.tflock` in the state
bucket (`use_lockfile = true`, no DynamoDB). A lock means another Terraform run is active, or a
previous run was killed.

1. Make sure no other terminal, person or pipeline is running Terraform on this stack.
2. Read the lock ID from the error message.
3. Only then: `terraform force-unlock <LOCK_ID>`.

Never delete the `.tflock` object or the state object by hand.

### `terraform init` asks to migrate or copy state

The working directory was initialized against another backend (for example `local`). Answer **no**.
Run `terraform init -backend-config=backend.hcl -reconfigure` only if you are sure `backend.hcl`
contains the correct bucket and key. For moving state, follow `STATE-MIGRATION.md` only.

### The deploy job fails during the pause

`SITEPULSE_INSTANCE_ID` points at the terminated instance. Expected while SitePulse is shut down.
Disable `ecr-publish.yml` (A8) or ignore the failure. Re-enable it in R16.

### Which command does what

| Command | Effect | When to use |
|---|---|---|
| `terraform plan -destroy` | Shows what a destroy would delete. Changes nothing, saves nothing. | Quick look. |
| `terraform plan -destroy "-out=shutdown.tfplan"` | Same, and saves the plan to a file. Changes nothing. | Before every real shutdown (C1). |
| `terraform apply shutdown.tfplan` | Executes **exactly** the saved plan. No prompt. Fails if the state changed since. | The recommended way to destroy (C3). |
| `terraform destroy` | Plans a destroy again **and** executes it after you type `yes`. | Alternative to the two steps above. Read the plan it prints before typing `yes`. |

---

## 7. Final shutdown checklist

- [ ] Git working tree clean; `git status` shows no state files.
- [ ] `aws sts get-caller-identity` shows the SitePulse account and your admin identity.
- [ ] Region `ap-south-2` in the CLI and in `terraform.tfvars`.
- [ ] In `infra/terraform`; `terraform init -backend-config=backend.hcl` done; backend type `s3`, bucket `sitepulse-tfstate-ap-south-2-m8q2v7k9`.
- [ ] `terraform workspace show` = `default`; `terraform state list` reviewed.
- [ ] State backed up to `$HOME\sitepulse-backups\` (outside the repo); `terraform.tfvars`, `backend.hcl` and `infra/state-bootstrap/terraform.tfstate` backed up too.
- [ ] `sitepulse-state-before-shutdown.json` moved out of the repository.
- [ ] No deployment running; `ecr-publish.yml` disabled for the pause.
- [ ] `db_deletion_protection = false`, `db_skip_final_snapshot = true` in `terraform.tfvars`, and I accept that the database data is lost.
- [ ] `aws rds modify-db-instance --no-deletion-protection` done; verified `["available", false]`.
- [ ] `terraform plan -destroy "-out=shutdown.tfplan"` reviewed: 0 to add, 0 to change; RDS flags correct; no S3/state resources.
- [ ] `terraform apply shutdown.tfplan` finished; `terraform state list` is empty.
- [ ] `shutdown.tfplan` and `tfplan` deleted.
- [ ] Section D reviewed: EC2, EBS, snapshots, RDS, retained backups, NAT, EIP, load balancers, ECR, log groups, secrets, SSM parameters, KMS.
- [ ] Section E verification run; state bucket and state object still exist.
- [ ] Billing checked on the day after the shutdown and again 2 to 3 days later.

## 8. Final reactivation checklist

- [ ] State bucket and state object exist (R1).
- [ ] `git pull` on `main`; `backend.hcl` and `terraform.tfvars` present (R2).
- [ ] `terraform init -backend-config=backend.hcl`; workspace `default`; state empty (R3, R4).
- [ ] `terraform.tfvars` reviewed: current IP in `allowed_app_cidrs`, `alert_email`, deletion protection back on (R5).
- [ ] GitHub OIDC provider exists (R6); ECR repositories exist (R7).
- [ ] Plan reviewed: about 40 to add, 0 to change, 0 to destroy (R8, R9).
- [ ] `terraform apply` done (R10); SNS subscription confirmed (R11).
- [ ] GitHub variables updated, especially `SITEPULSE_INSTANCE_ID` (R12).
- [ ] EC2 bootstrap run through SSM (R13).
- [ ] Application database user created and `/sitepulse/production/database-url` overwritten (R14).
- [ ] `ecr-publish.yml` enabled; images built/pushed; deployment ran migrations and succeeded (R15, R16).
- [ ] `/api/health` and `/api/ready` respond; the UI loads (R17).
- [ ] Workflow jobs green; CloudWatch dashboard and log streams show data (R18).

---

## 9. Facts, sources and what is unverified

**Verified against the repository (13 December 2026):**

- Backend: `versions.tf` has `backend "s3" {}`. `backend.hcl` has bucket
  `sitepulse-tfstate-ap-south-2-m8q2v7k9`, key `sitepulse/production/terraform.tfstate`, region
  `ap-south-2`, `encrypt = true`, `use_lockfile = true`.
- Provider `hashicorp/aws` 6.75.0 in `.terraform.lock.hcl`. `required_version = ">= 1.10.0"`. CI
  uses Terraform 1.17.3.
- Every resource, name, variable and default quoted from `*.tf` and `variables.tf`, including the
  `rds.tf` lines and the absence of NAT Gateways, Elastic IPs, load balancers and customer KMS keys.
- The OIDC provider is a data source. The ECR repositories, the ECR-publishing role and the SSM
  parameter are outside Terraform.
- `.gitignore` coverage as listed in A7, and that `sitepulse-state-before-shutdown.json` is
  currently untracked and not ignored.
- The PowerShell 5.1 argument-splitting behaviour (reproduced).

**Historical and not verifiable from the repository** (from the earlier shutdown attempt; confirm
in AWS when relevant):

- The exact error text of the failed destroy, and the plan values `deletion_protection = true`,
  `skip_final_snapshot = false`, `delete_automated_backups = true`.
- The live RDS settings (PostgreSQL 17, `db.t4g.micro`, 20 GB, 7-day retention, encrypted). They
  match the code defaults, but the live values were not checked for this document.
- Terraform 1.17.3 as the version on the machine that ran the shutdown.

**To check manually:**

- That RDS deleted its managed master-password secret (`rds!db-...`) together with the instance
  (Secrets Manager command in D).
- That no automated backups were retained (`describe-db-instance-automated-backups`).
- The duration estimates for RDS deletion and creation (not measured for this stack).
- Whether the RDS endpoint hostname is the same after reactivation. Always use
  `terraform output rds_address`.
- Behaviour of the quoting issue in PowerShell 7 (only 5.1 was tested).
