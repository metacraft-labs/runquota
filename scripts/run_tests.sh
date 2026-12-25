#!/usr/bin/env bash
#
# Aggregating test runner.
#
# Every discovered test file is compiled and run, regardless of whether an
# earlier test failed to compile or failed at runtime. Results are collected and
# printed as a summary; the script exits non-zero if anything failed.
#
# The previous version ran `nim c -r` in a `set -e` loop, so the first failing
# binary aborted the whole run before the remaining binaries were even compiled.
# That silently hid most of the suite behind one known failure, and *which*
# tests were hidden depended on `find`'s traversal order.
#
# Two invariants keep that from coming back:
#   * discovery is sorted explicitly (LC_ALL=C, NUL-delimited), so the same set
#     runs in the same order on every host and under every shell, whatever
#     `find` implementation is on PATH;
#   * `set -e` stays enabled; only the compile and the run command carry
#     `|| status=$?`, so only *those two* are allowed to fail without aborting.
#     Every other command in this script still aborts on error as before.
#
set -euo pipefail
# Files and folders the tests make are only their own account's: a host file
# its group may write is ignored by every reader (host_file_trust), and a
# umask of 0002 would make every fixture's file group-writable.
umask 022

# macOS limits Unix-domain socket paths to 104 bytes. Nix can extend the
# inherited /var/folders TMPDIR enough that a fixture's directory and socket
# name exceed that limit. Keep one private, short root for the whole harness.
if [[ ${OSTYPE:-} == darwin* ]]; then
  # Resolved: on macOS `/tmp` is a symlink to `/private/tmp`, and Nix refuses
  # a store whose path goes through a symlink, which the Nix-daemon tests
  # create under TMPDIR. `/private/tmp/...` is still short.
  runquota_test_tmp=$(cd "$(mktemp -d /tmp/rqtest.XXXXXXXX)" && pwd -P)
  export TMPDIR="$runquota_test_tmp"
  cleanup_test_tmp() {
    local status=$?
    trap - EXIT
    if (( status == 0 )); then
      rm -rf -- "$runquota_test_tmp"
    else
      printf 'Test scratch retained at %s\n' "$runquota_test_tmp" >&2
    fi
    exit "$status"
  }
  trap cleanup_test_tmp EXIT
fi

mkdir -p build/test-bin build/nimcache build/test-logs

# NO TEST WRITES THE USER'S REAL CGROUP ROOT. RunQuota's launchers place every
# tree they start in `runquota.slice` below the user's systemd-delegated
# subtree by default; that root is shared with every RunQuota launcher the
# user runs while the suite runs. Placement is off for the suite unless the
# caller set the variable, and the tests about placement name a root of their
# own (`tests/support/cgroup_test_root.nim`).
export RUNQUOTA_CGROUP_ROOT="${RUNQUOTA_CGROUP_ROOT:-off}"

# The apps under test carry their test knobs (`scripts/build_apps.sh`), and
# the tests that use one read this to know they do.
export RUNQUOTA_TEST_KNOBS=1

# The bash this runs in, for a test that needs one (`scripts/test_bash.sh`).
# shellcheck source=scripts/test_bash.sh
. "$(dirname "$0")/test_bash.sh"

# ---------------------------------------------------------------------------
# Build mode
# ---------------------------------------------------------------------------
#
# THE SUITE MUST BE ABLE TO COMPILE OPTIMISED, and until the published
# aggregate table in shared memory landed it could not. A memory-ordering defect is INVISIBLE IN A DEBUG BUILD: removing the
# publisher's release fences or the reader's acquire fence leaves the suite
# green at -O0 and turns it red under `-d:release`, because the optimiser is
# what exposes the reordering the fences forbid. A runner with no build-mode
# plumbing therefore makes every ordering clause in the tree vacuous, however
# carefully those clauses are written.
#
# Same variable and same shape as `scripts/build_apps.sh`, deliberately: one
# convention for the whole repository rather than a second one here. The
# apps build below reads it too, so `RUNQUOTA_BUILD_MODE=release` gives an
# optimised tree end to end.
# shellcheck source=scripts/lib/build_mode.sh
. "$(dirname "$0")/lib/build_mode.sh"
resolve_build_mode debug
nim_flags=(--threads:on ${nim_mode_flags[@]+"${nim_mode_flags[@]}"})

