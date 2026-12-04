#!/usr/bin/env bash
# The reprobuild Linux leg of runquota's downstream lane
# (scripts/downstream_lane.sh, which runs this inside the reprobuild checkout
# after relocking reprobuild's `runquota-src` flake input to the runquota
# revision under test).
#
# reprobuild's dev shell exports RUNQUOTA_SRC from `runquota-src`, and its
# config.nims prefers RUNQUOTA_SRC over a `../runquota` sibling, so inside that
# shell every compile below reads the runquota under test. The same shell puts
# `runquota-src.packages.<system>.default` -- runquotad and the runquota CLI,
# built by runquota's own package derivation -- on PATH, so the tests also talk
# to the daemon under test. The leg uses only reprobuild's own entry points:
#
#   1. it checks both of those facts in the shell, so the tests cannot quietly
#      run against reprobuild's own pin;
#   2. `scripts/build_apps.sh`, the body of reprobuild's `just bootstrap`,
#      builds the engine. The engine links reprobuild's RunQuota client
#      (`repro_runquota`) and through it runquota_client, _codec, _core, _ipc,
#      _process and _protocol. It is called directly rather than through
#      `just bootstrap` because bootstrap's guard skips when build/bin/repro is
#      newer than reprobuild's sources: it cannot know runquota changed;
#   3. that engine builds and runs, in one `repro build`, the `.#test#<name>`
#      target of every test in reprobuild's `repro_tests.nim` whose source
#      imports a runquota module (`runquota_*`) or the client
#      (`repro_runquota`). The set is read from the consumer tree on every run;
#   4. the build report must show each selected test executed exactly once,
#      launched, succeeded, exit code 0.
#
# What it does not run: the rest of reprobuild's suite (tests that import no
# runquota module), and its macOS leg. The Windows leg is
# scripts/downstream/reprobuild-windows.ps1.
set -euo pipefail

: "${RUNQUOTA_DOWNSTREAM_RESULTS:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_LOG_DIR:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_REV:?run me through scripts/downstream_lane.sh}"
: "${RUNQUOTA_DOWNSTREAM_INPUT:?run me through scripts/downstream_lane.sh}"
record() { echo "$1 $2" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"; echo "$1 $2"; }
LOG="$RUNQUOTA_DOWNSTREAM_LOG_DIR"
REV="$RUNQUOTA_DOWNSTREAM_REV"

[ -f repro_tests.nim ] || { record fail "reprobuild has no repro_tests.nim; the test table moved"; exit 1; }

# --- the tests that import runquota -------------------------------------------
# A test imports runquota when a non-comment line of its source is an import
# statement naming a `runquota_*` module or `repro_runquota`, or a continuation
# line of a bracketed or comma-continued import list that names one.
imports_runquota() {
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*(import|from|include|export)[[:space:]]/ { inimp = 1 }
    inimp && /(^|[^A-Za-z0-9_])(repro_runquota|runquota_[A-Za-z0-9_]+)($|[^A-Za-z0-9_])/ { found = 1; exit }
    inimp && !/[,\[][[:space:]]*$/ && !/^[[:space:]]*(import|from|include|export)[[:space:]]*$/ { inimp = 0 }
    END { exit found ? 0 : 1 }
  ' "$1"
}
selected=()
while IFS= read -r source; do
  [ -f "$source" ] || { record fail "repro_tests.nim names $source, which does not exist"; exit 1; }
  if imports_runquota "$source"; then
    selected+=("$(basename "$source" .nim)")
  fi
done < <(sed -n 's/^[[:space:]]*source: "\([^"]*\.nim\)",.*/\1/p' repro_tests.nim | sort -u)
if [ "${#selected[@]}" -eq 0 ]; then
  record fail "no test in reprobuild's repro_tests.nim imports a runquota module; the selection is broken"
  exit 1
fi
printf '%s\n' "${selected[@]}" >"$LOG/selected-tests.txt"
record pass "selected ${#selected[@]} reprobuild tests that import runquota"

# --- inside reprobuild's dev shell --------------------------------------------
in_shell() { nix develop "$PWD" --command "$@"; }

# What the relocked flake says runquota is: its source tree and its package.
# stderr goes to a log, never into the value (nix warns that the tree is dirty).
flake_attr() {
  nix eval --raw --impure --expr \
    "let f = (builtins.getFlake \"git+file://$PWD\").inputs.\"$RUNQUOTA_DOWNSTREAM_INPUT\"; in $1" \
    2>>"$LOG/flake-eval.log"
}
want_src="$(flake_attr 'f.outPath')" \
  || { record fail "reprobuild's flake input $RUNQUOTA_DOWNSTREAM_INPUT cannot be evaluated (see flake-eval.log)"; exit 1; }
# shellcheck disable=SC2016 # a Nix expression, expanded by nix
want_pkg="$(flake_attr 'f.packages.${builtins.currentSystem}.default.outPath')" \
  || { record fail "runquota's package cannot be evaluated through reprobuild's flake (see flake-eval.log)"; exit 1; }

# shellcheck disable=SC2016 # expanded inside the dev shell, on purpose
# Tagged lines: the shell's own hooks print to stdout before the command runs.
if in_shell bash -c 'printf "RUNQUOTA-LANE-SRC=%s\nRUNQUOTA-LANE-DAEMON=%s\n" "$RUNQUOTA_SRC" "$(command -v runquotad)"' \
    >"$LOG/shell-runquota.log" 2>"$LOG/shell-runquota.err"; then
  shell_src="$(sed -n 's/^RUNQUOTA-LANE-SRC=//p' "$LOG/shell-runquota.log")"
  shell_daemon="$(sed -n 's/^RUNQUOTA-LANE-DAEMON=//p' "$LOG/shell-runquota.log")"
else
  tail -40 "$LOG/shell-runquota.err" >&2
  first="$(grep -m1 -E 'Error: |error: ' "$LOG/shell-runquota.err" | sed 's/^[[:space:]>]*//' || true)"
  record fail "reprobuild's dev shell does not start against runquota $REV: ${first:-no error line} (see shell-runquota.err)"
  exit 1
fi
case "$shell_src" in
  "$want_src" | "$want_src/") record pass "reprobuild's dev shell exports RUNQUOTA_SRC from runquota $REV" ;;
  *) record fail "reprobuild's dev shell exports RUNQUOTA_SRC=$shell_src, not the relocked $want_src"; exit 1 ;;
