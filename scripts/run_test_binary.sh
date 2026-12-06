#!/usr/bin/env bash
#
# Runs ONE test binary for a `repro test` edge and judges what it ran.
#
#   scripts/run_test_binary.sh <test binary>
#
# WHY. The `runquota.test_execute.<name>` edges in `repro.nim` used to run
# `timeout --kill-after=10 600 <binary> </dev/null` and pass on exit 0 --
# the same judgement `scripts/run_tests.sh` used to make, and wrong the same
# way: a test file guarded whole by `when defined(linux):` exits 0 with no
# case on every other OS, and a skipped case was never reported. This keeps
# the edge's bound, its kill grace and its closed stdin, prints the binary's
# output, and then hands it to `scripts/test_case_verdict.sh`, whose header
# has the rules.
#
# Exit status: the binary's when it failed (124/137 when `timeout` ended it),
# else 1 when the verdict found a violation, else 0.
#
# Only bash and `timeout` are needed, the tools `repro.nim` already declares
# for these edges: the log is written and printed by bash itself.

set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <test binary>" >&2
  exit 2
fi
binary="$1"
here="${0%/*}"
[ "${here}" = "$0" ] && here="."
# The bash this runs in, for a test that needs one (`scripts/test_bash.sh`).
# shellcheck source=scripts/test_bash.sh
. "${here}/test_bash.sh"

log="${TMPDIR:-/tmp}/runquota-test-output.$$.${RANDOM}.log"
trap 'rm -f -- "${log}"' EXIT

status=0
timeout --kill-after=10 600 "${binary}" </dev/null >"${log}" 2>&1 || status=$?

while IFS= read -r line || [ -n "${line}" ]; do
  printf '%s\n' "${line}"
done <"${log}"

verdict_status=0
bash "${here}/test_case_verdict.sh" "${log}" || verdict_status=$?

if [ "${status}" -ne 0 ]; then
  exit "${status}"
fi
exit "${verdict_status}"
