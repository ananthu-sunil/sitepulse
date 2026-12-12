# Tests the PowerShell block in docs/ec2-bootstrap.md against a local FAKE of the AWS
# Systems Manager API (scripts/tests/ssm/fake-ssm.mjs). No AWS account or credentials
# are used. Needs Node.js and the AWS CLI. Works in Windows PowerShell 5.1 and PowerShell 7:
#
#   pwsh -NoProfile -File scripts/tests/ssm/run-ssm-doc-tests.ps1
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/tests/ssm/run-ssm-doc-tests.ps1
#
# The block under test is extracted from the document, so the document cannot drift from
# what is tested. Only the timing settings and the placeholders are replaced.
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less files as ANSI.

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
$repoRoot = (Resolve-Path (Join-Path $here '..\..\..')).Path
$docPath = Join-Path $repoRoot 'docs/ec2-bootstrap.md'
$node = (Get-Command node -ErrorAction Stop).Source
Get-Command aws -ErrorAction Stop | Out-Null

$fence = '```'
$FixedSha = 'a' * 40
$InstanceId = 'i-0123456789abcdef0'
$CommandIdValue = '11111111-2222-3333-4444-555555555555'
$paramFile = Join-Path ([System.IO.Path]::GetTempPath()) 'sitepulse-bootstrap-params.json'

# ---- extract the documented block ------------------------------------------------------
$doc = [System.IO.File]::ReadAllText($docPath).Replace("`r`n", "`n")
$section = $doc.IndexOf('## Run the bootstrap through SSM Run Command')
if ($section -lt 0) { throw 'documentation section not found' }
$open = $doc.IndexOf($fence + 'powershell', $section)
$bodyStart = $doc.IndexOf("`n", $open) + 1
$bodyEnd = $doc.IndexOf("`n" + $fence, $bodyStart)
$block = $doc.Substring($bodyStart, $bodyEnd - $bodyStart + 1)