# ---------------------------------------------------------------------------
# The per-binary bound
# ---------------------------------------------------------------------------
#
# A HANGING TEST USED TO HAVE NO BOUND AT ALL. The run line below was
# `"./build/test-bin/${test_name}" || status=$?` with nothing around it, and
# `.github/workflows/ci.yml` set no `timeout-minutes` on any job, so the only
# limit on a wedged binary was GitHub's six-hour job default -- and on a
# developer's machine, none at all.
#
# THAT IS NOT A THEORETICAL SHAPE IN THIS TREE. Three tests here HANG rather
# than fail under specific defects, and say so in their own headers: two cases
# in `t_observation_flush_contract` park on `writerSettled` if a drain stops
# announcing what it settled, and `t_shutdown_handler_lifecycle`'s "the
# handler's write cannot block" case sits down on a full pipe if the write end
# is blocking. One wedged `t_shutdown_handler_lifecycle` sat on a development
# host for an hour and a half with its binary already deleted, because after
# the run that started it had gone nothing was left that would ever reap it.
#
# THE BOUND, AND THE EVIDENCE FOR IT. Measured one test at a time on an
# otherwise quiet 24-core Linux host, debug build, wall clock around the
# binary alone -- not around its compile, and not inside a full-suite run,
# where these tests contend with each other and every figure is larger:
#
#     t_ambient_load_attribution                  124.5 s
#     t_standalone_daemonless_degradation          62.0 s
#     t_observation_extension_write_path           48.5 s
#     t_host_load_reading_invariants               31.4 s
#     t_observation_store_degraded_capture_build   24.8 s
#     t_process_exec_bench_contract                16.8 s
#
# The slowest is wall-clock BY CONSTRUCTION -- it measures the ambient
# sampler over fixed windows -- and so are most of the others, which is why
# the tail is long rather than flat: SIX tests are over 15 s, and a bound
# derived from "everything else is quick" would be derived from something
# that is not true of this suite.
#
# The default below is 600 s: 4.8x the slowest and 9.7x the next, which
# leaves room for a slower CI runner, for the wall-clock tests' own margins,
# for a suite run in which they overlap, and for
# `RUNQUOTA_BUILD_MODE=release`, while catching a wedge in ten minutes
# rather than in six hours.
#
# RE-MEASURE BEFORE RE-TUNING. The numbers above are one host on one day and
# they are the whole of the derivation; anybody tightening this bound needs
# their own timings of the same six, taken the same way.
#
# `RUNQUOTA_TEST_TIMEOUT` overrides it, and `0` disables it. Disabling is
# spelled as a VALUE and never inferred from a missing tool: "the runner
# quietly ran unbounded because `timeout` was not installed" is precisely the
# state this section exists to end, so an absent `timeout(1)` is a refusal to
# run rather than a silent downgrade.
#
# THE PROCESS GROUP, NOT THE PROCESS. These tests spawn `sqlite3` children and
# real `runquotad` daemons, and killing only the parent would leave them
# behind. `timeout` without `--foreground` puts ITSELF and the test into a new
# process group whose id is its own pid, and signals that whole group -- which
# is why the run below is BACKGROUNDED rather than run in the foreground: `$!`
# is then the group id, so the sweep after a timeout can reach anything that
# outlived the signal.
#
# WHAT THE GROUP DOES NOT REACH, recorded rather than papered over: a
# descendant that called `setpgid(0, 0)` for ITSELF leaves the group and
# survives. `runquota_process` does exactly that for supervised client trees,
# where `createProcessGroup` defaults to true, so a timeout in a test that
# launches one can still leave that tree behind. Everything spawned through
# `osproc` -- `sqlite3`, `runquotad`, inner `nim` compiles -- stays in the
# group and is killed with it.

test_timeout="${RUNQUOTA_TEST_TIMEOUT:-600}"
test_kill_grace="${RUNQUOTA_TEST_KILL_GRACE:-10}"

case "${test_timeout}" in
  ""|*[!0-9]*)
    echo "RUNQUOTA_TEST_TIMEOUT must be whole seconds; 0 disables the bound" >&2
    exit 1
    ;;
esac
case "${test_kill_grace}" in
  ""|*[!0-9]*)
    echo "RUNQUOTA_TEST_KILL_GRACE must be whole seconds" >&2
    exit 1
    ;;
esac

