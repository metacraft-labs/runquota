# The test runner aborts the whole run when it reads a test's log before the backgrounded test has created it

| Field | Value |
| --- | --- |
| Status | Fixed (branch `rq-iogate`, `scripts/run_tests.sh` `copy_new_log_bytes`) |
| Observed in | `runquota` `agents` @ `6b4b21e`, Linux x86_64 (a loaded Linux workstation), 2026-12-01 |
| Area | `scripts/run_tests.sh`: `copy_new_log_bytes`, `stream_log_while_running` |
| Expectation | `scripts/run_tests.sh` header: every discovered test is compiled and run, and a failure is the test's, reported in the summary |
| Kind | defect |
| Severity | medium |
| Source | running `RUNQUOTA_TEST_FILTER=<name> bash scripts/run_tests.sh` in a dev shell |

## Observed

Twice in one session, a filtered run printed

```
=== running t_predictive_admission_rules
=== runtime start: libs/runquota_daemon/tests/t_predictive_admission_rules.nim; runnerElapsedSeconds=23
scripts/run_tests.sh: line 281: build/test-logs/t_predictive_admission_rules.log: No such file or directory
```

and exited 1 with no summary. The test had compiled and never wrote a line.
The same test passed when run again.

## Cause

The bounded branch starts the binary in the background, `timeout ...
./build/test-bin/<name> >"${test_log}" 2>&1 &`, and immediately calls
`stream_log_while_running`, whose first `copy_new_log_bytes` runs
`wc -c <"${test_log}"`. The redirect is performed by the backgrounded shell
when it runs, so on a loaded host the file can be missing at that moment.
`wc`'s input redirection then fails, and under `set -euo pipefail` that ends
the runner. The failure is reported as the run's, and every test after it is
silently not run.

## Fix

`copy_new_log_bytes` returns when the log does not exist yet: nothing has
been written, so there is nothing to copy, and the next pass of the loop (or
the final copy after the test exits) reads it.
