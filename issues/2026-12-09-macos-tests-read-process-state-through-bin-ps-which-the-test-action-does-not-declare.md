# macOS tests read process state through /bin/ps, which the test action does not declare

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `b199bdc4` plus the test fix that pins `/bin/ps` on macOS, on macOS 26.5.1 (arm64), 2026-12-09 |
| Area | `tests/integration/t_jobserver_command.nim`, `tests/support/child_watchdog.nim`, `libs/runquota_process/tests/t_memory_cap_macos.nim`; `repro.nim` test-action tool identities |
| Expectation | A test action names every tool it runs, so its identity changes when the tool does. Process state a test asserts on is read in a way that cannot come back empty without the test noticing |
| Kind | defect (test infrastructure) |
| Severity | low: the tests pass and fail correctly today |
| Source | review of the macOS `orphaned_background_bridge_ends` fix |

## Observed

On the macOS CI runners, PATH puts nixpkgs `procps` (`procps-1003.1-2008`, an adv_cmds-235 `ps`) ahead of
`/bin`. For a live Apple platform binary such as `/bin/sh` or `/bin/sleep`, that `ps` prints the `state`
column empty while it still prints `ppid`. Measured on macOS 26.5.1 for a `/bin/sh` blocked opening a FIFO:
`/bin/ps -o state=,ppid=` printed `S    70878`, the nixpkgs one `     70878`. It still prints `Z` for
zombies.

`t_jobserver_command`'s `statFields` split that output on whitespace, read the parent pid as 0, and
`orphaned_background_bridge_ends` failed on CI with "cannot read the command's parent" (runs at `0d736bde`
and `debf035`). The fix runs `/bin/ps` by its path on macOS and reads one column per call.

That leaves two gaps:

1. `repro.nim` declares `ps` as a tool identity of the test actions (around lines 117 and 446). On macOS that
   name resolves to the nixpkgs `ps`, while the tests now run `/bin/ps`, a host binary the action does not
   name.
2. The nixpkgs `ps` defect itself is not recorded upstream.

## Expected

On macOS, the tests should read state and parent pid natively, with sysctl `KERN_PROC` or `proc_pidinfo`, as
`libs/runquota_host_macos` already does for telemetry, and drop `ps` there. Failing that, the test actions
should declare `/bin/ps` as the host tool they run. The empty `state` column should be reported to nixpkgs
(darwin `adv_cmds` / `procps`) with the measurement above.
