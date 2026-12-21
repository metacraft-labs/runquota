# The fleet shipper on Windows, end to end through the installed package:
# the MSI, the runquotad service, the scheduled task the package's own
# script registers, the shipper's curl, and the fleet spool's DACL.
#
# WHAT IS GUARDED, AND THE FAILURE EACH STEP CATCHES.
#
# * The MSI installs `share\runquota\runquota-fleet-ship-task.ps1`. Caught:
#   a payload that does not stage it (the release build's own table check
#   refuses that too).
# * The task script, run with no arguments, registers a SYSTEM task whose
#   action is the runquota.exe beside the runquotad service's binary, never
#   one found on PATH. Caught: the task taking runquota.exe from PATH.
# * One run of the task ships: the hub receives `POST /v1/ingest` with the
#   host's bearer token, `Content-Type: application/zstd` and a zstd frame,
#   and the daemon's cursor is acknowledged with no failure recorded.
#   Caught: a shipper that cannot reach curl, read its settings, compress,
#   or acknowledge on Windows.
# * The fleet spool's DACL is protected (no inheritance from ProgramData)
#   and admits SYSTEM and BUILTIN\Administrators only: no Users, no
#   Everyone. Caught: a spool created under the inherited ProgramData DACL,
#   which grants Users read.
# * `-Remove` deletes the task, and the MSI uninstalls.
#
# THE HUB IS A STUB (tests/windows/fleet_hub_stub.py says why); nothing
# else is: the real MSI, service, Task Scheduler, curl and NTFS.
#
# Run as an administrator on a disposable Windows machine (the CI job runs
# it on a GitHub-hosted VM): it installs a service and a SYSTEM task.
#
# Usage: t_fleet_ship_task.ps1 -Msi <path> -Logs <directory>

param(
  [Parameter(Mandatory = $true)][string]$Msi,
  [Parameter(Mandatory = $true)][string]$Logs
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$StateDir = Join-Path $env:ProgramData 'runquota'
$InstallDir = Join-Path $env:ProgramFiles 'runquota'
$Cli = Join-Path $InstallDir 'bin\runquota.exe'
$TaskScript = Join-Path $InstallDir 'share\runquota\runquota-fleet-ship-task.ps1'
$TaskName = 'RunQuota fleet shipper'
$Spool = Join-Path $StateDir 'observations\fleet-spool'
$Token = 'rqfh_windows_ci_' + [guid]::NewGuid().ToString('N')
New-Item -ItemType Directory -Force $Logs | Out-Null
$HubLog = Join-Path $Logs 'hub-requests.jsonl'
$HubPortFile = Join-Path $Logs 'hub-port'
$script:hub = $null

function Write-Diagnostics {
  Write-Host '--- diagnostics ---'
  try { Get-Service runquotad | Format-List Name, Status, StartType | Out-String | Write-Host } catch { Write-Host "service: $_" }
  try { & $Cli fleet status --json 2>&1 | Write-Host } catch { Write-Host "fleet status: $_" }
  try {
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
    Write-Host "task: last run $($info.LastRunTime), result $($info.LastTaskResult)"
  } catch { Write-Host "task: $_" }
  if (Test-Path $HubLog) { Get-Content $HubLog | Write-Host }
  if (Test-Path $Spool) { (Get-Acl $Spool).Access | Format-Table IdentityReference, FileSystemRights, IsInherited | Out-String | Write-Host }
  try {
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddHours(-2) } -MaxEvents 40 -ErrorAction Stop |
      Where-Object { $_.ProviderName -match 'runquota|MsiInstaller|Service Control' -or $_.Message -match 'runquota' } |
      Format-List TimeCreated, ProviderName, Message | Out-String | Write-Host
  } catch { Write-Host "events: $_" }
}

function Fail([string]$Why) {
  Write-Diagnostics
  throw $Why
}

function Invoke-Checked([string]$What, [scriptblock]$Block) {
  Write-Host "== $What"
  & $Block
}

function Get-FleetStatus {
  # stdout only: a warning on stderr must not make the JSON unreadable.
  $text = & $Cli fleet status --json 2>$null
  if ($LASTEXITCODE -ne 0) { return $null }
  try { return ($text | Out-String | ConvertFrom-Json) } catch { return $null }
}

