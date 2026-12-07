# Twelve tests fail at the `agents` baseline in an agent session on a host whose `runquotad` has a system owner

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `6b4b21e` merged with `d005-pressure-gate` @ `2cad996` (merge `d1bab03`, no I/O work), built and run in its dev shell on a Linux workstation (Linux 7.2.8, x86_64), 2026-12-01; the same 12 failed identically at `74592b1` (the I/O branch) |
| Area | the private-daemon test fixtures and the launcher tests' assumptions about their environment |
| Expectation | `scripts/run_tests.sh` header: the suite runs green on a developer host; `AGENTS.md`: tests run against private daemons |
| Kind | defect (test environment sensitivity) |
| Severity | medium: on such a host the suite cannot tell a regression from these |
| Source | attributing the failures of a full suite run of the I/O pressure gate work |

## Observed

`RUNQUOTA_TEST_FILTER=<name> bash scripts/run_tests.sh` at `d1bab03`, one at a
time, from an Agent Harbor session (its command-trace shim in `LD_PRELOAD`)
on a host whose `/etc/runquota` names a system daemon owned by the `runquota`
user (uid 953):

| Test | First failure |
| --- | --- |
| `t_isolated_environment` | the isolated child's environment also holds `AH_CMDTRACE_SOCKET`, `LD_PRELOAD` (the shim), `POSIX_SPAWN_USEVFORK` |
| `t_inherited_fd_isolation` | fd 1000 (the harness's) reaches the child |
| `t_predictive_admission` | the child's cgroup is the session's `ah-takeover-*` leaf, not the test root |
| `t_benchmark_daemon_helpers_own_until_ready`, `t_failed_hello_closes_its_connection`, `t_hello_refusal_is_a_refused_error` | `refusing a path owned by uid 1000 ...; configured daemon owner uid 953`: the private endpoint the test made is refused because the host's daemon owner is another user |
| `t_class_socket_client_refusals` | the refusal names the shared endpoint, not the class socket the test expects |
| `t_jobserver_command` | `RUNQUOTA_STRICT` refusal instead of exit 3 with `MF=[unset]` |
| `t_rqm_not_enforced` | the "memory cap not enforced" line is missing from `runquota run`'s output |
| `t_run_command` | the nix stub's `argv.txt` is never written; `RUNQUOTA_CGROUP_ROOT=off` missing from the output |
| `t_standalone_daemonless_degradation` | the standalone build exits 1 |
| `t_nix_build_hook_protocol` | `sg: command not found` (the probe as another user) |

## Already recorded

The first two are already recorded and being fixed outside this repository:
an agent session's command-trace shim re-enters RunQuota's isolated
children, which then see the shim's environment and descriptors. The rest are recorded here; the three endpoint refusals share
one cause (the fixtures make a private endpoint while the client still applies
the host's configured daemon owner), and the others were not root-caused in
this session.

## Also on a Linux CI host (2026-12-02)

At runquota `agents` @ `c81d6ce` and at `19073d4` (the I/O branch on it),
built and run back to back in one dev shell on a Linux CI host (load1
25-38), four tests fail identically at both:

| Test | First failure |
| --- | --- |
| `t_cgroup_placement` | line 380: the child's nice is 10 where `LowPriorityNiceIncrement` (5) is expected; line 387 likewise for `ReclaimedNiceIncrement` |
| `t_predictive_admission` | line 414: `run.second.nice` is 5 where 0 is expected; line 453: 15 where 10 is expected |
| `t_class_sockets` | the outsider's claim is refused because the endpoint directory `.../run` has mode 0750 where 0700 is required |
| `t_class_socket_client_refusals` | the refusal does not name the class socket (as above) |

The two nice failures are exactly +5: the runner itself ran at nice 5 there
(`ps -o ni= -p $$` printed 5), inherited from what started it, and the tests
compare the child's nice with an absolute value instead of with the nice
they were started at. `t_ambient_load_attribution` refused its CPU-headroom
precondition in the suite run (host busy 75-88% against a 70% ceiling) and
passed at both revisions when run alone.

## Also on a second Linux CI host (2026-12-05)

`just test` at runquota `a3dd8a4` (`agents` @ `9314210` plus a lock-only move
of nim-shm-lease from `909ff16` to `9e1cd2b`; the only source file between
those two changes is `shm_lease/obsring.nim`, which runquota does not import),
from an Agent Harbor session, Linux x86_64, under
`systemd-run --user --scope -p MemoryMax=16G`. Already in the tables above:
`t_isolated_environment`, `t_inherited_fd_isolation` (both still fail with the
session's `AH_*`/`RUNQUOTA_*`/`LD_PRELOAD` variables unset and fd 1000 closed,
because the shim re-injects them), `t_jobserver_command`, `t_run_command`,
`t_standalone_daemonless_degradation`, and `t_nix_daemon_builds_within_budget`
(also in `2026-12-02-five-tests-fail-at-the-agents-baseline-on-a-macos-workstation.md`;
here the test's private nix daemon reset its connection). Two more:

| Test | First failure |
| --- | --- |
| `t_session_group_admission` | `update_refused_for_other_uid`: `PREREQUISITE MISSING (a second uid needs both id ranges mapped)`. `unshare --user --map-users=... --map-groups=...` exits non-zero, so this host has no second id range for the user. It fails in every run; the test reports a missing host prerequisite as a failure |
| `t_private_endpoint_policy` | `a failed real prerequisite unwinds the exact ready daemon fixture`: `cleanedExit was 139` (the cleaning child died of SIGSEGV) and the socket was left behind. Once in the full run; passed in 2 of 2 runs alone |
