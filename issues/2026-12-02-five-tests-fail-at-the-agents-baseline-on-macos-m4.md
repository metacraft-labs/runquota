# Five tests fail on macOS (m4) at the `agents` baseline, three of them for reasons no issue records

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `424e156` (`agents` @ `9eaad59` merged with `d005-pressure-gate` @ `0a41f04`, tree `4c58842e`) and identically at `b8050b8` (that plus the I/O work), on m4 (aarch64-darwin, macOS 26.5.1, sshd login, clean worktree, each run in its own GC-rooted dev shell), 2026-12-02; measured by rq-memcap-mac, head and baseline back to back per test |
| Area | `t_class_socket_keys`, `t_macos_priority_enforcement`, `t_nix_daemon_builds_within_budget` (new here); `t_declare_extension_busy_timeout`, `t_shared_endpoint_second_uid` (recorded elsewhere) |
| Expectation | `scripts/run_tests.sh` header: the suite runs green on a developer host |
| Kind | defect (test environment sensitivity) |
| Severity | medium: on m4 the suite cannot tell a regression from these |
| Source | attributing the macOS failures of the I/O branch (`rq-iogate`) |

## Observed

Each failed identically at the baseline and at the head (load1 before each
run in parentheses, head/base):

| Test | Failure | Recorded |
| --- | --- | --- |
| `t_class_socket_keys` | line 200: `isSocket(classSocket)` (224/250) | here |
| `t_macos_priority_enforcement` | line 484: `"enforcement: memory-cap none" in text` (254/258). m4's host file enables the memory cap, and the test reads the host's file rather than one of its own | here |
| `t_nix_daemon_builds_within_budget` | 0 of 6: `flock is not on PATH (a prerequisite)` (23/20). macOS has no `flock`, and the dev shell does not provide one | here (the Linux under-load case is reprobuild-pm `issues/2026-11-27-runquota-nix-daemon-builds-within-budget-misattributes-groups-under-load.md`) |
| `t_declare_extension_busy_timeout` | line 84: `waited >= 4.5` (59/48) | reprobuild-pm `issues/2026-11-28-runquota-busy-timeout-declaration-test-lock-holder-finishes-before-the-timeout-on-a-fast-runner.md` |
| `t_shared_endpoint_second_uid` | line 485: `nixProblem.len == 0` (18/90) | reprobuild-pm `issues/2026-10-04-runquota-second-uid-builder-omits-native-coreutils.md` (related) |

`t_observation_retention_scheduled` failed once at the head (line 661
`sawPassInFlight`, load1 202), passed at the baseline (load1 79), and passed
at the head in an earlier rerun: it is load-sensitive at both revisions, not
recorded as a failure here.

Logs: m4
`/private/tmp/claude-501/-Users-zahary-m-rq-memcap-mac/75c538c4-2950-4301-9474-b9b34f71f179/scratchpad/iogate/pairs/<test>.{head,base}.log`.

## What would fix each

- `t_macos_priority_enforcement`: hand the launcher a host file of the
  test's own (the reader takes a path), so the host's configuration cannot
  decide the expectation.
- `t_nix_daemon_builds_within_budget`: provide `flock` in the dev shell on
  macOS (util-linux's builds there), or take the lock through a helper the
  suite owns.
- `t_class_socket_keys`: not root-caused; the class socket the test expects
  is not there on m4.