timeout_bin=""
if command -v timeout >/dev/null 2>&1; then
  timeout_bin="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  # GNU coreutils under its Homebrew prefix, for a macOS shell that is not
  # the Nix one.
  timeout_bin="gtimeout"
fi

if [ "${test_timeout}" -eq 0 ]; then
  echo "=== per-test timeout DISABLED by RUNQUOTA_TEST_TIMEOUT=0" >&2
  timeout_bin=""
elif [ -z "${timeout_bin}" ]; then
  echo "no timeout(1) or gtimeout(1) on PATH" >&2
  echo "refusing to run the suite unbounded; install coreutils, or set" >&2
  echo "RUNQUOTA_TEST_TIMEOUT=0 to run without a bound on purpose" >&2
  exit 1
fi

if [ -z "${timeout_bin}" ]; then
  bound_label="unbounded"
else
  bound_label="${test_timeout}s"
fi

# ---------------------------------------------------------------------------
# The SQLite prerequisite: the library and the tool
# ---------------------------------------------------------------------------
#
# THE SAME FALSE-SIGNAL CLASS AS AN UNBOUNDED RUN, POINTING THE OTHER WAY.
# `openObservationStore` degrades to no capture when no SQLite library can be
# loaded, which is correct PRODUCT behaviour (degrade, never fail) and is itself driven by
# `tests/unit/t_observation_store_degradation`'s "no SQLite library" case,
# which arranges the absence from INSIDE the test. It is not correct
# TEST-HOST behaviour: a suite run without the library reddens
# `t_observation_flush_contract`, `t_ambient_sample_atomicity` and
# `t_hardware_run_tool_streams` on `store.captureEnabled`, with nothing in
# the output naming the cause.
#
# The library is the one `RUNQUOTA_SQLITE_LIBRARY` names (the dev shell sets
# it, and on Windows `repro.nim`'s dev environment does; the binaries record
# it when they are built). The `sqlite3` TOOL is
# needed too: the stores no longer run it, but many tests inspect and corrupt
# a store with it.
#
# SO THE RUNNER REFUSES, the same way it refuses to run unbounded, and the
# override is again a VALUE rather than an inference:
# `RUNQUOTA_ALLOW_MISSING_SQLITE=1` runs anyway and says loudly which three
# results are not to be believed.
sqlite_missing=""
if ! command -v sqlite3 >/dev/null 2>&1; then
  sqlite_missing="no sqlite3 tool on PATH"
fi
# A bare file name on Windows names the file in the system directory
# (`scripts/resolve_sqlite_library.sh`).
if ! bash "$(dirname "$0")/resolve_sqlite_library.sh" >/dev/null; then
  sqlite_missing="${sqlite_missing:+${sqlite_missing}; }RUNQUOTA_SQLITE_LIBRARY does not name a SQLite library"
fi
if [ -n "${sqlite_missing}" ]; then
  if [ "${RUNQUOTA_ALLOW_MISSING_SQLITE:-0}" = "1" ]; then
    echo "==============================================================" >&2
    echo "WARNING: ${sqlite_missing}; running anyway on your say-so." >&2
    echo "  These results are NOT a signal about this tree:" >&2
    echo "    - t_observation_flush_contract" >&2
    echo "    - t_ambient_sample_atomicity" >&2
    echo "    - t_hardware_run_tool_streams" >&2
    echo "  They assert store.captureEnabled, which is false without it." >&2
    echo "==============================================================" >&2
  else
    echo "${sqlite_missing}" >&2
    echo "the observation store degrades to no capture without SQLite, so" >&2
    echo "tests would fail for a reason that is not in this tree:" >&2
    echo "  t_observation_flush_contract, t_ambient_sample_atomicity," >&2
    echo "  t_hardware_run_tool_streams" >&2
    echo "run inside 'nix develop' (on Windows: 'repro exec'), or set RUNQUOTA_ALLOW_MISSING_SQLITE=1" >&2
    echo "to accept those failures on purpose" >&2
    exit 1
  fi
fi

# Application binaries are a prerequisite for the tests (t_entrypoints and the
# e2e suites exec them), so a failure here is fatal rather than aggregated.
./scripts/build_apps.sh
# A separate suite's own apps: `apps/<suite>-entrypoints.txt` for
# RUNQUOTA_TEST_ROOT=<suite>-tests (the fleet hub's, which only its dev
# shell can link).
if [ -n "${RUNQUOTA_TEST_ROOT:-}" ]; then
  suite_entrypoints="apps/${RUNQUOTA_TEST_ROOT%-tests}-entrypoints.txt"
  if [ -f "${suite_entrypoints}" ]; then
    RUNQUOTA_ENTRYPOINTS="${suite_entrypoints}" ./scripts/build_apps.sh
  fi
