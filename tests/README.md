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
- printed `SKIPPED: ` in a case that then reported `[OK]`.

The summary lists every skipped case with its reason. Use the helpers in
`tests/support/reasoned_skip.nim`:

- `skipBecause("why")` inside a `test`, instead of a bare `skip()`;
- `platformUnavailable("t_name", "Linux", "why")` at the top level, in the
  branch of a file whose cases exist only on other platforms, so that the
  file reports one skipped case with its capability record there.
