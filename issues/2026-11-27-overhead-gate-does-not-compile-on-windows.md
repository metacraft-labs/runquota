# The overhead gate does not compile on Windows at all, so no `--switch` verdict can be measured there yet

| Field | Value |
| --- | --- |
| Status | Resolved. The gate builds and runs real, full-precision verdicts on Windows: `synthetic`, `run-64` plain, `run-64 --switch=memory-cap`. (The Status line above previously said "run-64, plain and --switch=memory-cap, both" before part 5 below -- the plain case was not actually ported yet at that point; corrected.) `--switch=cgroups` now refuses cleanly on Windows instead of silently measuring nothing. `reprobuild-64` is separately blocked on needing `nix`/a built `reprobuild` engine, unrelated to any Windows gap in this file, and stays open. Several Windows defects found along the way are fixed (parts 3, 4, 5 below). What the Windows memory-cap verdict itself found -- a confirmed overhead-budget fail, not a gate defect -- is tracked separately: `issues/2026-11-27-windows-memory-cap-exceeds-the-cpu-overhead-budget-on-run-64.md` |
| Observed in | `runquota` @ `7c98da54` (`agents` tip); Nim 2.2.8 + WinLibs gcc 16.1.0, a Windows 11 x86_64 workstation |
| Area | `benchmarks/lib/runquota_overhead_gate.nim`; `benchmarks/lib/runquota_overhead_gate/process_cost.nim` |
| Expectation | RunQuota's memory-cap overhead rule directs each new enforcement mechanism to be judged with this gate, naming a Windows arm (`--switch memory-cap`) explicitly, "each on its own platform, by its driver." |

## Observed

`nim check` on `runquota_overhead_gate.nim` passes on Windows (the module's
unconditional `import std/posix` type-checks fine there -- `std/posix`
degrades to an effectively empty module off POSIX rather than refusing to
compile). A real `nim c` build does not:

```
.nimcache\...\@mrunquota_overhead_gate.nim.c:12:10: fatal error: sys/wait.h: No such file or directory
.nimcache\...\@mrunquota_overhead_gate@sprocess_cost.nim.c:12:10: fatal error: sys/resource.h: No such file or directory
```

`process_cost.nim` is the direct cause: it imports `wait4(2)` from
`<sys/wait.h>` and `Rusage` from `<sys/resource.h>` unconditionally, with no
`when defined(windows)` branch at all (confirmed: the whole file has no
Windows-specific code; its only `when defined(linux)` guards are narrower,
inside the POSIX-only body). Nothing stands between a Windows build of the
gate and that header, so the C codegen simply fails every time, before any
case or switch runs.

The module doc comment is accurate but easy to read past: "Linux is the
platform this has run on. The macOS code paths compile but have not been
run." Windows is not mentioned because there is no Windows code path to
mention -- it is not a matter of the gate being unverified on Windows, it
does not exist there yet.

## Why this matters now

RunQuota's memory-cap overhead rule names this gate, with a Windows arm
of `--switch memory-cap`, as the way to judge whether the Windows memory-cap
mechanism (`PROC_THREAD_ATTRIBUTE_JOB_LIST` job creation, the hard and
notification limits, the watcher thread) costs anything measurable. That
judgment cannot be produced until `runquota_overhead_gate` -- and at least
`process_cost.nim`'s child-cost reading -- gets a Windows implementation
(a `GetProcessTimes` / Job Object accounting equivalent of `wait4`'s
`Rusage`, mirroring the pattern `runquota_process.nim`'s own Windows arm
already uses for its accounting).

## Suggested direction

Port `process_cost.nim`'s child-cost reading to Windows first (its own
focused task, narrower than the whole gate); then confirm the rest of
`runquota_overhead_gate.nim` and its `--case` arms (`synthetic` at least,
which needs no cgroup root or CLI binary) build and run on Windows before
adding a `memory-cap` switch arm there. Until this lands, a Windows
verdict for any enforcement mechanism can only come from an ad hoc,
non-statistical timing comparison outside the gate -- not the same
guarantee the gate's confidence-interval methodology gives the Linux and
(once run) macOS verdicts.

## Progress, 2026-11-27 (the Windows memory-cap work)

`process_cost.nim` itself now builds and runs on Windows (`runquota`
agents `2f00d634`): `spawnChild`/`runMeasured` place the measured child in
a fresh, limitless Job Object at creation
(`PROC_THREAD_ATTRIBUTE_JOB_LIST`, the same mechanism the production
launcher uses) and read `TotalUserTime`/`TotalKernelTime` from it --
Windows has no `wait4`-style aggregation of a reaped child's own
descendants, so without the job a grandchild's CPU would be invisible to
`cpuSeconds` exactly the way the module header already warns a daemon's
reaped `sqlite3` child would be if `/proc` weren't read. `processCpuSeconds`
(for the daemon's own pid) and `loadAverage` get Windows arms too (the
latter returns `""`: Windows has no load-average concept). Verified
against a real grandchild-forking workload (a direct child that only
waits on a burning grandchild): `cpuSeconds` reads the full burn, not
~0, with a control (no job at all) that would show the gap if the job
accounting weren't wired correctly.