fi

# ---------------------------------------------------------------------------
# What a binary ran, not only how it exited
# ---------------------------------------------------------------------------
#
# AN EXIT STATUS OF 0 SAYS NOTHING FAILED; IT DOES NOT SAY ANYTHING RAN. A
# test file guarded whole by `when defined(linux):` compiles on every other
# OS to a program with no case, prints nothing and exits 0, and this runner
# used to count that as a pass: four macOS "passes" were exactly that. A
# unittest `skip()` inside a binary that exits 0 never reached the summary
# either, which said `skipped: 0` beside 54 skipped cases on Windows.
#
# So every binary's stdout and stderr go to `build/test-logs/<name>.log` as
# well as to this runner's output, and `scripts/test_case_verdict.sh` reads
# the log: a binary that reported no case fails, a skipped case is counted
# and listed WITH ITS REASON, a skip without a reason fails, and a case that
# announced `SKIPPED:` and then reported `[OK]` fails. The rules are that
# script's header.
#
# THE OUTPUT IS STREAMED FROM THE LOG, NOT PIPED THROUGH `tee`. A pipe would
# keep the runner waiting for every process that inherited the binary's
# stdout -- and a supervised tree that called `setpgid` survives the
# timeout's group kill (see "WHAT THE GROUP DOES NOT REACH" below), so a
# `tee` could wait forever. A file has no reader to wait for. The binary is
# backgrounded anyway (for its process group), so the runner copies what the
# log gained while it waits; a test's lines therefore appear within a
# fraction of a second of being written, not at its end.
verdict_script="$(dirname "$0")/test_case_verdict.sh"

# Copies what the log `$1` gained past `log_offset` to stdout and advances
# `log_offset`. `wc -c`, `tail -c +N` and `head -c` work the same in the
# macOS, Linux and Git-for-Windows shells this runner is used from.
#
# `tail` MAY DIE OF SIGPIPE HERE, AND THAT IS NOT AN ERROR. The test is still
# writing, so by the time `tail` reads, the log can hold more than the `size`
# measured a moment earlier; `head` stops at `size` and closes the pipe, and
# a `tail` still writing the surplus is killed by SIGPIPE. Under `pipefail`
# and `set -e` that status would abort the whole runner, so `tail`'s status
# is dropped. `head`'s is kept: it is the one that writes to our stdout.
log_offset=0
copy_new_log_bytes() {
  local log="$1" size
  # THE LOG MAY NOT EXIST. The runner now empties every test's log before it
  # launches the test, so this no longer happens in a normal run; it covers a
  # log removed from outside while the test runs. `wc -c <missing` would
  # fail, and under `set -e` that would abort the whole runner (seen
  # 2026-12-01 on a loaded host, before the runner created the log itself).
  # Nothing can be copied from a missing file, so there is nothing to do.
  [ -e "${log}" ] || return 0
  size=$(wc -c <"${log}" | tr -d '[:space:]')
  if [ "${size}" -gt "${log_offset}" ]; then
    { tail -c +"$((log_offset + 1))" "${log}" || :; } |
      head -c "$((size - log_offset))"
    log_offset=${size}
  fi
}

# Streams the log `$2` while the background process `$1` runs, then copies
# the rest. `kill -0` fails once bash has reaped the child, and the `wait`
# after this still returns the status bash saved for it.
stream_log_while_running() {
  local pid="$1" log="$2"
  log_offset=0
  while kill -0 "${pid}" 2>/dev/null; do
    copy_new_log_bytes "${log}"
    sleep 0.2
  done
  copy_new_log_bytes "${log}"
}

# ---------------------------------------------------------------------------
# Discovery (deterministic)
# ---------------------------------------------------------------------------

test_files=()
while IFS= read -r -d '' test_file; do
  test_files+=("${test_file}")