function Wait-Until([string]$What, [int]$Seconds, [scriptblock]$Condition) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    if (& $Condition) { return }
    Start-Sleep -Milliseconds 500
  }
  Fail "timed out after $Seconds s waiting for: $What"
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'run this as an elevated administrator'
}

try {
  Invoke-Checked 'install the MSI' {
    $log = Join-Path $Logs 'msi-install.log'
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$Msi`"", '/qn', '/l*v', "`"$log`"") -Wait -PassThru
    if ($p.ExitCode -ne 0) { Fail "msiexec /i exited $($p.ExitCode); log $log" }
    foreach ($path in @($Cli, $TaskScript)) {
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Fail "the MSI did not install $path" }
    }
  }

  Invoke-Checked 'start the loopback hub' {
    $script:hub = Start-Process python -ArgumentList @("`"$PSScriptRoot\fleet_hub_stub.py`"", "`"$HubPortFile`"", "`"$HubLog`"") -PassThru -WindowStyle Hidden
    Wait-Until 'the hub to listen' 30 { Test-Path $HubPortFile -PathType Leaf }
  }
  $port = (Get-Content -Raw $HubPortFile).Trim()

  Invoke-Checked 'configure [fleet] and start runquotad' {
    $tokenFile = Join-Path $StateDir 'fleet-token'
    Set-Content -LiteralPath $tokenFile -Value $Token -NoNewline -Encoding ascii
    # The runner's own account consents by its SID, which is how a Windows
    # owner is matched exactly.
    $sid = $identity.User.Value
    $config = Join-Path $StateDir 'runquotad.toml'
    Add-Content -LiteralPath $config -Encoding utf8 -Value @(
      '', '[fleet]',
      "hub = `"http://127.0.0.1:$port`"",
      "token-file = `"$($tokenFile.Replace('\', '/'))`"",
      "share-owners = [`"$sid`"]")
    Copy-Item $config (Join-Path $Logs 'runquotad.toml')
    # The service's environment: this job's administrators may open the
    # daemon's pipe (by default only the service's account and a
    # `runquota` group may). SQLite is the system's winsqlite3, which a
    # service finds in the system directory without being told: a service
    # ignores `RUNQUOTA_SQLITE_LIBRARY` (SEC-1026).
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\runquotad'
    New-ItemProperty -Path $key -Name Environment -PropertyType MultiString -Force -Value @(
      'RUNQUOTA_ENDPOINT_GROUP=Administrators') | Out-Null
    Start-Service runquotad
    Wait-Until 'the daemon to open its store with the journal on' 120 {
      $s = Get-FleetStatus
      $null -ne $s -and $s.configured -and $s.journal_on -and $null -ne $s.store
    }
  }

  Invoke-Checked 'run a leased action, so there is something to ship' {
    & $Cli run --width 1 -- cmd.exe /c exit 0
    if ($LASTEXITCODE -ne 0) { Fail "runquota run exited $LASTEXITCODE" }
    Wait-Until 'the action to be journaled' 60 {
      $s = Get-FleetStatus
      $null -ne $s -and $null -ne $s.store -and $s.store.backlog -gt 0
    }
  }

  # Before registering: the task's own trigger may fire within a minute of
  # it, and a manual start while that run is going is ignored (the task
  # never runs two at once), so the wait below is for any run since now.
  $registeredAt = Get-Date
  Invoke-Checked 'register the task with the packaged script' {
    & $TaskScript
    if (-not $?) { Fail 'the task script failed' }
    $task = Get-ScheduledTask -TaskName $TaskName
    $execute = $task.Actions[0].Execute
    if ($execute -ne $Cli) { Fail "the task runs '$execute', not the installed $Cli" }
    if ($task.Actions[0].Arguments -ne 'fleet ship') { Fail "the task's arguments are '$($task.Actions[0].Arguments)'" }
    if ($task.Principal.UserId -notin @('SYSTEM', 'NT AUTHORITY\SYSTEM')) { Fail "the task runs as '$($task.Principal.UserId)'" }
  }

  Invoke-Checked 'run the task once' {
    Start-ScheduledTask -TaskName $TaskName
    Wait-Until 'a run of the task to finish' 300 {
      $info = Get-ScheduledTaskInfo -TaskName $TaskName
      $task = Get-ScheduledTask -TaskName $TaskName
      # 267009 is "currently running", 267011 "has not yet run".
      $info.LastRunTime -ge $registeredAt.AddSeconds(-1) -and
        $task.State -ne 'Running' -and
        $info.LastTaskResult -notin @(267009, 267011)
    }
    $result = (Get-ScheduledTaskInfo -TaskName $TaskName).LastTaskResult
    if ($result -ne 0) { Fail "the shipper exited $result" }
  }

  Invoke-Checked 'the hub received the artifact' {
    if (-not (Test-Path $HubLog)) { Fail 'the hub received nothing' }
    $posts = @(Get-Content $HubLog | ForEach-Object { $_ | ConvertFrom-Json } |
      Where-Object { $_.method -eq 'POST' -and $_.path -eq '/v1/ingest' })
    if ($posts.Count -lt 1) { Fail 'no POST /v1/ingest reached the hub' }
    foreach ($post in $posts) {
      if ($post.authorization -ne "Bearer $Token") { Fail "a POST carried authorization '$($post.authorization)'" }
      if ($post.content_type -ne 'application/zstd') { Fail "a POST carried content type '$($post.content_type)'" }
      # A zstd frame begins with the magic number 0xFD2FB528, little-endian:
      # https://datatracker.ietf.org/doc/html/rfc8878#section-3.1.1
      if ($post.magic -ne '28b52ffd') { Fail "a POST body is not a zstd frame (it begins $($post.magic))" }
    }
    Write-Host "the hub received $($posts.Count) artifact(s)"
  }

  Invoke-Checked 'the daemon recorded the acknowledgement' {
    $s = Get-FleetStatus
    if ($null -eq $s -or $null -eq $s.store) { Fail 'no fleet status' }
    if ($s.store.acked_seq -le 0) { Fail "nothing was acknowledged (acked_seq $($s.store.acked_seq))" }
    if ($s.store.acked_seq -ne $s.store.last_exported_seq) { Fail "acked $($s.store.acked_seq) but exported $($s.store.last_exported_seq)" }
    if ($s.store.consecutive_failures -ne 0 -or $null -ne $s.store.last_error) {
      Fail "a failure was recorded: $($s.store.last_error)"
    }
  }

  Invoke-Checked 'the fleet spool admits SYSTEM and Administrators only' {
    if (-not (Test-Path -LiteralPath $Spool -PathType Container)) { Fail "no spool at $Spool" }
    $acl = Get-Acl -LiteralPath $Spool
    if (-not $acl.AreAccessRulesProtected) { Fail 'the spool inherits its DACL from ProgramData' }
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $seen = @()
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
      if ($rule.AccessControlType -ne 'Allow') { continue }
      $sid = $rule.IdentityReference
      if ($sid -ne $system -and $sid -ne $admins) { Fail "the spool admits $($sid.Translate([Security.Principal.NTAccount]))" }
      $seen += $sid.Value
    }
    if ('S-1-5-18' -notin $seen) { Fail 'the spool does not admit SYSTEM' }
    $acl.Access | Format-Table IdentityReference, FileSystemRights, IsInherited | Out-String | Write-Host
  }

  Invoke-Checked 'remove the task' {
    & $TaskScript -Remove
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) { Fail 'the task is still registered after -Remove' }
  }

  Invoke-Checked 'uninstall the MSI' {
    Stop-Service runquotad -ErrorAction SilentlyContinue
    $log = Join-Path $Logs 'msi-uninstall.log'
    $p = Start-Process msiexec.exe -ArgumentList @('/x', "`"$Msi`"", '/qn', '/l*v', "`"$log`"") -Wait -PassThru
    if ($p.ExitCode -ne 0) { Fail "msiexec /x exited $($p.ExitCode); log $log" }
  }
  Write-Host 'PASS: the fleet shipper ran from its scheduled task on Windows'
} finally {
  if ($null -ne $script:hub -and -not $script:hub.HasExited) { Stop-Process -Id $script:hub.Id -Force }
}