**Found and fixed along the way**, in both this file and
`runquota_process.nim`'s own `buildWindowsEnvBlock`: an environment block
built from zero entries is a single-NUL block, which `CreateProcessW`
refuses with `ERROR_INVALID_PARAMETER` -- it needs a double-NUL to mean
"zero variables," and with no entry there is nothing to borrow the second
null from. This is reachable in production (`CommandSpec(inheritEnv:
false)` with no declared `env`), had no test coverage (every existing
isolated-environment test happened to declare at least one variable), and
is now fixed and covered by a regression test with its own falsifying
mutation.

## Progress, 2026-11-27 (the Windows memory-cap work), part 2 -- the main gate file now builds and runs

`runquota_overhead_gate.nim`'s own unconditional `import std/posix` was
the next blocker: on Windows it falls back to `posix_other`, which still
declares `Pid` and a long list of POSIX procs with `importc`/`header`
pragmas naming headers Windows does not have, and that `Pid` is now
ambiguous against `process_cost.Pid`. Importing `std/posix` only under
`when defined(posix)` fixes the ambiguity (Windows gets `process_cost.Pid`
alone). `stopDaemon`/`startDaemon`'s direct `kill`/`waitpid` calls are
replaced with a small cross-platform surface
(`daemonTerminate`/`daemonKillNow`/`daemonTryReap`/`daemonReapBlocking`,
`process_cost.nim`) instead -- Windows's versions reopen the process by
pid for `TerminateProcess`/`GetExitCodeProcess`/`WaitForSingleObject`
rather than keeping a creation-time handle alive, since the daemon is
meant to outlive the call that started it. `gateCgroupRoot` and
`migrationProbe` are cgroup v2 / Linux-only by nature (their only callers
already refuse off Linux), gated behind `when defined(linux)` with a
defensive raise on the unreached arm instead of failing the whole file's
C codegen.

**Verified end to end**: built the real `runquota`/`runquotad` binaries
from source on Windows (`nim c --threads:on`, no changes needed to either
app), then ran `runquota_overhead_gate.exe --case=synthetic` to
completion -- real measurement, real statistics, real JSON report,
correctly `INCONCLUSIVE` at a deliberately short burn/round count (too
little signal for the required precision, which is the gate's own
correct answer, not a failure).