done < <(
  {
    # `set -e` and `pipefail` cannot observe a process-substitution's exit
    # status, so a `find` that failed here would silently yield a SMALLER set
    # and the run would look clean. Fail loudly inside the substitution
    # instead: the marker is read back as a normal entry and rejected below.
    # RUNQUOTA_TEST_ROOT runs a separate suite instead of the default one:
    # `hub-tests/`, whose tests need a ClickHouse server the default dev
    # shell does not carry (`just test-hub`, the `hub` dev shell). The
    # default discovery never looks there, so the default suite needs no
    # server and nothing in it skips for want of one.
    if [ -n "${RUNQUOTA_TEST_ROOT:-}" ]; then
      find "${RUNQUOTA_TEST_ROOT}" -type f -name 't*.nim' -print0 ||
        printf 'DISCOVERY_FAILED\0'
    else
      # Not collected: this one creates a local group and services on its host.
      find tests -type f -name 't*.nim' ! -name 't_windows_pipe_group_access.nim' -print0 || printf 'DISCOVERY_FAILED\0'
      find libs -path '*/tests/t*.nim' -type f -print0 || printf 'DISCOVERY_FAILED\0'
    fi
  } | LC_ALL=C sort -z
)

for entry in ${test_files[@]+"${test_files[@]}"}; do
  if [ "${entry}" = "DISCOVERY_FAILED" ]; then
    echo "test discovery failed: a find invocation returned non-zero" >&2
    echo "refusing to run a partial suite" >&2
    exit 1
  fi
done

