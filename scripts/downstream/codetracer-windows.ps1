# The CodeTracer Windows leg of runquota's downstream lane
# (scripts/downstream_lane_windows.ps1, which runs this in a child pwsh inside
# the codetracer checkout).
#
# What it covers: every CodeTracer source module that imports a runquota
# module (today `runquota_process`: ct test's process launcher, its native
# certificate content id, the viewmodel's project action runner), compiled
# and LINKED natively -- not run. CodeTracer publishes no Windows build, so a
# native compile is what there is to protect, and it is the light variant the
# issue proposes for CodeTracer (CodeTracer's full build does not fit the
# runner). The set is read from the tree on every run; finding none fails.
#
# How, using only CodeTracer's own entry points:
#   1. the sources those modules compile against besides runquota and
#      CodeTracer's own `libs/` submodules are placed beside the checkout at
#      the revisions CodeTracer's committed flake.lock locks: IsoNim (`isonim`)
#      and nim-everywhere (`nim-everywhere`), which the viewmodel reaches. Each
#      is provided only when this CodeTracer revision pins it;
#   2. CodeTracer's `env.ps1` with `WINDOWS_DIY_ONLY=NIM,GCC` provisions only
#      its pinned Nim and gcc (its allowlist knob: the rest of its toolchain
#      is for the debugger, not these modules);
#   3. `nim c` from the CodeTracer root, so CodeTracer's config.nims decides
#      every search path. It reads RUNQUOTA_SRC (set here to the runquota
#      checkout under test) and a `../runquota` sibling, which the driver has
#      refused unless it is that same checkout.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $env:RUNQUOTA_DOWNSTREAM_DIR "scripts/lib/downstream_windows.ps1")

$modules = @(Get-ChildItem -Path "src" -Recurse -Filter "*.nim" -File |
  Where-Object { Test-ImportsRunquota $_.FullName } |
  ForEach-Object { [IO.Path]::GetRelativePath((Get-Location).Path, $_.FullName).Replace('\', '/') } |
  Sort-Object)
if ($modules.Count -eq 0) {
  Add-LaneResult fail "no CodeTracer source under src/ imports a runquota module; the selection is broken"
  exit 1
}
$modules | Set-Content -LiteralPath (Join-Path $env:RUNQUOTA_DOWNSTREAM_LOG_DIR "selected-modules.txt")
Add-LaneResult pass "selected $($modules.Count) CodeTracer modules that import runquota"

foreach ($flakeInput in @("isonim", "nim-everywhere")) {
  Use-ConsumerPinnedSibling $flakeInput | Out-Null
}

$env:WINDOWS_DIY_ONLY = "NIM,GCC"
. (Join-Path (Get-Location).Path "env.ps1")
$env:RUNQUOTA_SRC = $env:RUNQUOTA_DOWNSTREAM_DIR
Add-LaneResult pass "CodeTracer's env.ps1 provisioned its toolchain ($((& nim --version | Select-Object -First 1)))"

foreach ($m in $modules) {
  Invoke-NimCheck -Source $m -What "CodeTracer module compiles and links natively against runquota $env:RUNQUOTA_DOWNSTREAM_REV"
}
exit 0
