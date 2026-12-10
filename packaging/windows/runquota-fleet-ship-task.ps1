# Registers the RunQuota fleet shipper as a Windows scheduled task: the
# Windows counterpart of the systemd timer and the launchd job the Nix
# modules define (docs/database.md, "Shipping to the fleet store").
#
# Run it once, as an administrator, on a host whose runquotad.toml has a
# [fleet] table, after the RunQuota package is installed:
#
#   powershell -ExecutionPolicy Bypass -File runquota-fleet-ship-task.ps1
#   powershell -ExecutionPolicy Bypass -File runquota-fleet-ship-task.ps1 -Remove
#
# The task runs `runquota.exe fleet ship` every 5 minutes with up to a
# minute of random delay, as SYSTEM (the account the runquotad service runs
# as, which may export), at Task Scheduler priority 7: below-normal CPU
# priority, the lowest that still runs on a busy host. It never runs two at
# once, and a run that hangs is stopped after 6 hours (a run sends at most
# 20 batches, each artifact's POST bounded at 5 minutes). Running the
# script again replaces the task; -Remove deletes it.
#
# THE TASK RUNS AS SYSTEM, so it runs the runquota.exe installed beside the
# binary the runquotad service already runs as SYSTEM: never one found on
# the administrator's PATH, where a directory an ordinary user can write
# (a scoop shim, a development build) would hand that user SYSTEM. An
# explicit -RunQuotaExe is the administrator's own choice.
#
# The shipper is not run under a RunQuota lease: background housekeeping
# must not cost builds admission.

param(
  # The runquota CLI. Default: the one beside the runquotad service's
  # binary.
  [string]$RunQuotaExe = "",
  [switch]$Remove
)

$ErrorActionPreference = 'Stop'
$TaskName = 'RunQuota fleet shipper'

if ($Remove) {
  if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output "removed the scheduled task '$TaskName'"
  } else {
    Write-Output "no scheduled task '$TaskName' to remove"
  }
  exit 0
}

if ($RunQuotaExe -eq '') {
  $service = Get-CimInstance Win32_Service -Filter "Name='runquotad'"
  if ($null -eq $service) {
    throw "no runquotad service: install the RunQuota package first, or " +
      "pass -RunQuotaExe"
  }
  # PathName is the service's command line: a quoted or bare executable,
  # then its arguments.
  $daemonExe = if ($service.PathName -match '^\s*"([^"]+)"') { $Matches[1] }
    else { ($service.PathName.Trim() -split '\s+')[0] }
  $RunQuotaExe = Join-Path (Split-Path -Parent $daemonExe) 'runquota.exe'
}
if (-not (Test-Path -LiteralPath $RunQuotaExe -PathType Leaf)) {
  throw "no runquota.exe at $RunQuotaExe"
}

$action = New-ScheduledTaskAction -Execute $RunQuotaExe -Argument 'fleet ship'
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
  -RepetitionInterval (New-TimeSpan -Minutes 5) `
  -RandomDelay (New-TimeSpan -Seconds 60)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' `
  -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -Priority 7 `
  -MultipleInstances IgnoreNew -StartWhenAvailable `
  -ExecutionTimeLimit (New-TimeSpan -Hours 6)

Register-ScheduledTask -TaskName $TaskName -Action $action `
  -Trigger $trigger -Principal $principal -Settings $settings -Force |
  Out-Null
Write-Output "registered the scheduled task '$TaskName' for $RunQuotaExe"
