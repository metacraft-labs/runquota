# The reprobuild Windows leg of runquota's downstream lane
# (scripts/downstream_lane_windows.ps1, which runs this in a child pwsh inside
# the reprobuild checkout).
#
# What it covers: reprobuild's RunQuota client, `libs/repro_runquota`, which
# the engine links on every platform and which imports runquota_client,
# _codec, _core, _ipc, _process and _protocol (and, on newer reprobuild
# revisions, _cli_support, _daemon and _exec). That client is where the two
# Windows-only runquota defects of 2026-11 surfaced (an unguarded
# `posix.close`, unguarded `std/posix` imports): this leg compiles and links
# it natively with the C compiler reprobuild's Windows environment provides,
# then compiles and runs every test in `libs/repro_runquota/tests/` (none on
# some reprobuild revisions; the client compile is then the leg's coverage).
#
# How, using only reprobuild's own entry points:
#   1. the sources the client compiles against besides runquota are placed
#      beside the checkout at the revisions reprobuild's committed flake.lock
#      locks -- the revisions its Linux dev shell uses: io-mon (`io-mon-src`;
#      the client's command-line description reaches io_mon/cli_description)
#      and nim-cli-spec (`nim-cli-spec-src`), each only when this reprobuild
#      revision pins it. nim-shm-lease is placed at runquota's OWN pin
#      (scripts/provide_shm_lease.ps1, SHM_LEASE_SRC), as reprobuild's Linux
#      shell takes it from `runquota-src.inputs.nim-shm-lease`;
#   2. reprobuild's `env.ps1` provisions its pinned Nim and gcc (the Windows
#      equivalent of its dev shell). It points RUNQUOTA_SRC at a `../runquota`
#      sibling when there is one; the driver has already refused a sibling
#      that is not the checkout under test, and RUNQUOTA_SRC is set to it
#      again afterwards in any case;
#   3. `nim c` from the reprobuild root, so reprobuild's config.nims decides
#      every search path.
#
# What it does not run: the engine build and the rest of reprobuild's suite on
# Windows; reprobuild's own Windows CI owns those, and they need its full
# sibling set. The Linux leg (scripts/downstream/reprobuild.sh) builds the
# engine and runs every reprobuild test that imports runquota.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $env:RUNQUOTA_DOWNSTREAM_DIR "scripts/lib/downstream_windows.ps1")

$client = "libs/repro_runquota/src/repro_runquota.nim"
if (-not (Test-Path -LiteralPath $client)) {
  Add-LaneResult fail "reprobuild has no $client; its RunQuota client moved"
  exit 1
}

foreach ($flakeInput in @("io-mon-src", "nim-cli-spec-src")) {
  Use-ConsumerPinnedSibling $flakeInput | Out-Null
}

Push-Location -LiteralPath $env:RUNQUOTA_DOWNSTREAM_DIR
try {
  & (Join-Path $env:RUNQUOTA_DOWNSTREAM_DIR "scripts/provide_shm_lease.ps1") `
    -Destination (Join-Path $env:RUNQUOTA_DOWNSTREAM_WORK "nim-shm-lease")
} finally {
  Pop-Location
}
$env:SHM_LEASE_SRC = Join-Path $env:RUNQUOTA_DOWNSTREAM_WORK "nim-shm-lease/src"

. (Join-Path (Get-Location).Path "env.ps1")
$env:RUNQUOTA_SRC = $env:RUNQUOTA_DOWNSTREAM_DIR
Add-LaneResult pass "reprobuild's env.ps1 provisioned its toolchain ($((& nim --version | Select-Object -First 1)))"

Invoke-NimCheck -Source $client -What "reprobuild's RunQuota client compiles and links natively against runquota $env:RUNQUOTA_DOWNSTREAM_REV"

$tests = @(Get-ChildItem -Path "libs/repro_runquota/tests" -Filter "t_*.nim" -File -ErrorAction SilentlyContinue | Sort-Object Name)
Write-Host "downstream-lane: $($tests.Count) test(s) in libs/repro_runquota/tests"
foreach ($t in $tests) {
  $rel = "libs/repro_runquota/tests/$($t.Name)"
  Invoke-NimCheck -Source $rel -What "reprobuild client test passes natively" -Run
}
exit 0