**Still open (narrowed)**: `reprobuild-64`'s driver script
(`run64Script`/`memoryCapProbeScript`'s POSIX-only use there) would need a
Windows-shell equivalent for that case specifically, independent of the
memory-cap switch, and remains unattempted. `--switch=memory-cap` on
`run-64` is no longer Linux-only -- see below.

## Progress, 2026-11-27 (the Windows memory-cap work), part 3 -- the Windows
`--switch=memory-cap` arm on `run-64`, running end to end

`run64CaseWindowsMemoryCap` (`runquota_overhead_gate.nim`) is the Windows
sibling of the Linux cgroup-stage arm, written separately rather than
forced into the same function: the mechanism has no stages (the spec's
own words, § "The overhead rule": "job creation for every tree, and the
limit," one comparison, not several), so only the plain `memory-cap`
switch is accepted there (`:STAGE` is refused with a clear reason, since
a stage names a cgroup placement step that does not exist on Windows).

- **The config check** (`probeMemoryCapLevelWindows` /
  `winMemoryCapProbeLevel`), the Windows analogue of
  `probeMemoryCapLevel` reading `/proc/self/cgroup` and `memory.max`:
  each arm's own job's `JOB_OBJECT_LIMIT_JOB_MEMORY` state, read back by a
  new `--win-memcap-probe` worker mode (this binary, cargo-style, like
  the existing `--synthetic-child=N`) that calls a new exported
  `runquota_process.readOwnJobMemoryCapLimit()`. That proc passes a NULL
  job handle to `QueryInformationJobObject`, which Microsoft Learn
  documents as "the calling process's job is used" -- verified against
  the live docs page before relying on it, per this driver's mandate to
  check the Windows survey against Microsoft's own documentation.
  Falsifying mutation: forcing both arms' env to carry no cap turns the
  existing `memoryCapConfigProblem` refusal red with "its launches apply
  no cap, so the comparison would be vacuous" (reused unchanged from the
  Linux path -- it takes an observed level, not a cgroup-specific
  input), confirmed, then reverted.
- **The 64 actions** run as this binary's own new `--run64-spin` worker
  (cargo-style again), launched by `runquota run` and joined without a
  POSIX shell: `run64Script`'s shell `&`/`wait` fan-out has no portable
  Windows equivalent, and depending on one being on PATH is not
  guaranteed on a Windows dev or CI box. The new exported
  `process_cost.runMeasuredFanOut` starts every action's `runquota run`
  concurrently (`spawnChildInJob`, no wait between them) and joins all of
  them with one `WaitForMultipleObjects` call --
  `MAXIMUM_WAIT_OBJECTS` (64) happens to equal `run64ActionCount` exactly,
  so no batching is needed. Falsifying mutation: making the spin worker
  write `turns - 1` instead of `turns` turns the existing "ran out of
  N actions" check red (the Linux path's own check, reused unchanged),
  confirmed, then reverted.

**Two defects found and fixed along the way, both pre-existing in this
driver's own earlier landing (`cd14b30e`), neither specific to the new
arm**:

1. `process_cost.spawnChildInJob` called `SetInformationJobObject` with
   info class 9 (`JobObjectExtendedLimitInformation`) but a buffer sized
   for class 2's shorter `JOBOBJECT_BASIC_LIMIT_INFORMATION` shape
   (`JobBasicLimitW`) -- undersized for what class 9 actually expects
   (verified against Microsoft Learn's struct layout), so the call almost
   certainly failed silently (its return value was discarded) and
   `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` was never really applied to any of
   this module's measured children. Fixed by adding the correctly-shaped
   `JobExtendedLimitW` (mirroring `runquota_process.nim`'s own, already
   correct, struct) and using it for that call.
2. Fixing (1) uncovered a second, previously-masked bug: `spawnChild`
   (used only for the gate's own long-lived daemon) closes the job handle
   immediately after spawning, on purpose, because the daemon must
   outlive that call -- but now that `KILL_ON_JOB_CLOSE` actually takes
   effect, closing the only handle to a job carrying that limit kills
   everything in it, i.e. the daemon, the instant `spawnChild` returns.
   Observed directly: `runquotad` exited during start-up with an empty
   log, every time. Fixed by giving `spawnChildInJob` a `killOnClose`
   parameter (default true, for `runMeasured`'s short-lived children,
   which do want the safety net) and having `spawnChild` pass `false`.
3. (Not a regression, but blocked every daemon start before (1) and (2)
   were even reachable.) `startDaemon`/`daemonEnv`/`runEnv`/
   `reprobuildEnv` unconditionally set `RUNQUOTA_ENDPOINT_SCOPE=private`
   and a filesystem socket path -- `runquota_ipc` refuses private scope on
   Windows ("private RunQuota endpoints require POSIX"; the transport
   there is a named pipe under the default `host` scope,
   `tests/support/windows_daemon_fixture.nim` already establishes the
   pattern). Fixed by making all four Windows-conditional: a named pipe
   name unique per arm (`startDaemon`) and no explicit scope (the default
   `host` scope, isolated by the pipe name alone, same effect `private`
   gives on POSIX).
4. A smaller fourth: `main`'s scratch cleanup (`removeDir(scratch)` after
   `gateCase.stop()`) could race a just-terminated `runquotad.exe` still
   releasing its log file handle on Windows, turning a correctly-reported
   error (or a correct pass) into an unhandled `OSError` instead of a
   clean exit. Fixed with the same bounded wait-and-retry
   `removeGateCgroups` already uses for cgroup v2's own "not empty yet"
   lag, and confirmed to stop crashing under the same mutation that
   surfaced it.

**Verified end to end** against real `runquota.exe`/`runquotad.exe` built
from source: `--case=run-64 --switch=memory-cap` runs both arms, the
config check reports `off: has_limit=0` / `on: has_limit=1,
limit_bytes=1073741824` (`GateMemoryCapBytes`, 1 GiB), and the gate
produces real wall/CPU intervals narrowing round over round (a short
4-round smoke run: wall 5.9% ±16.6, cpu 3.6% ±25.5 -- correctly
`INCONCLUSIVE`, too few rounds for the required precision, not a failure).

**A fifth defect, found by the first full-precision run itself** (default
rounds, 200 reached, 1342 s): the CPU side went to individual samples near
1,844,674,406,945 seconds (~58.5 years) partway through round 78, then to
`nan` by round 180 (one such outlier's squared deviation dominates a naive
variance calculation; the statistics module is not at fault for not
surviving an impossible input). Traced to `process_cost.fileTimeToSeconds`:
`std/winlean.DWORD` is `int32`, not `uint32` (a Nim-specific quirk --
confirmed by reading `winlean.nim` itself, whose OWN internal
FILETIME-to-`int64` helper avoids exactly this with a `cast[uint32]`,
line 349 of that file, which this code did not use), so a plain `uint64(x)`
on `dwLowDateTime` or `dwHighDateTime` sign-extends the moment that word's
top bit is set -- `dwLowDateTime` alone passes 2^31 ticks at 214.7 s of
accumulated CPU, well within reach of a long-lived benchmark daemon
queried every round for ~22 minutes (round 78 lines up: ~80 rounds x
~2.5 s of daemon CPU per round ~= 200 s). Reproduced in isolation with a
crafted `FILETIME` (`dwLowDateTime` with its top bit set, `dwHighDateTime`
0): the old code reported 1,844,674,407,177.65 s -- the same magnitude as
the live corruption -- the fixed one 236.20 s, matching the ticks given
(236.48 s) to rounding. Fixed with `cast[uint32]` on each word before
widening, mirroring `winlean`'s own pattern; this helper is only used by
this benchmark tool (`runquota_process.nim`'s own job-based CPU accounting
never goes through `FILETIME`, so production launches were never affected).
A second full-precision run with the fix is in progress; its verdict will
be recorded with the memory-cap overhead verdicts.

## Progress, 2026-11-28 (rq-win-tests), part 5 -- the plain and cgroups/qos cases of `run-64` now have a Windows form

Part 2's "still open (narrowed)" note above was read too broadly: it named
`run64Script`'s shell `&`/`wait` fan-out as the open piece, but by part 3
that fan-out had a Windows replacement (`run64RunWindows`,
`process_cost.runMeasuredFanOut`) -- for the `--switch=memory-cap` arm
only (`run64CaseWindowsMemoryCap`). `run64Case`'s shared body, reached by
the PLAIN case (no `--switch` at all -- the one that judges RunQuota's own
measurement switches end to end, not a cgroup mechanism) and by
`--switch=cgroups`, still built `result.run` as an unconditional
`runMeasured(["/bin/sh", "-c", script], ...)`. Confirmed: `--case=run-64`
with no switch failed immediately with `CreateProcessW` "The system cannot
find the file specified" -- there is no `/bin/sh` on Windows.

Fixed (`runquota` `agents` `d7125e3a`) by making that one call site
conditional: `when defined(windows): run64RunWindows(...) else:
runMeasured(["/bin/sh", "-c", script], ...)`, reusing the existing driver
rather than building a second one -- the 64 actions, each `runquota run`
of a spin loop, are identical in both cases, only the fan-out mechanism
differs. `--switch=cgroups` is now refused on non-Linux hosts (mirroring
the file's existing `--switch=qos`-on-non-macOS refusal): Windows has no
cgroup to place a tree under, so without the refusal it would have
fallen through to the same Windows run and silently compared two
identical arms.

**Verified end to end** against real `runquota.exe`/`runquotad.exe` built
from source: `--case=run-64` (no switch) now runs the full 64-action,
150000-loop-turn-per-action workload and produces a genuine statistical
verdict (a short smoke run: `FAIL`, wall overhead ~11-21% across three
runs -- not a formal verdict, `--measure=all` against the default
baseline on a 5-10 round smoke run, consistent with real measurement
switches costing something, not a crash). `--switch=cgroups` now refuses
cleanly (`exit 4`, `CaseUnavailable`) instead of silently measuring
nothing. `--switch=memory-cap` (the memory-cap work's own path, untouched by
this change) still runs correctly -- a regression check, not a new port.
`nim check --os:linux` and `--os:macosx` both pass, with no new warnings
beyond the file's pre-existing ones (confirmed by a before/after diff of
the hint/warning list, not by inspection alone). The full local suite
(234 tests), the static-helper gate and lint are all green afterward on
a real Windows host.

**`reprobuild-64` remains open**, and is not a Windows gap at all:
`reprobuildCase` (the case's own proc) has no shell dependency of its own
-- it calls the `reprobuild` engine binary directly, with no `/bin/sh`
anywhere in its body. It is blocked on needing a `reprobuild` engine built
against this RunQuota checkout, which on this host needs `nix` (per
`scripts/run-overhead-gate.sh`'s own `reprobuild-64` branch: `nix develop
"${reprobuild_root}" --command ...`), unavailable here for the same
reason noted throughout this workspace's `AGENTS.md`. Whoever has a route
to a real `reprobuild` build against this checkout -- Linux, macOS, or a
Windows host with `nix` reachable some other way -- can try it directly;
nothing in `runquota_overhead_gate.nim` itself needs porting for it.
