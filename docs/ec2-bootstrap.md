# EC2 bootstrap

`scripts/bootstrap-ec2.sh` prepares the Amazon Linux 2023 instance created by
`infra/terraform` to run SitePulse with Docker Compose. It is **idempotent**: run
it as often as you like, and a run that has nothing to change changes nothing.

It does **not** pull images, deploy the application, create the database user or
the SSM parameter, or call any AWS API. Those are separate steps (see
[Before you deploy](#before-you-deploy)).

## What it does

The steps run in the order below. The first row is a **host prerequisite** and
happens before anything from the SitePulse repository is downloaded; every other row
is about SitePulse itself.

| Step | Result |
|---|---|
| Host prerequisites (first) | Installs only the packages that are missing: `docker`, `awscli-2`, `curl-minimal`, `util-linux` (for `flock`). Nothing is upgraded. This happens **before** the deployment files are fetched or checked. |
| Directories | `/opt/sitepulse`, `/opt/sitepulse/scripts`, `/opt/sitepulse/scripts/lib` (root, 0755); `/etc/sitepulse` (root, 0750); `/var/lib/sitepulse` (root, 0755). Existing contents are never touched. |
| Docker Engine | Writes `/etc/docker/daemon.json` with log rotation (10 MB x 3 files per container) if the file does not exist, then enables and starts `docker.service`. An existing, different `daemon.json` is left alone with a warning. |
| Compose v2 plugin | Installs Docker Compose **v5.8.1** to `/usr/local/lib/docker/cli-plugins/docker-compose`. The download is verified against a SHA-256 pinned in the script; a mismatch is refused. AL2023 has no Compose package. |
| SitePulse files | Installs `compose.prod.yml`, `scripts/deploy-production.sh`, `scripts/restore-database-secret.sh`, `scripts/lib/sitepulse-secret.sh` under `/opt/sitepulse` and the systemd unit under `/etc/systemd/system`. Files are replaced only when their content, mode or owner differ, atomically. |
| Boot recovery | Reloads systemd and **enables** `sitepulse-database-secret.service`. It is not started: the unit stays dormant (`ConditionPathExists=/var/lib/sitepulse/aws-region`) until the first deployment records that file. |

Order of operations and what a failure leaves behind:

1. **Host prerequisites.** Missing packages are installed (see the first table row).
2. **Lock.** It takes the same lock as the deployment script
   (`/var/lock/sitepulse-deploy.lock`) and refuses to continue while a deployment or
   secret restore is running.
3. **Stage and validate the SitePulse files.** All five files are downloaded or
   copied to a private staging directory and checked: present and non-empty, no CRLF
   line endings, the three shell scripts pass `bash -n`, the unit runs
   `/opt/sitepulse/scripts/restore-database-secret.sh`.
4. **Install SitePulse and its runtime.** Directories, Docker configuration and
   service, the Compose plugin (checksum-verified), the five files, and the unit.

If step 3 fails, **no SitePulse file, directory, Docker configuration, Compose plugin
or unit is installed**. Packages from step 1 stay installed: they are host
prerequisites, not SitePulse files, and are harmless. If a later step fails (for
example a Compose checksum mismatch), the steps that already finished stay in place;
fix the cause and run the bootstrap again, which continues where it left off.

Other safety properties:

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
$PollSeconds        = 5      # seconds between status checks
$PollTimeoutSeconds = 1200   # stop waiting after this long (the command itself is limited to 900 s)
$LookupGraceSeconds = 60     # SSM can take a moment to know about a new command

# Runs the AWS CLI and returns its exit code and combined output, so each call can be checked.
function Invoke-Aws {
  $saved = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $output = & aws @args 2>&1
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $saved
  }
  [pscustomobject]@{ Code = $code; Text = (($output | ForEach-Object { "$_" }) -join "`n").Trim() }
}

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
$params = @{
  commands         = @($remote -split "`r?`n" | Where-Object { $_ -ne '' })
  executionTimeout = @('900')
}

# ---- 4. Send it. The parameter file is always deleted, and a failed submission stops here. ----
# The parameters go in a JSON file to avoid PowerShell/CLI quoting problems. It is written
# without a byte-order mark, which the AWS CLI rejects.
$paramFile = Join-Path ([System.IO.Path]::GetTempPath()) 'sitepulse-bootstrap-params.json'
try {
  [System.IO.File]::WriteAllText($paramFile, ($params | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
  $send = Invoke-Aws ssm send-command --region $Region `
    --instance-ids $InstanceId `
    --document-name "AWS-RunShellScript" `
    --comment "SitePulse EC2 bootstrap $($Sha.Substring(0,12))" `
    --parameters "file://$paramFile" `
    --query "Command.CommandId" --output text
} finally {
  Remove-Item -LiteralPath $paramFile -Force -ErrorAction SilentlyContinue
}
if ($send.Code -ne 0) {
  throw "aws ssm send-command failed (exit code $($send.Code)): $($send.Text)"
}
$CommandId = $send.Text
if ($CommandId -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') {
  throw "aws ssm send-command did not return a valid CommandId (got '$CommandId'). Check with: aws ssm list-commands --region $Region --instance-id $InstanceId"
}
"CommandId: $CommandId"

# ---- 5. Wait for a final status, but not forever. ----
# A lookup can fail briefly while SSM learns about the new command; that is tolerated for
# $LookupGraceSeconds. Permission or ID errors stop immediately. The whole wait is capped
# at $PollTimeoutSeconds. Success, Failed, TimedOut and Cancelled are final.
$FinalStatuses = @('Success', 'Failed', 'TimedOut', 'Cancelled')
$started   = Get-Date
$deadline  = $started.AddSeconds($PollTimeoutSeconds)
$Status    = ''
$seenOnce  = $false
$lastError = ''
while ($true) {
  $poll = Invoke-Aws ssm get-command-invocation --region $Region `
    --command-id $CommandId --instance-id $InstanceId --query "Status" --output text
  if ($poll.Code -eq 0) {
    $seenOnce = $true
    $Status = $poll.Text
    "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $Status
    if ($FinalStatuses -contains $Status) { break }
  } else {
    $lastError = $poll.Text
    "{0}  status not available yet" -f (Get-Date -Format 'HH:mm:ss')
    if ($lastError -match 'AccessDenied|ExpiredToken|InvalidCommandId|InvalidInstanceId|ValidationException') {
      throw "Cannot read the status of command $CommandId. $lastError"
    }
    if (-not $seenOnce -and ((Get-Date) - $started).TotalSeconds -ge $LookupGraceSeconds) {
      throw "Command $CommandId was not found on $InstanceId within $LookupGraceSeconds seconds. Last error: $lastError"
    }
  }
  if ((Get-Date) -ge $deadline) {
    throw "Timed out after $PollTimeoutSeconds seconds waiting for command $CommandId (last status '$Status'). It may still be running: aws ssm list-command-invocations --region $Region --command-id $CommandId --details"
  }
  Start-Sleep -Seconds $PollSeconds
}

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

What the block guarantees:

- **A failed submission stops immediately.** The exit code of `aws ssm send-command`
  is checked and the returned `CommandId` must be a valid GUID. Otherwise it throws
  with the CLI's own error message, before any waiting starts.
- **The temporary parameter file is always deleted**, including when the CLI fails.
- **Waiting is bounded.** It never polls longer than `$PollTimeoutSeconds` (20
  minutes). A lookup that fails right after sending (SSM has not registered the
  command yet) is tolerated for `$LookupGraceSeconds` (60 seconds); after that, a
  command ID that still cannot be found is reported as an error. Permission errors,
  expired credentials and invalid IDs stop at once.
- **Every final status is handled.** `Success`, `Failed`, `TimedOut` and `Cancelled`
  end the wait. Anything other than `Success` makes the block throw after printing
  the output and error text.

Notes:

- Run Command returns at most the **last 24,000 characters** of output. The
  bootstrap prints well under that. For long outputs, list invocations with
  `aws ssm list-command-invocations --command-id $CommandId --details`.
- To look at an earlier command: `aws ssm list-commands --region $Region --instance-id $InstanceId --max-results 5`.
- Run the same block again at any time. A second run prints `unchanged:` for every
  file and changes nothing.

### Check the host afterwards (read-only)

Use the same block, but in step 3 replace the `$remote` here-string with this one,
then run steps 3 to 6:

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
3. Deploy. This is automated: a push to `main` runs
   `/opt/sitepulse/scripts/deploy-production.sh <sha> <region> <ecr-registry>` on the host
   through SSM ([Automated production deployment](automated-deployment.md)). You can also
   run that script yourself from a Session Manager shell.

The boot-time restore unit becomes active only after the first successful
deployment, because that is when `deploy-production.sh` records the owner and
region under `/var/lib/sitepulse`.

## Troubleshooting

| Message or symptom | Meaning |
|---|---|
| `PingStatus` is `ConnectionLost` or the instance is not listed | The SSM agent cannot reach SSM. Check the instance role has `AmazonSSMManagedInstanceCore` and outbound 443 is open. |
| `Could not download <file> at commit <sha>` | The commit is not on GitHub (404), or the instance cannot reach `raw.githubusercontent.com` over 443. No SitePulse file or directory was installed (host packages from the first step may have been). |
| `--ref must be a full 40-character lowercase commit SHA` | A branch, tag or short SHA was given. Use `git rev-parse HEAD`. |
| `has Windows (CRLF) line endings` | The files came from a Windows checkout. Use `--ref`, or a Linux checkout. The repository's `.gitattributes` keeps these files LF. |
| `Docker Compose checksum mismatch` | The download did not match the SHA-256 pinned in the script. It was not installed. |
| `A SitePulse deployment or secret restore is running` | Wait for it to finish and run the bootstrap again. No SitePulse file was changed. |
| `aws ssm send-command failed (exit code N): ...` | The command was not sent. The message is the AWS CLI's error, usually missing `ssm:SendCommand` permission, wrong region, or an instance ID that is not managed by SSM. |
| `did not return a valid CommandId` | The CLI succeeded but returned no usable ID. Check `aws ssm list-commands --region <region> --instance-id <id>` before retrying. |
| `Cannot read the status of command ...` | Missing `ssm:GetCommandInvocation` permission, expired credentials, or an invalid ID. Fix and look the command up by hand. |
| `Command ... was not found on ... within 60 seconds` | The ID is wrong, or belongs to another instance or region. |
| `Timed out after 1200 seconds waiting for command ...` | The command is still running (or stuck). Look it up with the `list-command-invocations` command in the message. |
| `Bootstrap did not succeed: Failed` / `TimedOut` / `Cancelled` | The command ended unsuccessfully. Read the printed standard error and output. |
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

The PowerShell block above is tested too. The test extracts it from this file and runs
it against a local **fake of the SSM API** (needs Node.js and the AWS CLI), covering a successful run,
a failed `send-command`, an empty `CommandId`, a temporary lookup failure, a
`Failed` and a `TimedOut` command, a lookup that is denied, a command that is never
found, and a polling timeout. Run it in both shells:

```powershell
pwsh -NoProfile -File scripts/tests/ssm/run-ssm-doc-tests.ps1                              # PowerShell 7
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/tests/ssm/run-ssm-doc-tests.ps1   # Windows PowerShell 5.1
```

Not covered by these tests: a real EC2 instance with systemd, a real reboot, and real
AWS Systems Manager. The fake API checks how the PowerShell behaves, not what AWS
returns in every situation.