# Inputs only. The logic under test is untouched.
$block = $block.Replace('"<your-region>"', '"eu-west-1"').Replace('"<ec2_instance_id>"', ('"' + $InstanceId + '"'))
$block = [regex]::Replace($block, '(?m)^\$Sha\s*=.*$', ('$Sha = ''' + $FixedSha + ''''))
$block = [regex]::Replace($block, '(?m)^\$PollSeconds\s*=\s*\d+', '$PollSeconds = 1')
$block = [regex]::Replace($block, '(?m)^\$PollTimeoutSeconds\s*=\s*\d+', '$PollTimeoutSeconds = 6')
$block = [regex]::Replace($block, '(?m)^\$LookupGraceSeconds\s*=\s*\d+', '$LookupGraceSeconds = 3')
# The GitHub reachability check would call the real internet for a fake commit.
$block = [regex]::Replace($block, 'Invoke-WebRequest[\s\S]*?Select-Object StatusCode', 'Write-Output "(github check skipped)"')
foreach ($setting in '$PollSeconds = 1', '$PollTimeoutSeconds = 6', '$LookupGraceSeconds = 3', ('$Sha = ''' + $FixedSha + '''')) {
  if (-not $block.Contains($setting)) { throw "could not apply test setting: $setting" }
}

# ---- run one scenario ---------------------------------------------------------------------
function Invoke-Scenario([string]$Scenario) {
  $log = Join-Path $here ("requests-" + $Scenario + ".jsonl")
  $portFile = Join-Path $here ("port-" + $Scenario + ".txt")
  Remove-Item $portFile, $paramFile -Force -ErrorAction SilentlyContinue

  # Watchdog: if the block under test ever polls forever, kill this test run instead of
  # hanging. The last "==" heading printed shows which scenario hung.
  $watchdog = Start-Job -ScriptBlock { param($TargetPid) Start-Sleep -Seconds 90; Stop-Process -Id $TargetPid -Force } -ArgumentList $PID

  $env:FAKE_SSM_SCENARIO = $Scenario
  $server = Start-Process -FilePath $node -ArgumentList @(('"' + (Join-Path $here 'fake-ssm.mjs') + '"'), ('"' + $log + '"'), ('"' + $portFile + '"')) -PassThru -WindowStyle Hidden
  try {
    for ($i = 0; $i -lt 100 -and -not (Test-Path $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path $portFile)) { throw 'fake SSM server did not start' }
    $port = (Get-Content $portFile).Trim()

    $env:AWS_ENDPOINT_URL = "http://127.0.0.1:$port"
    $env:AWS_ACCESS_KEY_ID = 'AKIAFAKEFAKEFAKEFAKE'
    $env:AWS_SECRET_ACCESS_KEY = 'fakefakefakefakefakefakefakefakefakefake'
    $env:AWS_EC2_METADATA_DISABLED = 'true'
    $env:AWS_SHARED_CREDENTIALS_FILE = Join-Path $here 'no-such-credentials'
    $env:AWS_CONFIG_FILE = Join-Path $here 'no-such-config'
    Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue

    # A throw would discard the output collected so far, so the block runs inside a
    # wrapper that turns a throw into a marker line after everything it printed.
    $marker = '@@THROWN@@'
    $wrapped = "try {`n" + $block + "`n} catch { Write-Output ('" + $marker + "' + `$_.Exception.Message) }"
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $ErrorActionPreference = 'Continue'   # the default in a normal PowerShell session
    $lines = @(& ([scriptblock]::Create($wrapped)) *>&1 | ForEach-Object { "$_" })
    $ErrorActionPreference = 'Stop'
    $clock.Stop()
    $text = $lines -join "`n"
    $thrown = $null
    $at = $text.IndexOf($marker)
    if ($at -ge 0) {
      $thrown = $text.Substring($at + $marker.Length)
      $text = $text.Substring(0, $at)
    }
    $lines = @($text)
  } finally {
    Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
    Stop-Job $watchdog -ErrorAction SilentlyContinue
    Remove-Job $watchdog -Force -ErrorAction SilentlyContinue
  }

  $requests = @()
  if (Test-Path $log) { $requests = @(Get-Content $log | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) }
  $result = [pscustomobject]@{
    Thrown        = $thrown
    Output        = ($lines -join "`n")
    Seconds       = $clock.Elapsed.TotalSeconds
    Sends         = @($requests | Where-Object { $_.target -eq 'SendCommand' }).Count
    Lookups       = @($requests | Where-Object { $_.target -eq 'GetCommandInvocation' }).Count
    SendBody      = ($requests | Where-Object { $_.target -eq 'SendCommand' } | Select-Object -First 1).body
    ParamFileLeft = (Test-Path $paramFile)
  }
  Remove-Item $log, $portFile -Force -ErrorAction SilentlyContinue
  return $result
}

# ---- assertions -------------------------------------------------------------------------------
$script:passed = 0
$script:failed = 0
function Check([string]$Name, [bool]$Condition, [string]$Detail = '') {
  if ($Condition) { Write-Output "PASS  $Name"; $script:passed++ }
  else { Write-Output "FAIL  $Name"; if ($Detail) { Write-Output "      $Detail" }; $script:failed++ }
}
function Show($r) { "thrown=[$($r.Thrown)] seconds=$([math]::Round($r.Seconds,1)) sends=$($r.Sends) lookups=$($r.Lookups)`n--- output ---`n$($r.Output)" }

Write-Output "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

Write-Output '== success (one temporary lookup failure, then InProgress, then Success)'
$r = Invoke-Scenario 'success'
Check 'does not throw' ($null -eq $r.Thrown) (Show $r)
Check 'prints the CommandId' ($r.Output -match [regex]::Escape("CommandId: $CommandIdValue"))
Check 'tolerated the temporary lookup failure' ($r.Output -match 'status not available yet')
Check 'saw InProgress and then Success' (($r.Output -match 'InProgress') -and ($r.Output -match '(?m)^\d\d:\d\d:\d\d\s+Success'))
Check 'prints the command output' ($r.Output -match 'Bootstrap complete. Nothing was pulled or deployed.')
Check 'sent exactly one command' ($r.Sends -eq 1)
Check 'sent to AWS-RunShellScript for the right instance' (($r.SendBody.DocumentName -eq 'AWS-RunShellScript') -and ($r.SendBody.InstanceIds -contains $InstanceId))
Check 'remote script pins the full commit SHA' ((@($r.SendBody.Parameters.commands) -join "`n") -match [regex]::Escape("--ref $FixedSha --repo ananthu-sunil/sitepulse"))
Check 'execution timeout is 900 seconds' (@($r.SendBody.Parameters.executionTimeout) -contains '900')
Check 'temporary parameter file deleted' (-not $r.ParamFileLeft)

Write-Output '== send-command API failure'
$r = Invoke-Scenario 'send-fails'
Check 'throws a clear error immediately' (($r.Thrown -match 'aws ssm send-command failed') -and ($r.Thrown -match 'AccessDenied')) (Show $r)
Check 'does not start polling' ($r.Lookups -eq 0)
Check 'does not print a CommandId' ($r.Output -notmatch 'CommandId:')
Check 'temporary parameter file deleted even though the CLI failed' (-not $r.ParamFileLeft)

Write-Output '== empty CommandId'
$r = Invoke-Scenario 'empty-id'
Check 'throws: no valid CommandId' (($r.Thrown -match 'did not return a valid CommandId') -and ($r.Thrown -match "'None'")) (Show $r)
Check 'does not start polling' ($r.Lookups -eq 0)
Check 'temporary parameter file deleted' (-not $r.ParamFileLeft)

Write-Output '== temporary invocation lookup failure, then terminal Failed'
$r = Invoke-Scenario 'failed'
Check 'throws: did not succeed: Failed' ($r.Thrown -eq 'Bootstrap did not succeed: Failed') (Show $r)
Check 'tolerated the temporary lookup failure first' ($r.Output -match 'status not available yet')
Check 'printed the error text before throwing' ($r.Output -match 'simulated failure')
Check 'temporary parameter file deleted' (-not $r.ParamFileLeft)

Write-Output '== terminal TimedOut'
$r = Invoke-Scenario 'timedout'
Check 'throws: did not succeed: TimedOut' ($r.Thrown -eq 'Bootstrap did not succeed: TimedOut') (Show $r)

Write-Output '== polling deadline (command stays InProgress)'
$r = Invoke-Scenario 'stuck'
Check 'throws a timeout error naming the command' (($r.Thrown -match 'Timed out after 6 seconds') -and ($r.Thrown -match [regex]::Escape($CommandIdValue))) (Show $r)
Check 'tells the user how to look the command up' ($r.Thrown -match 'list-command-invocations')
Check 'reports the last status' ($r.Thrown -match "last status 'InProgress'")
Check 'is bounded (stopped within 15 seconds)' ($r.Seconds -lt 15) (Show $r)
Check 'polled more than once before giving up' ($r.Lookups -ge 3)

Write-Output '== command never found (invalid or inaccessible ID)'
$r = Invoke-Scenario 'never-found'
Check 'throws: not found within the grace period' (($r.Thrown -match 'was not found on') -and ($r.Thrown -match 'within 3 seconds') -and ($r.Thrown -match 'InvocationDoesNotExist')) (Show $r)
Check 'does not poll until the overall deadline' ($r.Seconds -lt 12) (Show $r)

Write-Output '== lookup denied (no permission)'
$r = Invoke-Scenario 'lookup-denied'
Check 'throws immediately with the AWS error' (($r.Thrown -match 'Cannot read the status of command') -and ($r.Thrown -match 'AccessDenied')) (Show $r)
Check 'stops after the first lookup' ($r.Lookups -eq 1)

Write-Output ''
Write-Output "RESULT: pass=$($script:passed) fail=$($script:failed)  (PowerShell $($PSVersionTable.PSVersion))"
if ($script:failed -gt 0) { exit 1 }
exit 0
