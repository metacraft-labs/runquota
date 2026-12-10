# runquota's downstream lane, Windows leg: build and test one consumer of
# runquota against THIS runquota revision, without Nix.
#
#   pwsh -File scripts/downstream_lane_windows.ps1 -Consumer <name>
#        [-ConsumerDir DIR] [-RunquotaDir DIR] [-ConsumersFile FILE] [-LogDir DIR]
#
# WHY A WINDOWS LEG. Two Windows-only compile errors in runquota (an unguarded
# `posix.close` in runquota_ipc, 16184d1; unguarded `std/posix` and
# `shm_lease/*` imports in runquota_stats_table's publisher, fee60f4) reached
# `dev` and were found by a consumer's Windows build, not by runquota. The
# Linux lane (scripts/downstream_lane.sh) cannot see that class of defect.
#
# No consumer flake declares a Windows system, so there is nothing to relock.
# The leg resolves sources the way the consumers' own Windows environments
# (their `env.ps1`) do: from environment variables and sibling checkouts
# beside the consumer. This driver
#
#   1. reads the consumer's row from `.github/downstream-consumers` (the sixth
#      field is the Windows leg);
#   2. refuses unless the runquota checkout and the consumer checkout carry no
#      uncommitted change to a tracked file;
#   3. refuses when a `../runquota` sibling of the consumer exists and is not
#      the runquota checkout under test: both consumers' env.ps1/config.nims
#      read that sibling, and it would silently shadow the revision under test;
#   4. runs the leg in a child `pwsh` inside the consumer checkout, with
#      RUNQUOTA_SRC naming the runquota checkout. The leg dot-sources the
#      consumer's own env.ps1 and compiles the consumer's own sources with the
#      consumer's own config.nims; sources the covered code needs besides
#      runquota are placed beside the consumer at the revision the consumer's
#      committed flake.lock locks (scripts/lib/downstream_windows.ps1);
#   5. prints `TEST-COUNTS: executed=N passed=N failed=N skipped=0` and exits
#      non-zero on any failure. There is no skip.
#
# Legs get, in the environment, the same variables as the Linux legs:
#   RUNQUOTA_DOWNSTREAM_DIR / _REV / _RESULTS / _LOG_DIR
#
# The rule both drivers implement: docs/ci.md, "The downstream lane".
param(
  [Parameter(Mandatory = $true)][string]$Consumer,
  [string]$ConsumerDir = "",
  [string]$RunquotaDir = "",
  [string]$ConsumersFile = "",
  [string]$LogDir = ""
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$laneRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $RunquotaDir) { $RunquotaDir = $laneRoot }
if (-not $ConsumersFile) { $ConsumersFile = Join-Path $laneRoot ".github/downstream-consumers" }

function Stop-Lane([string]$Message) {
  [Console]::Error.WriteLine("downstream-lane: $Message")
  exit 1
}

foreach ($tool in @("git", "pwsh")) {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Stop-Lane "'$tool' is not on PATH" }
}

# --- the consumer's row -------------------------------------------------------
if (-not (Test-Path -LiteralPath $ConsumersFile -PathType Leaf)) { Stop-Lane "no consumer table at $ConsumersFile" }
$row = $null
foreach ($raw in Get-Content -LiteralPath $ConsumersFile) {
  $line = $raw.Trim()
  if ($line -eq "" -or $line.StartsWith("#")) { continue }
  $f = @($line -split '\s+')
  if ($f[0] -ne $Consumer) { continue }
  if ($f.Count -ne 6) { Stop-Lane "malformed row for '$Consumer' in $ConsumersFile (want 6 fields)" }
  $row = $f
}
if (-not $row) { Stop-Lane "'$Consumer' is not a consumer declared in $ConsumersFile" }
$repository = $row[1]; $ref = $row[2]; $leg = $row[5]
if (-not [IO.Path]::IsPathRooted($leg)) { $leg = Join-Path $laneRoot $leg }
if (-not (Test-Path -LiteralPath $leg -PathType Leaf)) { Stop-Lane "the Windows leg for '$Consumer' ($leg) does not exist" }

