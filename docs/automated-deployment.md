# Automated production deployment

A push to `main` validates the code, publishes the images to ECR and then deploys that
exact commit to the production instance. Nothing is deployed from pull requests or from
any other branch.

## Before you merge to `main`

**Merging this change to `main` starts the production deployment workflow.** The merge
commit is validated, published and then **deployed to the real instance**. Do these steps
first, in this order:

1. **Apply the Terraform change** (`infra/terraform`). It creates the deployment role and
   the SSM document. They do not exist in AWS until you do. Run `terraform plan` first and
   check it matches the [plan expectations](#terraform). Applying is a manual step; no
   pipeline does it.
2. **Set the GitHub repository variables** `AWS_DEPLOY_ROLE_ARN` and
   `SITEPULSE_INSTANCE_ID` (see [GitHub configuration](#github-configuration-repository-variables)).
3. **Confirm the host is ready for a real deployment.** The merge will run
   `/opt/sitepulse/scripts/deploy-production.sh` for real: the instance must be bootstrapped,
   and the `/sitepulse/production/database-url` SSM parameter must exist.
4. Only then merge.

If you merge first, nothing unsafe happens, but the pipeline fails: with no variables the
`deploy` job stops at "Check deployment configuration" (it names what is missing); with the
variables set but Terraform not applied, assuming the role fails. In both cases the images
are still published and nothing is deployed. Fix the cause and re-run the failed job.

Nothing in this change has been applied to AWS or run end to end yet. See
[What has and has not been verified](#what-has-and-has-not-been-verified).

```text
push to main
   |
   v
validate  -- tests, typecheck, build, Docker builds (no AWS access)
   |
   v
publish   -- OIDC role "SitePulseGitHubActionsRole" pushes <sha> images to ECR
   |
   v
deploy    -- OIDC role "<name>-github-deploy" sends ONE approved SSM command
   |
   v
SSM Run Command (document "sitepulse-production-deploy") on the instance, as root:
   /opt/sitepulse/scripts/deploy-production.sh <sha> <region> <ecr-registry>
      pull images by SHA -> migrate database -> start containers -> check health and readiness
```

The deployment script on the host is unchanged. It reads the database URL itself, from
the instance's own IAM role. **GitHub never sees the database URL**, and the deployment
role cannot read it.

## How GitHub authenticates to AWS (OIDC)

There are no AWS access keys anywhere. For each run, GitHub issues a short-lived signed
token (OIDC) that says which repository, branch and workflow it belongs to.
`aws-actions/configure-aws-credentials` exchanges that token for temporary AWS credentials
by calling `sts:AssumeRoleWithWebIdentity` on the deployment role. AWS only agrees if the
token matches the role's **trust policy**:

| Condition | Value |
|---|---|
| Principal | the account's existing GitHub OIDC provider (`token.actions.githubusercontent.com`), looked up by Terraform and never created twice |
| `aud` (audience) | `sts.amazonaws.com` |
| `sub` (subject) | exactly `<repository>:ref:refs/heads/main`, compared with `StringEquals` (no wildcards) |

Consequences: a pull request (its subject ends in `:pull_request`), another branch, a tag, a
fork, or another repository **cannot** assume the role. The credentials last at most one
hour.

This repository uses GitHub's *immutable* subject format, which contains the numeric owner
and repository IDs (`repo:<owner>@<id>/<repo>@<id>`). It stops a deleted-and-recreated
repository with the same name from inheriting access. Get your exact prefix with:

```bash
gh api repos/<owner>/<repo>/actions/oidc/customization/sub
# use the value of "sub_claim_prefix"
```

## What the deployment role is allowed to do

Created by `infra/terraform/github-deploy.tf` as `<project>-<environment>-github-deploy`
(for example `sitepulse-production-github-deploy`). It is separate from the role that
publishes images, which is not changed.

```json
{
  "Statement": [
    { "Sid": "SendOnlyTheSitePulseDeployDocument",
      "Effect": "Allow", "Action": "ssm:SendCommand",
      "Resource": "arn:aws:ssm:<region>:<account>:document/sitepulse-production-deploy" },
    { "Sid": "ToTheSitePulseInstanceOnly",
      "Effect": "Allow", "Action": "ssm:SendCommand",
      "Resource": "arn:aws:ec2:<region>:<account>:instance/<instance-id>" },
    { "Sid": "ReadCommandStatusAndOutput",
      "Effect": "Allow", "Action": "ssm:GetCommandInvocation",
      "Resource": "*" }
  ]
}
```

- `SendCommand` is checked against the document **and** the instance, so the two
  statements together mean: this document, this instance, nothing else.
- **It cannot use `AWS-RunShellScript`.** That document runs any command as root, and IAM
  cannot restrict what the command is. The role could then read the database URL from the
  host. Instead, Terraform creates the document `sitepulse-production-deploy`. It does one
  thing: run the deployment script. SSM rejects any parameter that does not match its
  pattern before anything runs on the host, so nothing can be injected:

  | Parameter | Must match |
  |---|---|
  | `ReleaseSha` | `^[0-9a-f]{40}$` (full commit SHA) |
  | `Region` | `^[a-z]{2}(-[a-z]+)+-[0-9]+$` |
  | `EcrRegistry` | `^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com$` |

- `ssm:GetCommandInvocation` is the one action on `"*"`. AWS does not support
  resource-level permissions for it, so this is the narrowest possible. It is read-only and
  needs a command ID (an unguessable GUID) to return anything.
- It has no permission to cancel commands, describe instances, read parameters or secrets,
  or touch ECR, EC2, RDS or IAM.

## Terraform

Run from `infra/terraform`. The new variable `github_oidc_subject_prefix` is required
(see `terraform.tfvars.example`).

```bash
terraform init
terraform plan
```

**Plan expectations for this change.** While preparing this change, a read-only
`terraform plan` was run against the live account and reported the result below. A plan only
reads AWS and writes nothing. **`terraform apply` has not been run for this change.** The
account can change, so run `terraform plan` yourself before applying:

```text
Plan: 3 to add, 0 to change, 0 to destroy.

  + aws_ssm_document.deploy         (the approved command document)
  + aws_iam_role.github_deploy      (trusts GitHub OIDC, main branch only)
  + aws_iam_role_policy.github_deploy
  (data source, read only) aws_iam_openid_connect_provider.github  -> the existing provider is reused
```

Nothing about the instance, database, networking, security groups, the instance role or the
image-publishing role should change. If the plan shows anything else, stop and find out
why before applying (it means the live account has drifted from the code). If the plan
fails with "no matching IAM OIDC Provider", the account does not have the GitHub provider
yet; create it once (URL `https://token.actions.githubusercontent.com`, audience
`sts.amazonaws.com`).

After `terraform apply`:

```bash
terraform output github_actions_variables
```

## GitHub configuration (repository variables)

Settings > Secrets and variables > Actions > **Variables**. None of these is a secret.

| Variable | Value | Notes |
|---|---|---|
| `AWS_REGION` | the region, for example `ap-south-2` | already exists |
| `AWS_DEPLOY_ROLE_ARN` | output `github_deploy_role_arn` | **new** |
| `SITEPULSE_INSTANCE_ID` | output `ec2_instance_id` | **new** |
| `SITEPULSE_DEPLOY_DOCUMENT` | output `deploy_ssm_document_name` | optional; defaults to `sitepulse-production-deploy` |

With the GitHub CLI (these only set variables; they are not run by the pipeline):

```powershell
gh variable set AWS_DEPLOY_ROLE_ARN   --repo <owner>/<repo> --body "<arn from terraform output>"
gh variable set SITEPULSE_INSTANCE_ID --repo <owner>/<repo> --body "<instance id>"
```

The existing `AWS_ROLE_ARN` secret (the image-publishing role) is unchanged.

**Order matters.** Apply Terraform and set the variables **before** merging this change to
`main` (see [Before you merge](#before-you-merge-to-main)). Otherwise the first deployment
fails at the "Check deployment configuration" step, which names the missing variables.
Images are still published, because that happens first.

Recommended, not done by this repository: protect `main` (require a pull request, block
force-pushes). Whoever can push to `main` can now deploy to production.

## The workflow

`.github/workflows/ecr-publish.yml`, job `deploy`:

- **When:** only after `validate` and `publish` succeed, and only for `main` (push, or a
  manual run on `main`). The deployed commit is `github.sha`, the commit that was just
  published. The images are tagged with that same SHA; `latest` is never deployed.
- **One at a time:** a job-level concurrency group, `sitepulse-production-deploy`, queues
  deployments and never cancels one that is running. The deployment script on the host also
  takes its own lock, so two cannot overlap even if started from elsewhere.
- **Submit and wait:** `scripts/ci/ssm-deploy.sh` sends the SSM command, checks the exit
  code and that a valid command ID came back, then polls until a final status
  (`Success`, `Failed`, `TimedOut`, `Cancelled`). It tolerates a short "command not found
  yet" window (60 s), stops immediately on permission or ID errors, and gives up after 25
  minutes. The job itself is capped at 35 minutes.
- **Output:** the standard output and error of the deployment are printed in the job log
  and the run's **summary** page shows the commit, instance, SSM command ID, status, exit
  code and duration. Any database URL that appears in the output is masked. The remote text
  is untrusted (it includes container logs), so it is wrapped in GitHub's
  `::stop-commands::<random token>` so that a line such as `::add-mask::` or `::error::` in
  it cannot be executed as a workflow command.
- **Failure:** the job fails unless the command's status is `Success`. A timeout does
  **not** cancel the remote deployment, because stopping it halfway through a database
  migration is more dangerous than letting it finish. The error says how to check on it.

## Diagnosing a failed deployment

1. Open the failed run, then the **summary**, then the `deploy` job log. The step "Deploy
   release ..." shows the SSM status, the exit code and, in the "errors (standard error)"
   group, the deployment script's own message.
2. Match the message:

   | What you see | Meaning and fix |
   |---|---|
   | `Deployment is not configured` / missing variable names | Set the repository variables above. |
   | `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The token did not match the trust policy: wrong `github_oidc_subject_prefix`, a run not on `main`, or the wrong role ARN. Compare with `gh api .../oidc/customization/sub`. |
   | `aws ssm send-command failed ... AccessDeniedException` | The role is not allowed to send that document to that instance. The instance ID variable or document name does not match what Terraform created (an instance replacement changes its ARN; re-apply Terraform). |
   | `InvalidInstanceId` / instance not found | The instance is stopped or the SSM agent is not online. Check Systems Manager > Fleet Manager. |
   | `... did not match the pattern` (InvalidParameters) | A document parameter failed validation, which should not happen from the workflow. |
   | `Cannot read the status of SSM command` | Credentials expired or `ssm:GetCommandInvocation` is missing. |
   | `Timed out after 1500 seconds` | The remote deployment is still running or stuck. Check it (below); it was not cancelled. |
   | Status `Failed`, `Another deployment is already running` | The host lock is held; wait and re-run. |
   | Status `Failed`, `Database migration failed` | The application was not rolled out; the previous release is still running. Fix the migration and deploy again. |
   | Status `Failed` after `rollout` | Containers may be a mix of releases. See the host script's diagnostics in the output. |
   | `TimedOut` with detail `DeliveryTimedOut` | The instance did not pick the command up (agent offline). |

3. Look at the command directly (PowerShell, with an identity allowed to read it):

   ```powershell
   aws ssm get-command-invocation --region <region> --command-id <id> --instance-id <instance-id> `
     --query "{Status:Status,Detail:StatusDetails,Code:ResponseCode,Out:StandardOutputContent,Err:StandardErrorContent}"
   ```

4. On the host, through Session Manager (there is no SSH):

   ```bash
   docker ps -a
   docker logs --tail 100 <container>
   ls /opt/sitepulse
   ```

## Triggering a deployment by hand

**From GitHub (recommended).** This validates, publishes and deploys the current `main`:

```powershell
gh workflow run ecr-publish.yml --repo <owner>/<repo> --ref main
```

**Redeploy or roll back to an earlier release.** Open an earlier successful run and use
**Re-run all jobs**. It deploys that run's commit; its images still exist in ECR, tagged
with that SHA. Check first that the database migrations are compatible with the older code:
migrations are not undone.

**Directly with the same script** (Linux, macOS, WSL or AWS CloudShell, with credentials that
may send the document, for example the deployment role or an administrator):

```bash
export AWS_REGION=<region> INSTANCE_ID=<instance-id> RELEASE_SHA=<40-char-sha> \
       ECR_REGISTRY=<account-id>.dkr.ecr.<region>.amazonaws.com
bash scripts/ci/ssm-deploy.sh
```

It behaves exactly like the workflow step, including the timeout, the output and the exit
code. The release images for `RELEASE_SHA` must already be in ECR.

## Testing

The deployment script suite runs in CI on **every pull request** (the "Test production
deployment script" step in `.github/workflows/ci.yml`). It uses a throwaway Debian container
with the repository mounted read-only and a fake AWS CLI, so it needs no AWS credentials and
makes no AWS calls. It checks the submit/poll/report behaviour (success, submission
failures, invalid command IDs, `Failed`, `TimedOut` and `Cancelled`, polling and lookup
timeouts, permission errors, secret masking, log-command injection, input validation) and
that the workflow, the Terraform SSM document and the host scripts still agree with each
other (branch gate, `needs` chain, deployment role, concurrency, exact-SHA deploy, parameter
patterns, script path, no static keys). A step afterwards fails the job if the tests changed
any file in the repository. The Terraform tests run in `terraform-ci.yml`.

```bash
# the submit/poll/report script and the wiring checks, against a fake AWS CLI (offline)
docker run --rm -v "$PWD:/repo:ro" debian:12-slim bash /repo/scripts/tests/run-ssm-deploy-tests.sh

# Terraform (offline, mocked AWS provider): fmt, validate and tests
cd infra/terraform && terraform fmt -check -recursive && terraform init -backend=false \
  && terraform validate && terraform test
```

## What has and has not been verified

**Done (offline or read-only):**

- Terraform formatting, validation and tests (15, with a mocked AWS provider; no AWS access).
- One **read-only `terraform plan`** against the live AWS account. It changed nothing and
  reported 3 to add, 0 to change, 0 to destroy.
- The submit/poll/report script and the cross-file wiring checks, against a **fake** AWS CLI.
- `actionlint` on all workflows, and the existing application tests, type checks and builds.

**Not done. Do not assume any of these works until it has run:**

- **`terraform apply` has not been run for this change.** The deployment role and the SSM
  document do not exist in AWS yet.
- **The new GitHub OIDC authentication has not been tested end to end.** Nothing has assumed
  the deployment role, so the trust policy (including the exact subject format) has only
  been checked against GitHub's published subject settings and the existing publishing
  role, not by a real token exchange.
- **The custom SSM document has not been run against the real EC2 instance.** Its
  parameter validation and the `exec bash ...` step are untested in real SSM.
- **The automated `deploy` job has never run**, so no real production deployment has been
  completed by this workflow. (`deploy-production.sh` itself was used manually before this
  change; this change does not alter it and does not re-verify it.)

The first real run after the steps in [Before you merge](#before-you-merge-to-main) is
therefore the first real test. Watch it, and read its job summary.

## Limitations
- **`main` is not protected** in this repository today. Pushing to `main` deploys to
  production. Add branch protection and, if you want a human approval gate, a GitHub
  Environment (that changes the OIDC subject, so the trust policy must change with it).
- **`ssm:GetCommandInvocation` is on `*`** because AWS offers nothing narrower.
- **No automatic rollback.** A failed deployment is reported, not undone.
- **Output is limited to the last 24,000 characters** by SSM Run Command.
- **Replacing the instance** changes its ARN. Re-apply Terraform and update
  `SITEPULSE_INSTANCE_ID`.
- **A queued run can be replaced by a newer one** (GitHub keeps one running and one pending
  run per concurrency group), so intermediate commits may be skipped. The newest `main`
  always wins.