discovered=${#test_files[@]}

if [ "${discovered}" -eq 0 ]; then
  echo "no Nim tests found" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Compile + run every discovered test
# ---------------------------------------------------------------------------

# Optional substring filter, e.g. RUNQUOTA_TEST_FILTER=partition just test.
# Non-matching tests are reported as skipped rather than silently dropped.
filter="${RUNQUOTA_TEST_FILTER:-}"

compiled=0
ran=0
passed=0
filtered=0
timed_out=0
cases_ok=0
cases_failed=0
cases_skipped=0
seen_names=" "
failures=()
timeouts=()
filtered_out=()
skipped_cases=()

for test_file in "${test_files[@]}"; do
  test_name="$(basename "${test_file}" .nim)"

  if [ -n "${filter}" ] && [[ "${test_file}" != *"${filter}"* ]]; then
    filtered=$((filtered + 1))
    filtered_out+=("${test_file} (filtered out by RUNQUOTA_TEST_FILTER=${filter})")
    continue
  fi

  # Two test files sharing a basename would overwrite each other's binary, so
  # the second one would never really run. Surface it instead of hiding it.
  if [[ "${seen_names}" == *" ${test_name} "* ]]; then
    # FATAL, not a skip. A skipped duplicate leaves the run GREEN with a test
    # that never executed -- the same shape as the abort this runner replaced,
    # just quieter. Counting it as a failure is what makes "exit 0" mean
    # "every discovered test ran and passed".
    failures+=("${test_name} (duplicate test binary name; would overwrite --out) [${test_file}]")
    continue
  fi
  seen_names="${seen_names}${test_name} "

  echo "=== compiling ${test_file}"
  # `|| status=$?` keeps `set -e` from aborting the run on a failing test while
  # still capturing the real exit status of the command itself.
  status=0
  nim c \
    "${nim_flags[@]}" \
    --nimcache:"build/nimcache/${test_name}" \
    --out:"build/test-bin/${test_name}" \
    "${test_file}" || status=$?
  if [ "${status}" -ne 0 ]; then
    echo "=== COMPILE FAILED (exit ${status}): ${test_file}" >&2
    failures+=("${test_name} (compile failed, exit ${status}) [${test_file}]")
    continue
  fi
  compiled=$((compiled + 1))

  echo "=== running ${test_name}"
  ran=$((ran + 1))
  status=0
  run_started=${SECONDS}
  echo "=== runtime start: ${test_file}; runnerElapsedSeconds=${run_started}"
  # STDIN IS `/dev/null`, and that is part of the bound rather than tidiness.
  # `timeout` runs the test in a BACKGROUND process group, so a test that
  # read the terminal would take SIGTTIN and stop forever -- a second way to
  # wedge, introduced by the fix for the first. Nothing in this suite reads
  # stdin; closing it here makes that a property of the runner.
  test_log="build/test-logs/${test_name}.log"
  # THE RUNNER EMPTIES THE LOG, NOT THE TEST. The `>"${test_log}"` below is
  # opened by the forked child, after the fork, while the bounded branch's
  # parent goes straight on to read the log (`copy_new_log_bytes`). On a
  # loaded host the parent can get there first. A missing log is skipped
  # (see `copy_new_log_bytes`), but a log left by an EARLIER run is not
  # missing: the parent would stream that run's output as this one's, move
  # `log_offset` to its size, and then drop this run's output up to that
  # size once the child's `>` truncated the file. Emptying it here, before
  # the launch, means every byte the parent reads was written by this run;
  # the child's own `>` truncates it again, which is harmless. A log that
  # cannot be emptied (a directory in its place, say) fails this one test
  # and the run goes on to its summary. Before, such a log ended the whole
  # run: the runner's own read of it failed under `set -e`.
  if ! : >"${test_log}"; then
    failures+=("${test_name} (its log could not be emptied: ${test_log}) [${test_file}]")
    continue
  fi
  if [ -z "${timeout_bin}" ]; then
    # UNBOUNDED RUNS STAY IN THE FOREGROUND, and their output is printed when
    # they end. Without job control, bash starts an asynchronous command with
    # SIGINT and SIGQUIT IGNORED, and a test (and every child it execs)
    # would inherit that; the bounded branch is not affected, because
    # `timeout` installs its own handlers and its child execs with the
    # defaults.
    bounded_pgid=""
    "./build/test-bin/${test_name}" </dev/null >"${test_log}" 2>&1 ||
      status=$?
    log_offset=0
    copy_new_log_bytes "${test_log}"
  else
    # THE LOG EXISTS BEFORE THE BACKGROUND JOB STARTS. The redirection below
    # is performed by the background shell, so without this the first
    # `copy_new_log_bytes` could run before that shell had created the file;
    # its `wc -c <log` then fails, and under `set -e` that ends the whole
    # runner mid-suite ("No such file or directory" at the size read, no
    # summary). Seen twice on a loaded host on 2026-12-01.
    : >"${test_log}"
    "${timeout_bin}" --kill-after="${test_kill_grace}" "${test_timeout}" \
      "./build/test-bin/${test_name}" </dev/null >"${test_log}" 2>&1 &
    bounded_pgid=$!
    stream_log_while_running "${bounded_pgid}" "${test_log}"
    wait "${bounded_pgid}" || status=$?
  fi
  run_elapsed=$((SECONDS - run_started))
  echo "=== runtime end: ${test_file}; exit=${status}; elapsedSeconds=${run_elapsed}; runnerElapsedSeconds=${SECONDS}"

  # A TIMEOUT IS ITS OWN OUTCOME AND NOT AN ORDINARY FAILURE. `timeout` exits
  # 124 when its own SIGTERM ended the command and 137 when the
  # `--kill-after` SIGKILL had to. The elapsed time is required as well,
  # which is what keeps a fast test that happens to exit 124 -- or one the
  # OOM killer SIGKILLs early -- reported as the failure it is.
  #
  # THE CONJUNCTION NARROWS THE WINDOW AND DOES NOT CLOSE IT, and saying
  # otherwise would be the same false confidence this section exists to
  # remove. A test that runs LONGER than the bound and then exits 124 on its
  # own account is indistinguishable here from one `timeout` killed, and is
  # misreported as a wedge. Nothing in this suite exits 124 deliberately
  # today; if something ever does, this discrimination needs a signal that
  # does not travel in the exit status -- `timeout --verbose`'s message on
  # stderr, or a sentinel the test writes before it exits.
  if [ -n "${bounded_pgid}" ] &&
     [ "${run_elapsed}" -ge "${test_timeout}" ] &&
     { [ "${status}" -eq 124 ] || [ "${status}" -eq 137 ]; }; then
    # THE GROUP, AFTER THE FACT. `timeout` has already signalled it; this
    # reaps whatever joined late or outlived the grace, so the rest of the
    # suite does not run against it and the host is not left with an orphan.
    kill -KILL -- "-${bounded_pgid}" 2>/dev/null || true
    echo "=== TEST TIMED OUT after ${test_timeout}s, process group killed: ${test_file}" >&2
    timed_out=$((timed_out + 1))
    timeouts+=("${test_name} (TIMED OUT after ${test_timeout}s; process group killed) [${test_file}]")
    continue
  fi

  # WHAT RAN, read for every binary that finished on its own, failed or not:
  # a failing binary's skipped cases are still skipped cases.
  verdict_status=0
  verdict="$("${verdict_script}" "${test_log}")" || verdict_status=$?
  if [ "${verdict_status}" -ge 2 ]; then
    failures+=("${test_name} (its output could not be read: ${test_log}) [${test_file}]")
    continue
  fi
  violations=()
  while IFS=$'\t' read -r kind first second third; do
    case "${kind}" in
      cases)
        cases_ok=$((cases_ok + first))
        cases_failed=$((cases_failed + second))
        cases_skipped=$((cases_skipped + third))
        ;;
      skipped-case)
        skipped_cases+=("${test_name}: ${first} -- ${second:-NO REASON GIVEN}")
        ;;
      violation)
        violations+=("${first}")
        ;;
    esac
  done <<<"${verdict}"

  if [ "${status}" -ne 0 ]; then
    # WITH ITS VIOLATIONS: a check that failed in a helper proc leaves every
    # case `[OK]`, and "exit 1" alone would send the reader looking for a
    # `[FAILED]` line that is not there.
    joined=""
    for violation in ${violations[@]+"${violations[@]}"}; do
      joined+="; ${violation}"
    done
    echo "=== TEST FAILED (exit ${status}${joined}): ${test_file}" >&2
    failures+=("${test_name} (exit ${status}${joined}) [${test_file}]")
    continue
  fi
  if [ "${#violations[@]}" -gt 0 ]; then
    # ONE FAILURE PER FILE, however many violations it has: `failed` counts
    # test files, beside `passed`, and the violations are listed in it.
    for violation in "${violations[@]}"; do
      echo "=== TEST FAILED (exit 0, but ${violation}): ${test_file}" >&2
    done
    joined="$(printf '%s; ' "${violations[@]}")"
    failures+=("${test_name} (exit 0, but ${joined%; }) [${test_file}]")
    continue
  fi
  passed=$((passed + 1))
