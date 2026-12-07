#!/usr/bin/env bash
# The bounded run in scripts/run_tests.sh streams only the output of the run
# in progress, even when a log from an earlier run is still on disk and the
# test has not yet opened its log when the runner first reads it.
#
# The runner starts a test as `timeout ... ./build/test-bin/<name>
# >build/test-logs/<name>.log 2>&1 &` and immediately streams that log. The
# `>` is opened by the forked child, so the parent can read first. A missing
# log is skipped. A log left by an earlier run is not missing, though: the
# parent streamed that run's output as if it were this run's, advanced its
# offset to the old size, and once the child's `>` truncated the file it
# dropped this run's output up to that size. The verdict and the summary
# were unaffected (they read the log after `wait`); what the operator
# watched was wrong. It needs a loaded host, so the interleaving is forced
# here rather than waited for.
#
# Asserted, from a scratch tree holding the real runner scripts, one trivial
# test file, and a stale log for it that is longer than the test's output:
#   1. the runner exits 0 and its summary reports the test as ran and passed;
#   2. the child was held before it opened its log, and the runner read the
#      log while it was held (two markers the hold writes exist), so the run
#      below is the losing interleaving and not a lucky one;
#   3. the runner's output does not contain the stale log's line, and does
#      contain the test's own `[OK]` line.
#
# Then, in a second scratch tree without the hold, a test whose log path is a
# directory: the runner cannot empty it, so it must record that one test as
# failed, name the log, and still print its summary, rather than end the run
# under `set -e` (`: >log` is a plain command there).
#
# HOW THE CHILD IS HELD, and why it is not a mock. A `timeout` wrapper on
# PATH cannot do it: bash applies the redirections in the child BEFORE it
# execs the command, so a wrapper only starts after the log is open. What
# does run in the child between the fork and the redirections is bash's own
# xtrace of the command, which expands PS4. So `BASH_ENV` gives the real,
# unmodified runner a DEBUG trap that notes the parent's pid just before it
# launches a bounded test (the only command that carries `--kill-after=`),
# and a PS4 that, only in a process that is not that parent, waits until the
# runner has read the log once more (up to five seconds). The read is seen
# in the runner's own trace: `copy_new_log_bytes` traces a `size=` line each
# time it measures the log. A fixed sleep is not enough, because on a loaded
# host the runner can take longer than that to reach its first read, and the
# test would then pass without the fix. The parent and every other command
# run at full speed; the trace goes to a file, not to the runner's output.
# Nothing the runner calls is replaced.
#
# The caller's RUNQUOTA_TEST_FILTER and RUNQUOTA_TEST_TIMEOUT are not passed
# on: a filter would drop the probe, and a timeout of 0 takes the unbounded
# branch, which has no race. Either would make this test fail for nothing.
#
# `scripts/build_apps.sh` runs for real over an empty `apps/entrypoints.txt`,
# so it builds nothing: the trivial test needs no application binary.
# SQLite is not needed either, which `RUNQUOTA_ALLOW_MISSING_SQLITE=1` says.
#
# Needs bash >= 4.1, `nim` and coreutils `timeout` on PATH (the dev shell).
#
#   bash tests/test_runner_streams_only_this_runs_test_log.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
MARKER="$SCRATCH/child-was-held"
READ_MARKER="$SCRATCH/runner-read-while-held"
XTRACE="$SCRATCH/xtrace.log"
RUNNER_LOG="$SCRATCH/runner.log"
# On failure, show what the runner printed and the end of its trace: the
# trace is the only record of whether, and where, the child was held, and the
# EXIT trap removes it.
fail() {
  cat "$RUNNER_LOG" >&2 || true
  echo "--- last lines of the runner's xtrace:" >&2
  tail -n 40 "$XTRACE" >&2 || true
  echo "FAIL: $*" >&2
  exit 1
}

TREE="$SCRATCH/tree"
# `libs/` stays empty but must exist: the runner refuses a discovery whose
# `find` failed, and `find libs` fails on a missing directory.
mkdir -p "$TREE/scripts/lib" "$TREE/apps" "$TREE/tests" "$TREE/libs" "$TREE/build/test-logs"
# The whole of `scripts/`, not a list of the files the runner reads today: the
# runner sources helpers by path (`test_bash.sh`, `lib/build_mode.sh`, ...), and
# a list went stale when it gained one, failing this test on every run.
cp -R "$REPO/scripts/." "$TREE/scripts/"
: >"$TREE/apps/entrypoints.txt"
cat >"$TREE/tests/t_log_race_probe.nim" <<'EOF'
import std/unittest