# --- the checkouts ------------------------------------------------------------
if (-not (Test-Path -LiteralPath (Join-Path $RunquotaDir "runquota.nimble"))) {
  Stop-Lane "$RunquotaDir is not a runquota checkout (no runquota.nimble)"
}
$RunquotaDir = (Resolve-Path -LiteralPath $RunquotaDir).Path
if (-not $ConsumerDir) { $ConsumerDir = Join-Path (Split-Path -Parent $RunquotaDir) $Consumer }
$isCheckout = $false
if (Test-Path -LiteralPath $ConsumerDir -PathType Container) {
  & git -C $ConsumerDir rev-parse --show-toplevel *> $null
  $isCheckout = ($LASTEXITCODE -eq 0)
}
if (-not $isCheckout) {
  Stop-Lane "no $Consumer checkout at $ConsumerDir. Clone it first:`n  git clone --branch $ref https://github.com/$repository.git $ConsumerDir"
}
$ConsumerDir = (Resolve-Path -LiteralPath $ConsumerDir).Path

foreach ($pair in @(@("runquota", $RunquotaDir), @($Consumer, $ConsumerDir))) {
  $dirty = @(& git -C $pair[1] status --porcelain --untracked-files=no)
  if ($LASTEXITCODE -ne 0) { Stop-Lane "git status failed in $($pair[1])" }
  if ($dirty.Count -gt 0) {
    $dirty | ForEach-Object { [Console]::Error.WriteLine($_) }
    Stop-Lane "the $($pair[0]) checkout $($pair[1]) has uncommitted changes. The lane tests a committed revision; commit them first."
  }
}

# A `../runquota` sibling of the consumer that is not the checkout under test
# would be read instead of it (reprobuild's env.ps1 points RUNQUOTA_SRC at it;
# CodeTracer's config.nims adds it to the search path after RUNQUOTA_SRC, and
# Nim searches the later path first).
$sibling = Join-Path (Split-Path -Parent $ConsumerDir) "runquota"
if (Test-Path -LiteralPath $sibling) {
  $siblingFull = (Resolve-Path -LiteralPath $sibling).Path.TrimEnd('\', '/')
  if ($siblingFull -ne $RunquotaDir.TrimEnd('\', '/')) {
    Stop-Lane "$sibling exists beside the $Consumer checkout and is not the runquota checkout under test ($RunquotaDir); $Consumer would compile it instead. Move it away or run the lane from it."
  }
}

$rev = (& git -C $RunquotaDir rev-parse HEAD).Trim()
$consumerRev = (& git -C $ConsumerDir rev-parse HEAD).Trim()
Write-Host "downstream-lane: runquota $rev ($RunquotaDir)"
Write-Host "downstream-lane: $Consumer $repository@$consumerRev (tested ref: $ref; Windows leg)"

$work = Join-Path ([IO.Path]::GetTempPath()) ("runquota-downstream-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$results = Join-Path $work "results"
Set-Content -LiteralPath $results -Value $null
if (-not $LogDir) { $LogDir = Join-Path $RunquotaDir "build/downstream/$Consumer-windows" }
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogDir = (Resolve-Path -LiteralPath $LogDir).Path

$legStatus = 0
try {
  $env:RUNQUOTA_DOWNSTREAM_DIR = $RunquotaDir
  $env:RUNQUOTA_DOWNSTREAM_REV = $rev
  $env:RUNQUOTA_DOWNSTREAM_RESULTS = $results
  $env:RUNQUOTA_DOWNSTREAM_LOG_DIR = $LogDir
  $env:RUNQUOTA_DOWNSTREAM_WORK = $work
  Push-Location -LiteralPath $ConsumerDir
  try {
    & pwsh -NoProfile -NonInteractive -File $leg
    $legStatus = $LASTEXITCODE
  } finally {
    Pop-Location
  }
} catch {
  [Console]::Error.WriteLine($_)
  $legStatus = 1
} finally {
  $lines = @(Get-Content -LiteralPath $results | Where-Object { $_ })
  if ($legStatus -ne 0) {
    $lines += "fail the $Consumer Windows leg exited $legStatus"
  } elseif (@($lines | Where-Object { $_ -match '^(pass|fail) ' }).Count -eq 0) {
    $lines += "fail the $Consumer Windows leg recorded no check"
  }
  $passed = @($lines | Where-Object { $_ -match '^pass ' }).Count
  $failed = @($lines | Where-Object { $_ -match '^fail ' }).Count
  Write-Host "downstream-lane: checks for $Consumer (Windows) against runquota ${rev}:"
  $lines | ForEach-Object { Write-Host "  $_" }
  Write-Host "TEST-COUNTS: executed=$($passed + $failed) passed=$passed failed=$failed skipped=0"
  Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
}
if ($failed -gt 0) { exit 1 }
exit 0
