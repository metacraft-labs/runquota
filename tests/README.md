# RunQuota Tests

Run repository tests with `just test`.

## What counts as a pass

`scripts/run_tests.sh` (and each `repro test` edge, through
`scripts/run_test_binary.sh`) judges a test binary by the cases it reported,
not only by its exit status. `scripts/test_case_verdict.sh` reads the
`std/unittest` result lines and fails a binary that:

- reported no case at all;
- skipped a case without printing a reason line first (`SKIPPED: `,
  `CAPABILITY: ` or `skip: `);
- printed `SKIPPED: ` in a case that then reported `[OK]`;
- printed `Check failed` with no `[FAILED]` case to carry it.

The summary lists every skipped case with its reason. Use the helpers in
`tests/support/reasoned_skip.nim`:

- `skipBecause("why")` inside a `test`, instead of a bare `skip()`;
- `platformUnavailable("t_name", "Linux", "why")` at the top level, in the
  branch of a file whose cases exist only on other platforms, so that the
  file reports one skipped case with its capability record there.

## Checks in a helper

`check` and `require` mark the case they are written in. With the Nim this
repository builds with, one that fails in a helper `proc`, or on another
thread, prints `Check failed` and the case still reports `[OK]`. Write a helper
that checks as a `template`, or let it return a value that the case checks. The
runner fails a test file that breaks this, but only when the check fails.

Keep checks on the main thread: let a thread return its result, and check it
after `joinThread`. The runner reads the output of the whole program. Under the
Nim fork's single-case mode (`--run=<case>`) a check that fails on another
thread prints nothing and the program exits 0, so nothing can report it.