suite "log race probe":
  test "runs":
    check true
EOF

# The stale line is longer than everything the probe prints, so a runner that
# streams it also moves its offset past the whole of this run's output.
STALE="STALE-OUTPUT-FROM-AN-EARLIER-RUN-$(printf 'x%.0s' {1..400})"
printf '%s\n' "$STALE" >"$TREE/build/test-logs/t_log_race_probe.log"

cat >"$SCRATCH/hold_child.bash" <<EOF
# Sourced through BASH_ENV by the runner only; its children do not inherit it.
unset BASH_ENV
if [[ "\$0" == *run_tests.sh ]]; then
  _rq_launcher=0
  _rq_hold=("" 1)
  trap '[[ \$BASH_COMMAND == *--kill-after=* ]] && _rq_launcher=\$BASHPID || _rq_launcher=0' DEBUG
  PS4='\${_rq_hold[_rq_launcher && BASHPID != _rq_launcher]:+\$(: >"$MARKER"; n=\$(grep -c "^+* *size=" "$XTRACE"); for _i in {1..50}; do [ "\$(grep -c "^+* *size=" "$XTRACE")" -gt "\$n" ] && { : >"$READ_MARKER"; break; }; sleep 0.1; done)}+ '
  exec {_rq_xtrace_fd}>>"$XTRACE"
  BASH_XTRACEFD=\$_rq_xtrace_fd
  set -x
fi
EOF

status=0
(cd "$TREE" && unset RUNQUOTA_TEST_FILTER &&
  BASH_ENV="$SCRATCH/hold_child.bash" RUNQUOTA_ALLOW_MISSING_SQLITE=1 \
  RUNQUOTA_TEST_TIMEOUT=600 NIMTEST_COLOR=never bash scripts/run_tests.sh) >"$RUNNER_LOG" 2>&1 || status=$?

[ "$status" -eq 0 ] || fail "the runner exited $status (this test needs bash >= 4.1 and coreutils timeout)"
[ -e "$MARKER" ] || fail "the test's child was never held: this run did not exercise the race"
[ -e "$READ_MARKER" ] ||
  fail "the runner did not read the log while the child was held: this run did not exercise the race"
grep -q '^==================== test summary' "$RUNNER_LOG" || fail "the runner printed no summary"
grep -Eq '^  ran: +1$' "$RUNNER_LOG" && grep -Eq '^  passed: +1$' "$RUNNER_LOG" ||
  fail "the summary does not report the one test as ran and passed"
if grep -qF "STALE-OUTPUT-FROM-AN-EARLIER-RUN" "$RUNNER_LOG"; then
  fail "the runner streamed the log of an earlier run as this run's output"
fi
grep -Eq '\[OK\] runs' "$RUNNER_LOG" ||
  fail "the runner did not stream this run's own output (the probe's [OK] line)"

# A LOG THAT CANNOT BE EMPTIED FAILS ONE TEST, NOT THE RUN.
TREE2="$SCRATCH/tree2"
mkdir -p "$TREE2/scripts/lib" "$TREE2/apps" "$TREE2/tests" "$TREE2/libs" "$TREE2/build/test-logs/t_log_race_probe.log"
cp -R "$REPO/scripts/." "$TREE2/scripts/"
: >"$TREE2/apps/entrypoints.txt"
cp "$TREE/tests/t_log_race_probe.nim" "$TREE2/tests/"
RUNNER_LOG="$SCRATCH/runner2.log"
: >"$XTRACE"
status=0
(cd "$TREE2" && unset RUNQUOTA_TEST_FILTER BASH_ENV &&
  RUNQUOTA_ALLOW_MISSING_SQLITE=1 RUNQUOTA_TEST_TIMEOUT=600 NIMTEST_COLOR=never \
  bash scripts/run_tests.sh) >"$RUNNER_LOG" 2>&1 || status=$?
[ "$status" -ne 0 ] || fail "the runner passed a test whose log could not be written"
grep -q '^==================== test summary' "$RUNNER_LOG" ||
  fail "a log that could not be emptied ended the run before its summary"
grep -qF 'its log could not be emptied: build/test-logs/t_log_race_probe.log' "$RUNNER_LOG" ||
  fail "the summary does not name the test whose log could not be emptied"

echo "PASS: the runner streams only this run's output, even when the test opens its log after the runner's first read, and a log it cannot empty fails only that test"
