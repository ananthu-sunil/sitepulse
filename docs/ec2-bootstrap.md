# EC2 bootstrap

`scripts/bootstrap-ec2.sh` prepares the Amazon Linux 2023 instance created by
`infra/terraform` to run SitePulse with Docker Compose. It is **idempotent**: run
it as often as you like, and a run that has nothing to change changes nothing.

It does **not** pull images, deploy the application, create the database user or
the SSM parameter, or call any AWS API. Those are separate steps (see
[Before you deploy](#before-you-deploy)).

## What it does

| Step | Result |
|---|---|
| Packages | Installs only what is missing: `docker`, `awscli-2`, `curl-minimal`, `util-linux` (for `flock`). Nothing is upgraded. |
| Directories | `/opt/sitepulse`, `/opt/sitepulse/scripts`, `/opt/sitepulse/scripts/lib` (root, 0755); `/etc/sitepulse` (root, 0750); `/var/lib/sitepulse` (root, 0755). Existing contents are never touched. |
| Docker Engine | Writes `/etc/docker/daemon.json` with log rotation (10 MB x 3 files per container) if the file does not exist, then enables and starts `docker.service`. An existing, different `daemon.json` is left alone with a warning. |
| Compose v2 plugin | Installs Docker Compose **v5.8.1** to `/usr/local/lib/docker/cli-plugins/docker-compose`. The download is verified against a SHA-256 pinned in the script; a mismatch is refused. AL2023 has no Compose package. |
| SitePulse files | Installs `compose.prod.yml`, `scripts/deploy-production.sh`, `scripts/restore-database-secret.sh`, `scripts/lib/sitepulse-secret.sh` under `/opt/sitepulse` and the systemd unit under `/etc/systemd/system`. Files are replaced only when their content, mode or owner differ, atomically. |
| Boot recovery | Reloads systemd and **enables** `sitepulse-database-secret.service`. It is not started: the unit stays dormant (`ConditionPathExists=/var/lib/sitepulse/aws-region`) until the first deployment records that file. |

Safety properties:

- Everything is downloaded or copied to a private staging directory and checked
  first: all five files present and non-empty, no CRLF line endings, the three
  shell scripts pass `bash -n`, the unit runs `/opt/sitepulse/scripts/restore-database-secret.sh`.
  If anything fails, **nothing is installed**.
- It takes the same lock as the deployment script (`/var/lock/sitepulse-deploy.lock`)
  and refuses to run while a deployment or secret restore is running.
- It never touches `/etc/sitepulse/production.env`, `/var/lib/sitepulse/*` or
  `/run/sitepulse/*`.
- It never restarts Docker while containers are running; it warns instead.
- No SSH, no key pair, no credentials. It does not read or print any secret.

## Where the files come from

The instance has no SSH, no S3 access and no git credentials, so the bootstrap
downloads the files itself over HTTPS from the **public** GitHub repository at an
exact **40-character commit SHA** (`https://raw.githubusercontent.com/<repo>/<sha>/<path>`).
A commit SHA cannot change, so what you reviewed is what is installed. A branch or
tag name is rejected because it can move.

**Consequence:** the commit must already be pushed to GitHub, and the instance
needs outbound HTTPS to GitHub (the Terraform security group allows port 443).
If the repository is ever made private, use `--source-dir` with a copy you place
on the host yourself.

You can also run the script directly on the instance (Session Manager shell):

```bash
sudo bash bootstrap-ec2.sh --ref <40-char-sha>              # download from GitHub
sudo bash bootstrap-ec2.sh --source-dir /path/to/checkout    # install from a local copy
sudo bash bootstrap-ec2.sh --ref <sha> --repo owner/name    # another fork
```

## Manual prerequisites

1. The Terraform stack is applied and the instance is **Online** in Systems Manager
   (see step 2 below).
2. The commit you want to install is **pushed to GitHub**.
3. Your AWS identity can use Run Command on this instance:
   `ssm:SendCommand` (on the `AWS-RunShellScript` document and the instance),
   `ssm:GetCommandInvocation`, `ssm:ListCommandInvocations` and
   `ssm:DescribeInstanceInformation`.
4. AWS CLI v2 and Git on your machine. The commands below are PowerShell
   (Windows PowerShell 5.1 or PowerShell 7).

## Run the bootstrap through SSM Run Command (PowerShell)

Run from the repository root, on the commit you want installed.

```powershell
# ---- 1. Settings. Set the first two; take them from `terraform output` and your tfvars. ----
$Region     = "<your-region>"
$InstanceId = "<ec2_instance_id>"
$Repo       = "ananthu-sunil/sitepulse"
$Sha        = (git rev-parse HEAD).Trim()     # the commit to install (full 40-character SHA)
$PollSeconds = 5

# ---- 2. Pre-flight: the instance is managed by SSM, and the commit is on GitHub. ----
aws ssm describe-instance-information --region $Region `
  --filters "Key=InstanceIds,Values=$InstanceId" `
  --query "InstanceInformationList[0].[InstanceId,PingStatus,PlatformName,PlatformVersion]" --output text
# Expect:  i-0123456789abcdef0   Online   Amazon Linux   2023

Invoke-WebRequest -UseBasicParsing -Method Head `
  -Uri "https://raw.githubusercontent.com/$Repo/$Sha/scripts/bootstrap-ec2.sh" | Select-Object StatusCode
# Expect:  200. A 404 means the commit is not pushed to GitHub yet.

# ---- 3. The remote script: download the bootstrap at that commit, run it, clean up. ----
$remote = @'
set -eu
f="$(mktemp)"
trap 'rm -f "$f"' EXIT
curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --retry 3 -o "$f" "https://raw.githubusercontent.com/@REPO@/@SHA@/scripts/bootstrap-ec2.sh"
bash "$f" --ref @SHA@ --repo @REPO@
'@
$remote = $remote.Replace('@SHA@', $Sha).Replace('@REPO@', $Repo)

# The parameters go in a JSON file, which avoids PowerShell/CLI quoting problems.
# Write it without a byte-order mark: the AWS CLI rejects one.
$params = @{
  commands         = @($remote -split "`r?`n" | Where-Object { $_ -ne '' })
  executionTimeout = @('900')
}
$paramFile = Join-Path ([System.IO.Path]::GetTempPath()) 'sitepulse-bootstrap-params.json'
[System.IO.File]::WriteAllText($paramFile, ($params | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))

# ---- 4. Send it. ----
$CommandId = aws ssm send-command --region $Region `
  --instance-ids $InstanceId `
  --document-name "AWS-RunShellScript" `
  --comment "SitePulse EC2 bootstrap $($Sha.Substring(0,12))" `
  --parameters "file://$paramFile" `
  --query "Command.CommandId" --output text
"CommandId: $CommandId"
Remove-Item $paramFile

# ---- 5. Wait for it to finish (a first run takes a few minutes). ----
do {
  Start-Sleep -Seconds $PollSeconds
  $Status = aws ssm get-command-invocation --region $Region `
    --command-id $CommandId --instance-id $InstanceId --query "Status" --output text 2>$null
  "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $Status
} while ([string]::IsNullOrEmpty($Status) -or $Status -in @('Pending', 'InProgress', 'Delayed'))

# ---- 6. Results. ----
aws ssm get-command-invocation --region $Region --command-id $CommandId --instance-id $InstanceId `
  --query "{Status:Status,ExitCode:ResponseCode}" --output table
"----- standard output -----"
aws ssm get-command-invocation --region $Region --command-id $CommandId --instance-id $InstanceId `
  --query "StandardOutputContent" --output text
"----- standard error -----"
aws ssm get-command-invocation --region $Region --command-id $CommandId --instance-id $InstanceId `
  --query "StandardErrorContent" --output text
if ($Status -ne 'Success') { throw "Bootstrap did not succeed: $Status" }
```

A successful run ends with a summary like this (the SHA-256 values identify the
installed files):

```text
[bootstrap] docker:  Docker version 25.0.x, build ...
[bootstrap] compose: Docker Compose version v5.8.1
[bootstrap] sha256 <hash>  /opt/sitepulse/compose.prod.yml
...
[bootstrap] Bootstrap complete. Nothing was pulled or deployed.
```

Notes:

- Run Command returns at most the **last 24,000 characters** of output. The
  bootstrap prints well under that. For long outputs, list invocations with
  `aws ssm list-command-invocations --command-id $CommandId --details`.
- To look at an earlier command: `aws ssm list-commands --region $Region --instance-id $InstanceId --max-results 5`.
- Run the same block again at any time. A second run prints `unchanged:` for every
  file and changes nothing.

### Check the host afterwards (read-only)

Use the same pattern with this as the remote script (replace `$remote` and
`$params`, then repeat steps 4 to 6):

```powershell
$remote = @'
docker --version
docker compose version
systemctl is-enabled docker.service sitepulse-database-secret.service
systemctl is-active docker.service
ls -ld /opt/sitepulse /opt/sitepulse/scripts /etc/sitepulse /var/lib/sitepulse
ls -l /opt/sitepulse/compose.prod.yml /opt/sitepulse/scripts /etc/systemd/system/sitepulse-database-secret.service
'@
```

Expected: both units `enabled`, Docker `active`, the five installed files present,
`/etc/sitepulse` mode `drwxr-x---`, scripts mode `-rwxr-xr-x`.

## Before you deploy

The bootstrap leaves the host ready, but the application cannot run until you
complete these steps (they are deliberately **not** automated here):

1. Create the dedicated application database user and the
   `/sitepulse/production/database-url` SSM parameter
   ([Database credentials](../infra/terraform/README.md#database-credentials-required-before-the-first-deployment)).
2. Publish the images to ECR for the commit you want to run (the ECR publish workflow on `main`).
3. Run `/opt/sitepulse/scripts/deploy-production.sh <sha> <region> <ecr-registry>`
   (the next milestone automates this).

The boot-time restore unit becomes active only after the first successful
deployment, because that is when `deploy-production.sh` records the owner and
region under `/var/lib/sitepulse`.

## Troubleshooting

| Message or symptom | Meaning |
|---|---|
| `PingStatus` is `ConnectionLost` or the instance is not listed | The SSM agent cannot reach SSM. Check the instance role has `AmazonSSMManagedInstanceCore` and outbound 443 is open. |
| `Could not download <file> at commit <sha>` | The commit is not on GitHub (404), or the instance cannot reach `raw.githubusercontent.com` over 443. Nothing was installed. |
| `--ref must be a full 40-character lowercase commit SHA` | A branch, tag or short SHA was given. Use `git rev-parse HEAD`. |
| `has Windows (CRLF) line endings` | The files came from a Windows checkout. Use `--ref`, or a Linux checkout. The repository's `.gitattributes` keeps these files LF. |
| `Docker Compose checksum mismatch` | The download did not match the SHA-256 pinned in the script. It was not installed. |
| `A SitePulse deployment or secret restore is running` | Wait for it to finish and run the bootstrap again. |
| `WARNING: ... daemon.json already exists with different content` | Someone changed Docker's config. It was left as is; add the log-rotation settings yourself if you want them. |
| `WARNING: Docker is running containers; restart it ...` | `daemon.json` was just created while containers run. Restart Docker at a convenient time to apply log rotation. |
| Status `Failed`, exit code non-zero | Read the standard error output. The script prints one `ERROR:` line naming the problem. |

## Tests

```bash
# Behaviour, with fake dnf/systemctl/docker/curl/aws (fast, offline)
docker run --rm -v "$PWD:/repo:ro" debian:12-slim bash /repo/scripts/tests/run-bootstrap-tests.sh

# The unmodified script on a real Amazon Linux 2023 image (real dnf, real Compose
# download and checksum, real GitHub download). Needs internet access.
docker run --rm -e MAIN_SHA=<40-char sha on GitHub> -v "$PWD:/repo:ro" \
  amazonlinux:2023 bash /repo/scripts/tests/run-bootstrap-al2023-test.sh

# ShellCheck
docker run --rm -v "$PWD/scripts:/mnt:ro" koalaman/shellcheck:stable -x --severity=style \
  /mnt/bootstrap-ec2.sh /mnt/tests/run-bootstrap-tests.sh /mnt/tests/run-bootstrap-al2023-test.sh
```

Not covered by these tests: a real EC2 instance with systemd, a real reboot, and
Run Command itself. The PowerShell above was exercised against a local fake of the
SSM API, not against AWS.
