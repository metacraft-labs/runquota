# Helpers for the Windows legs of runquota's downstream lane
# (scripts/downstream/*-windows.ps1, run by scripts/downstream_lane_windows.ps1
# inside the consumer checkout). Dot-source it.
#
# The legs need three things the Linux legs get from Nix:
#   * a results file to record one `pass <check>` / `fail <check>` line per
#     check (Add-LaneResult);
#   * the consumer's OTHER sources -- the ones its covered code compiles
#     against besides runquota -- at the revisions the consumer pins. On Linux
#     those come from the consumer's flake. Here they are placed beside the
#     consumer, which is the layout its env.ps1 and config.nims resolve, at
#     the revision the consumer's COMMITTED flake.lock locks
#     (Use-ConsumerPinnedSibling): the same revision its Linux shell uses;
#   * the list of modules a leg covers, read from the consumer's tree on every
#     run (Test-ImportsRunquota).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($name in @("RUNQUOTA_DOWNSTREAM_DIR", "RUNQUOTA_DOWNSTREAM_REV",
                    "RUNQUOTA_DOWNSTREAM_RESULTS", "RUNQUOTA_DOWNSTREAM_LOG_DIR",
                    "RUNQUOTA_DOWNSTREAM_WORK")) {
  if (-not [Environment]::GetEnvironmentVariable($name)) {
    throw "$name is not set: run this leg through scripts/downstream_lane_windows.ps1"
  }
}

function Add-LaneResult([ValidateSet("pass", "fail")][string]$Verdict, [string]$Check) {
  Add-Content -LiteralPath $env:RUNQUOTA_DOWNSTREAM_RESULTS -Value "$Verdict $Check"
  Write-Host "$Verdict $Check"
}

# The `locked` record of root input $FlakeInput in the consumer's committed
# flake.lock, or $null when the consumer does not declare that input.
function Get-ConsumerLockedInput([string]$FlakeInput) {
  $text = (& git show HEAD:flake.lock) -join "`n"
  if ($LASTEXITCODE -ne 0) { throw "the consumer has no committed flake.lock" }
  $lock = $text | ConvertFrom-Json
  $rootInputs = $lock.nodes.($lock.root).inputs
  if (-not ($rootInputs.PSObject.Properties.Name -contains $FlakeInput)) { return $null }
  $id = $rootInputs.$FlakeInput
  if ($id -isnot [string]) { throw "the consumer's input '$FlakeInput' follows another input; the lane cannot place it" }
  return $lock.nodes.$id.locked
}