esac
case "$shell_daemon" in
  "$want_pkg"/*) record pass "the runquotad on reprobuild's dev-shell PATH is built from runquota $REV ($want_pkg)" ;;
  *) record fail "the runquotad on reprobuild's dev-shell PATH is '$shell_daemon', not one from $want_pkg"; exit 1 ;;
esac

if in_shell bash ./scripts/build_apps.sh >"$LOG/build-apps.log" 2>&1; then
  record pass "reprobuild's engine builds against runquota $REV"
else
  tail -60 "$LOG/build-apps.log" >&2
  first="$(grep -m1 -E 'Error: |error: ' "$LOG/build-apps.log" || true)"
  record fail "reprobuild's engine does not build against runquota $REV: ${first:-no error line} (see build-apps.log)"
  exit 1
fi

report="$LOG/test-report.json"
rm -f "$report"
targets=()
for stem in "${selected[@]}"; do targets+=(".#test#$stem"); done
build_status=0
in_shell ./build/bin/repro build --tool-provisioning=path --daemon=off --no-runquota \
  --write-report="$report" "${targets[@]}" \
  >"$LOG/test-build.log" 2>&1 || build_status=$?
[ "$build_status" -eq 0 ] || tail -80 "$LOG/test-build.log" >&2
[ -f "$report" ] || { record fail "repro build wrote no report (exit $build_status; see test-build.log)"; exit 1; }

# One verdict per selected test, read from the report. jq comes from nixpkgs so
# the leg needs nothing the runner does not have besides nix.
# shellcheck disable=SC2016 # a jq program, not shell
verdicts="$(nix shell nixpkgs#jq --command jq -r --args '
  ($ARGS.positional) as $want
  | [.actions[] | select(.id | startswith("reprobuild.test_execute."))] as $runs
  | $want[] as $stem
  | ([$runs[] | select(.id == ("reprobuild.test_execute." + $stem))]) as $mine
  | if ($mine | length) != 1 then "fail \($stem): executed \($mine | length) times, expected once"
    elif ($mine[0].launched and $mine[0].status == "asSucceeded" and $mine[0].exitCode == 0)
    then "pass \($stem)"
    else "fail \($stem): launched=\($mine[0].launched) status=\($mine[0].status) exitCode=\($mine[0].exitCode)"
    end
' "$report" "${selected[@]}")" || { record fail "the build report $report could not be read"; exit 1; }
while IFS= read -r line; do
  record "${line%% *}" "reprobuild test ${line#* }"
done <<<"$verdicts"
if [ "$build_status" -ne 0 ]; then
  record fail "repro build of the selected tests exited $build_status (see test-build.log)"
  exit 1
fi
