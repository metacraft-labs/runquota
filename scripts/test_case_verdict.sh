#!/usr/bin/env bash
#
# Reads what ONE test binary printed and says which cases it ran.
#
#   scripts/test_case_verdict.sh <captured stdout+stderr of one test binary>
#
# WHY THIS EXISTS. A test binary's exit status says only that nothing failed.
# It does not say that anything RAN. A test file whose whole body sits under
# `when defined(linux):` compiles everywhere else to a program with no suite
# and no case, prints nothing and exits 0; the runner used to count that as a
# pass, and four macOS "passes" were found that way only because somebody
# counted `[OK]` lines by hand. And a case that called `skip()` inside a binary
# that exits 0 never reached the summary at all, which therefore printed
# `skipped: 0` beside 54 skipped cases on Windows. The rule this script
# enforces: a binary that exits 0 having reported no case fails; skipped
# CASES are counted and listed with their reasons; a skipped case that
# printed no reason line (`SKIPPED: `, `CAPABILITY: ` or `skip: `) fails, and
# so does a case that printed `SKIPPED: ` and then reported `[OK]`.
#
# WHAT IT READS. The console formatter of `std/unittest`, which prints one
# result line per case after everything the case itself printed:
#
#     [Suite] <suite name>
#       [OK] <case name>
#       [FAILED] <case name>
#       [SKIPPED] <case name>
#
# (`lib/pure/unittest.nim`, `ConsoleOutputFormatter.testEnded`:
# https://github.com/nim-lang/Nim/blob/v2.2.4/lib/pure/unittest.nim). A
# line is a result line only when the marker is its first non-blank text, so a
# test that echoes the word `[OK]` in the middle of a message is not counted.
# ANSI colour sequences are stripped first: `NIMTEST_COLOR=always` colours the
# markers even when the output is not a terminal.
#
# WHAT A SKIP MUST CARRY. A skipped case has to say why, on a line of its own
# that it prints before its `[SKIPPED]` line, starting with one of
#
#     SKIPPED: <reason>        (tests/support/reasoned_skip.nim prints this)
#     CAPABILITY: <record>     (a platform capability record)
#     skip: <reason>
#
# A reason line belongs to the case whose result line comes next, so a reason
# printed by one case is never credited to another.
#
# WHAT IS A VIOLATION. Each one is printed as a `violation` line and makes the
# exit status 1:
#
#   * no case ran: no `[OK]`, `[FAILED]` or `[SKIPPED]` line at all. A file
#     that is single-platform by nature still runs a case elsewhere, a skipped
#     one carrying its capability record (`platformUnavailable` in
#     `tests/support/reasoned_skip.nim`), so this never needs an allow-list;
#   * a skipped case with no reason line;
#   * a case that printed `SKIPPED:` and still reported `[OK]`. `SKIPPED:`
#     announces that the CASE did not run, so `[OK]` after it is a pass for a
#     clause that never executed. A case that skips one clause of several says
#     so in another form (`SKIPPED (the reclaimed cgroup check only): ...`),
#     which this rule leaves alone.
#
# OUTPUT, one record per line, for `scripts/run_tests.sh` to read:
#
#     cases<TAB><ok><TAB><failed><TAB><skipped>
#     skipped-case<TAB><case name><TAB><reason>
#     violation<TAB><text>
#
# Exit status: 0 no violation, 1 at least one, 2 the log cannot be read.

set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <test output log>" >&2
  exit 2
fi
log="$1"
if [ ! -r "${log}" ]; then
  echo "$0: cannot read ${log}" >&2
  exit 2
fi

# PLAIN BASH, NO awk OR coreutils: the `repro test` edges run this through
# `scripts/run_test_binary.sh` with only the tools `repro.nim` declares on
# PATH, and bash is one of them on every platform.
ok=0
failed=0
skipped=0
reason=""
announced_skip=""
violations=0
ansi_re=$'^(.*)\033\\[[0-9;]*[A-Za-z](.*)$'
reason_re='^(SKIPPED|CAPABILITY|skip):[[:space:]]*(.*)$'

violation() {
  printf 'violation\t%s\n' "$1"
  violations=$((violations + 1))
}

# The text after a result marker: the case's name.
case_name() {
  local name="${trimmed#"$1"}"
  printf '%s' "${name#"${name%%[![:space:]]*}"}"
}

while IFS= read -r line || [ -n "${line}" ]; do
  line="${line%$'\r'}" # a Windows binary ends its lines with CRLF
  while [[ ${line} =~ ${ansi_re} ]]; do
    line="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  done
  trimmed="${line#"${line%%[![:space:]]*}"}"
  case "${trimmed}" in
  "[OK]"*)
    ok=$((ok + 1))
    if [ -n "${announced_skip}" ]; then
      violation "case \"$(case_name "[OK]")\" printed \"SKIPPED: ${announced_skip}\" and still reported [OK]; a case whose clause did not run must skip, not pass"
    fi
    reason=""
    announced_skip=""
    ;;
  "[FAILED]"*)
    failed=$((failed + 1))
    reason=""
    announced_skip=""
    ;;
  "[SKIPPED]"*)
    skipped=$((skipped + 1))
    name="$(case_name "[SKIPPED]")"
    if [ -z "${reason}" ]; then
      violation "case \"${name}\" skipped without a reason line (SKIPPED: / CAPABILITY: / skip:)"
    fi
    printf 'skipped-case\t%s\t%s\n' "${name}" "${reason}"
    reason=""
    announced_skip=""
    ;;
  *)
    if [[ ${trimmed} =~ ${reason_re} ]] && [ -n "${BASH_REMATCH[2]}" ]; then
      text="${BASH_REMATCH[2]}"
      reason="${reason:+${reason}; }${text}"
      if [ "${BASH_REMATCH[1]}" = "SKIPPED" ]; then
        announced_skip="${text}"
      fi
    fi
    ;;
  esac
done <"${log}"

printf 'cases\t%d\t%d\t%d\n' "${ok}" "${failed}" "${skipped}"
if [ $((ok + failed + skipped)) -eq 0 ]; then
  violation "no test case ran: no [OK], [FAILED] or [SKIPPED] line; a file that cannot run here must still run one case that skips with its capability record"
fi
if [ "${violations}" -gt 0 ]; then
  exit 1
fi
exit 0