done

failed=${#failures[@]}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo
echo "==================== test summary ===================="
# THE MODE IS PART OF THE RESULT. "This suite passed" says nothing about an
# ordering property unless the build it passed in is on the record beside it.
echo "  build mode: ${RUNQUOTA_BUILD_MODE:-${REPROBUILD_BUILD_MODE:-debug}} (nim ${nim_flags[*]})"
echo "  discovered: ${discovered}"
echo "  compiled:   ${compiled}"
echo "  ran:        ${ran}"
echo "  passed:     ${passed}"
echo "  failed:     ${failed}"
# ON ITS OWN LINE, ALWAYS PRINTED. A wedged test merged into `failed` is a
# wedge nobody reads as one, and the number that matters to whoever is
# looking at a slow run is how many binaries had to be killed.
echo "  timed out:  ${timed_out} (per-test bound ${bound_label})"
echo "  filtered:   ${filtered} (test files RUNQUOTA_TEST_FILTER left out)"
# CASES, NOT FILES. A file that passed may have skipped cases, and a skip is
# not a pass: each is listed below with the reason it printed.
echo "  cases:      ${cases_ok} ok, ${cases_failed} failed, ${cases_skipped} skipped"

if [ "${filtered}" -gt 0 ]; then
  echo
  echo "  filtered-out test files:"
  for entry in "${filtered_out[@]}"; do
    echo "    - ${entry}"
  done
fi

if [ "${cases_skipped}" -gt 0 ]; then
  echo
  echo "  skipped cases, with their reasons:"
  for entry in "${skipped_cases[@]}"; do
    echo "    - ${entry}"
  done
fi

if [ "${timed_out}" -gt 0 ]; then
  echo
  echo "  TIMED OUT (killed, process group and all):"
  for timeout_entry in "${timeouts[@]}"; do
    echo "    - ${timeout_entry}"
  done
fi

if [ "${failed}" -gt 0 ]; then
  echo
  echo "  failed tests:"
  for failure in "${failures[@]}"; do
    echo "    - ${failure}"
  done
fi
echo "======================================================"

if [ "${timed_out}" -gt 0 ]; then
  echo "${timed_out} test(s) TIMED OUT after ${test_timeout}s and were killed" >&2
fi
if [ "${failed}" -gt 0 ]; then
  echo "${failed} of ${discovered} test(s) failed" >&2
fi
if [ $((failed + timed_out)) -gt 0 ]; then
  exit 1
fi

echo "all ${passed} test(s) passed"
