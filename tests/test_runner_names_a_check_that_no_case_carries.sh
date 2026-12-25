#!/usr/bin/env bash
# scripts/run_tests.sh ends red, and names the test file, the case and the
# check, when a check failed but its case reported [OK].
#
# A check that fails in a helper proc or on another thread does not reach the
# case it runs in. The exit status is then the only trace, "(exit 1)" beside
# cases that all say [OK], and a program that ends with `quit(0)` leaves none.
#
# The scratch tree holds the real runner scripts and three small test files:
#   t_check_on_a_thread   the check fails on a thread, exit status 1;
#   t_quiet_check         the same, then `quit(0)`: exit status 0;
#   t_ordinary            passes (the control: the runner names only the two).
#
# `scripts/build_apps.sh` runs for real over an empty `apps/entrypoints.txt`,
# so it builds nothing. Needs `nim` on PATH (the dev shell).
#
#   bash tests/test_runner_names_a_check_that_no_case_carries.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
RUNNER_LOG="$SCRATCH/runner.log"
fail() {
  cat "$RUNNER_LOG" >&2 || true
  echo "FAIL: $*" >&2
  exit 1
}

TREE="$SCRATCH/tree"
# `libs/` stays empty but must exist: the runner's `find libs` needs it.
mkdir -p "$TREE/scripts" "$TREE/apps" "$TREE/tests" "$TREE/libs"
cp -R "$REPO/scripts/." "$TREE/scripts/"
: >"$TREE/apps/entrypoints.txt"
cat >"$TREE/tests/t_check_on_a_thread.nim" <<'EOF'
import std/unittest

proc worker() {.thread.} =
  {.cast(gcsafe).}:
    check 1 == 2

suite "threads":
  test "starts a thread":
    var thread: Thread[void]
    createThread(thread, worker)
    joinThread(thread)
EOF
{
  cat "$TREE/tests/t_check_on_a_thread.nim"
  echo "quit(0)"
} >"$TREE/tests/t_quiet_check.nim"
cat >"$TREE/tests/t_ordinary.nim" <<'EOF'
import std/unittest

suite "ordinary":
  test "passes":
    check true
EOF

status=0
(cd "$TREE" && unset RUNQUOTA_TEST_FILTER &&
  RUNQUOTA_ALLOW_MISSING_SQLITE=1 RUNQUOTA_TEST_TIMEOUT=600 \
    NIMTEST_COLOR=never bash scripts/run_tests.sh) >"$RUNNER_LOG" 2>&1 || status=$?

[ "$status" -ne 0 ] || fail "the runner passed a failed check"
grep -Eq '^  passed: +1$' "$RUNNER_LOG" ||
  fail "the summary does not report exactly the ordinary test as passed"
# Only the summary: the runner also prints each failure as it happens.
summary="$(sed -n '/^==================== test summary/,$p' "$RUNNER_LOG")"
named() {
  grep -F "$1 ($2" <<<"$summary" |
    grep -F 'case "starts a thread" reported [OK] after a failed check: ' |
    grep -qF 'Check failed: 1 == 2' ||
    fail "the summary does not name $1 with its case and its failed check"
}
named t_check_on_a_thread "exit 1; "
named t_quiet_check "exit 0, but "
if grep -q 't_ordinary (' <<<"$summary"; then
  fail "the summary names the test that passed"
fi

echo "PASS: the runner ends red and names every test file with a failed check that no case carries"
