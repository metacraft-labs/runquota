#!/usr/bin/env bash
# The CodeTracer Linux leg of runquota's downstream lane
# (scripts/downstream_lane.sh, which runs this inside the codetracer checkout
# after relocking CodeTracer's `runquota` flake input to the runquota revision
# under test).
#
# It runs CodeTracer's own `just test-nix-package-ct-test-run`
# (ci/test/nix-package-ct-test-run.sh) in CodeTracer's dev shell. That recipe
# builds the `bin/` slice of CodeTracer's Nix package from CodeTracer's flake,
# whose `ct` and `ct-test` derivations compile `runquota_process` from
# `RUNQUOTA_SRC = inputs.runquota` (nix/packages/default.nix): every process
# `ct test` launches goes through it (src/ct_test/process_exec.nim). It then
# runs `ct test run` from that package on committed fixtures, so the leg exercises runquota_process's
# launch, output capture and exit-status decoding end to end, not only its
# compile.
#
# Before building, it checks that the flake CodeTracer's recipe evaluates
# (the dirty checkout, `git+file://...?submodules=1`) really carries the
# relocked runquota, so the package cannot quietly come from the old pin.
#
# What it does not run: CodeTracer's `test-ct-test-incremental` and
# `test-ct-test-certificates` lanes, which compile runquota from a
# `../runquota` SIBLING checkout together with about ten other siblings at
# CodeTracer's pins; provisioning those is CodeTracer's own CI's job. The
# Windows leg is scripts/downstream/codetracer-windows.ps1.
set -euo pipefail

: "${RUNQUOTA_DOWNSTREAM_RESULTS:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_LOG_DIR:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_REV:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_INPUT:?run me through scripts/downstream_lane.sh}"
record() { echo "$1 $2" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"; echo "$1 $2"; }
LOG="$RUNQUOTA_DOWNSTREAM_LOG_DIR"

# stderr goes to a log, never into the value: nix warns that the relocked tree
# is dirty, and that warning must not be compared with the revision.
seen="$(nix eval --impure --raw --expr \
  "(builtins.getFlake \"git+file://$PWD?submodules=1\").inputs.\"$RUNQUOTA_DOWNSTREAM_INPUT\".rev" \
  2>"$LOG/flake-runquota-rev.log")" \
  || seen="<eval failed: $(cat "$LOG/flake-runquota-rev.log")>"
if [ "$seen" != "$RUNQUOTA_DOWNSTREAM_REV" ]; then
  record fail "CodeTracer's flake (as its package recipe evaluates it) carries runquota $seen, not $RUNQUOTA_DOWNSTREAM_REV"
  exit 1
fi
record pass "CodeTracer's flake, as its package recipe evaluates it, carries runquota $RUNQUOTA_DOWNSTREAM_REV"

system="$(nix eval --impure --raw --expr builtins.currentSystem)"
log="$LOG/nix-package-ct-test-run.log"
status=0
nix develop "$PWD#devShells.$system.default" --command just test-nix-package-ct-test-run \
  >"$log" 2>&1 || status=$?
# The recipe prints one `ok   <check>` per check it passed and stops at the
# first `FAIL:`; count both so the lane's TEST-COUNTS covers them.
# `|| true`: no `ok` line at all (the package did not build) is not an error
# of this step; the status check below records the failure by name.
{ grep -E '^ok   ' "$log" || true; } | sed 's/^ok   /CodeTracer: /' | while IFS= read -r line; do
  record pass "$line"
done
if [ "$status" -ne 0 ]; then
  tail -80 "$log" >&2
  failure="$(grep -m1 -E '^FAIL|Error: ' "$log" || echo "just test-nix-package-ct-test-run exited $status")"
  record fail "CodeTracer: $failure (see nix-package-ct-test-run.log)"
  exit 1
fi
grep -qE '^ok   ' "$log" || { record fail "CodeTracer: the recipe passed without reporting a check"; exit 1; }
