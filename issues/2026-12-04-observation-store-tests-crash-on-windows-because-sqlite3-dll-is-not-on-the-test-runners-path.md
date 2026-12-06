# Many observation-store tests SIGSEGV on Windows because `sqlite3.dll` is not on the test runner's `PATH`

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `a434a787` (rebased past `7c41272d`), `scripts/run_tests.sh` with `RUNQUOTA_ALLOW_MISSING_SQLITE=1`, full suite, a Windows 11 workstation, 2026-12-04 |
| Area | `libs/runquota_core/src/runquota_core/sqlite_inproc.nim` (`openConnection`), every test that opens a real `runquota_observation_store` |
| Expectation | `scripts/run_tests.sh` header: the suite runs green on a developer host; `RUNQUOTA_ALLOW_MISSING_SQLITE=1` degrades gracefully where sqlite is genuinely absent |
| Kind | defect (test environment sensitivity) |
| Severity | medium: on this host the suite cannot tell a regression in observation-store code from this |
| Source | a full-suite run while landing the Windows pipe-DACL attack-shaped tests |

## Observed

`sqlite3.dll` exists on this host (`C:\Users\...\repro\store\tool-store\p\63fce841\sqlite3.dll`
and `C:\Users\...\repro\bin\sqlite3.dll`), but neither directory is on the
`PATH` the test runner's child processes inherit. `sqlite_inproc.openConnection`
loads the library by bare name and does not check the load result before
calling through it, so every test that opens a real observation store
(seeded via `openObservationStore` → `readUserVersion` → `runSqlScript` →
`openConnection`) crashes with `SIGSEGV: Illegal storage access. (Attempt to
read from nil?)` instead of a reported `[FAILED]` or a graceful
`RUNQUOTA_ALLOW_MISSING_SQLITE` degradation. Roughly 30 test binaries fail
this way in one full-suite run, all in `libs/runquota_observation_store`,
`libs/runquota_persistence`, `tests/integration/t_observation_*` and
`tests/unit/t_observation_*` — none of them touching the Windows
pipe-security code landed alongside this finding.

A second, unrelated host-specific failure in the same run:
`tests/unit/t_test_case_verdict.nim` reports `verdict.cases == (0, 0, 0)` for
every fixture case regardless of the fixture's actual content — the test
drives `scripts/test_case_verdict.sh` through `findExe("bash")`, and
something about this host's `bash` resolution or invocation returns no
parsed cases at all. Not root-caused in this session.

## Not investigated further

Both are pre-existing environment gaps on this particular Windows host, not
introduced by the change this session landed (neither failure's test files
import anything touched here, and both reproduce identically in isolation,
not only under the full suite's contention). Left open rather than guessed
at.