# Place the consumer's pinned source for flake input $FlakeInput beside the
# consumer checkout, as `../<repository name>`, at the locked revision.
# Returns that directory, or $null after recording that this consumer
# revision does not pin $FlakeInput (its covered code then does not need it; if it
# does after all, the compile fails naming the missing file).
#
# A directory the lane placed on an earlier run (it carries the marker below
# in its .git directory) is moved to the pin; a persistent runner keeps the
# workspace's parent directory between runs. Any OTHER existing sibling is
# used only when it is a clean checkout of exactly that revision, and refused
# by name otherwise, because the consumer's env.ps1/config.nims would read it
# whatever revision it holds.
$script:PlacedMarker = "runquota-downstream-placed"
function Use-ConsumerPinnedSibling([string]$FlakeInput) {
  $locked = Get-ConsumerLockedInput $FlakeInput
  if ($null -eq $locked) {
    Write-Host "downstream-lane: the consumer pins no '$FlakeInput' at this revision, so the lane provides none"
    return $null
  }
  if ($locked.type -ne "github" -or -not $locked.rev) {
    throw "the consumer's input '$FlakeInput' is locked as type '$($locked.type)', which the Windows leg cannot place"
  }
  $dir = Join-Path (Split-Path -Parent (Get-Location).Path) $locked.repo
  $placedByLane = Test-Path -LiteralPath (Join-Path $dir ".git/$script:PlacedMarker")
  if ((Test-Path -LiteralPath $dir) -and -not $placedByLane) {
    $head = (& git -C $dir rev-parse HEAD 2>$null)
    $dirty = @(& git -C $dir status --porcelain --untracked-files=no 2>$null)
    if ($head -ne $locked.rev -or $dirty.Count -gt 0) {
      throw "$dir exists and is not a clean checkout of $($locked.rev), the revision the consumer pins as '$FlakeInput'; the consumer would compile it instead. Move it away."
    }
  } else {
    if (-not $placedByLane) {
      & git init --quiet $dir
      if ($LASTEXITCODE -ne 0) { throw "git init $dir failed" }
      Set-Content -LiteralPath (Join-Path $dir ".git/$script:PlacedMarker") -Value "placed by runquota's downstream lane"
    }
    & git -C $dir fetch --quiet --depth 1 "https://github.com/$($locked.owner)/$($locked.repo).git" $locked.rev
    if ($LASTEXITCODE -ne 0) { throw "cannot fetch $($locked.owner)/$($locked.repo) at $($locked.rev)" }
    & git -C $dir checkout --quiet --force FETCH_HEAD
    if ($LASTEXITCODE -ne 0) { throw "cannot check out $($locked.rev) in $dir" }
    & git -C $dir clean --quiet -fdx
    if ($LASTEXITCODE -ne 0) { throw "cannot clean $dir" }
  }
  Add-LaneResult pass "the consumer's '$FlakeInput' is in place at its pin $($locked.owner)/$($locked.repo)@$($locked.rev)"
  return (Resolve-Path -LiteralPath $dir).Path
}

# True when a non-comment import statement of $Path (or a continuation line of
# a bracketed or comma-continued import list) names a runquota module
# (`runquota_*`), or `repro_runquota` with -IncludeReproClient. The same rule
# as the Linux legs' awk.
function Test-ImportsRunquota([string]$Path, [switch]$IncludeReproClient) {
  $module = if ($IncludeReproClient) { '(repro_runquota|runquota_[A-Za-z0-9_]+)' } else { 'runquota_[A-Za-z0-9_]+' }
  $names = "(^|[^A-Za-z0-9_])$module(`$|[^A-Za-z0-9_])"
  $inImport = $false
  foreach ($line in [IO.File]::ReadLines($Path)) {
    if ($line -match '^\s*#') { continue }
    if ($line -match '^\s*(import|from|include|export)\s') { $inImport = $true }
    if ($inImport -and $line -match $names) { return $true }
    if ($inImport -and $line -notmatch '[,\[]\s*$' -and $line -notmatch '^\s*(import|from|include|export)\s*$') {
      $inImport = $false
    }
  }
  return $false
}

# `nim c` one module with the consumer's config.nims, from the consumer root.
# With -Run, also runs the binary. One check either way; the log is kept.
function Invoke-NimCheck([string]$Source, [string]$What, [switch]$Run) {
  $stem = [IO.Path]::GetFileNameWithoutExtension($Source)
  $log = Join-Path $env:RUNQUOTA_DOWNSTREAM_LOG_DIR "$stem.log"
  $out = Join-Path $env:RUNQUOTA_DOWNSTREAM_WORK "bin/$stem.exe"
  $cache = Join-Path $env:RUNQUOTA_DOWNSTREAM_WORK "nimcache/$stem"
  $nimArgs = @("c", "--hints:off", "--nimcache:$cache", "--out:$out")
  if ($Run) { $nimArgs += "-r" }
  $nimArgs += $Source
  & nim @nimArgs *> $log
  $status = $LASTEXITCODE
  if ($status -eq 0) {
    Add-LaneResult pass "$What ($Source)"
  } else {
    Get-Content -LiteralPath $log -Tail 40 | ForEach-Object { [Console]::Error.WriteLine($_) }
    $first = Select-String -LiteralPath $log -Pattern 'Error: ' | Select-Object -First 1
    $reason = if ($first) { $first.Line.Trim() } else { "nim exited $status" }
    Add-LaneResult fail "$What ($Source): $reason (see $stem.log)"
  }
}
