#!/usr/bin/env bash
# runquota's downstream lane, Linux leg: build and test one consumer of
# runquota against THIS runquota revision.
#
#   scripts/downstream_lane.sh <consumer> [--consumer-dir DIR] [--runquota DIR]
#                              [--consumers-file FILE]
#   just test-downstream <consumer>
#
# reprobuild and CodeTracer compile runquota's libraries and pin runquota
# through a flake input (`.github/downstream-consumers` names each consumer,
# its repository, the ref the lane tests and that input). A consumer's own CI
# sees a runquota change only when someone moves the pin, after the change is
# already on runquota's `dev`. This lane moves it for one run:
#
#   1. refuse unless the runquota checkout and the consumer checkout carry no
#      uncommitted change to a tracked file -- the verdict is about ONE
#      committed runquota revision and ONE committed consumer revision;
#   2. `nix flake lock --override-input <input> git+file://<runquota>?rev=<HEAD>`
#      in the consumer -- or, when the consumer's input `follows` another
#      input's runquota (CodeTracer `dev`: `reprobuild/runquota-src`), the
#      input it follows -- then read the consumer's flake.lock back AND
#      evaluate the consumer's flake, and refuse unless both see exactly that
#      revision (an override nix did not apply must never pass as a tested
#      change);
#   3. check that runquota's own dependencies arrived with it: every input the
#      relocked runquota node locks for itself (not `follows`) must lock the
#      revision runquota's committed flake.lock locks for that input. This is
#      how nim-shm-lease reaches both consumers (reprobuild's SHM_LEASE_SRC is
#      `runquota-src.inputs.nim-shm-lease`), so no second override is needed,
#      and this step proves it rather than assuming it;
#   4. run the consumer's Linux leg (the table's fifth field) inside the
#      consumer checkout. A leg only drives the consumer's OWN entry points --
#      its dev shell, its recipes, its build graph -- so nothing here restates
#      how a consumer builds;
#   5. restore the consumer's flake.lock, whatever happened;
#   6. print `TEST-COUNTS: executed=N passed=N failed=N skipped=0` over the
#      lane's checks and the leg's, and exit non-zero on any failure. There is
#      no skip: a consumer that cannot be built or tested here is a failure.
#
# Every other input of the consumer stays at the consumer's own pin, so a red
# lane says "this runquota revision breaks that consumer at that revision":
# the consumer must move with runquota, or the change must not land as it is.
#
# Legs get, in the environment:
#   RUNQUOTA_DOWNSTREAM_DIR      the runquota checkout under test
#   RUNQUOTA_DOWNSTREAM_REV      its HEAD, which the consumer now locks
#   RUNQUOTA_DOWNSTREAM_INPUT    the consumer flake input that carries it
#   RUNQUOTA_DOWNSTREAM_RESULTS  append `pass <check>` / `fail <check>` lines
#   RUNQUOTA_DOWNSTREAM_LOG_DIR  a directory for logs and reports worth keeping
#
# The Windows leg is scripts/downstream_lane_windows.ps1 (no Nix there). The
# rule both implement: docs/ci.md, "The downstream lane".
set -euo pipefail

LANE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  echo "usage: $0 <consumer> [--consumer-dir DIR] [--runquota DIR] [--consumers-file FILE]" >&2
  exit 2
}
die() { echo "downstream-lane: $*" >&2; exit 1; }

[ $# -ge 1 ] || usage
consumer="$1"
shift
consumer_dir=""
runquota_dir="$LANE_ROOT"
table="$LANE_ROOT/.github/downstream-consumers"
while [ $# -gt 0 ]; do
  case "$1" in
    --consumer-dir) [ $# -ge 2 ] || usage; consumer_dir="$2"; shift 2 ;;
    --runquota) [ $# -ge 2 ] || usage; runquota_dir="$2"; shift 2 ;;
    --consumers-file) [ $# -ge 2 ] || usage; table="$2"; shift 2 ;;
    *) usage ;;
  esac
done

for tool in git nix; do
  command -v "$tool" >/dev/null || die "'$tool' is not on PATH"
done

# --- the consumer's row -------------------------------------------------------
[ -f "$table" ] || die "no consumer table at $table"
row=""
while read -r name repository ref input leg windows_leg extra; do
  case "$name" in ''|'#'*) continue ;; esac
  [ "$name" = "$consumer" ] || continue
  [ -n "${windows_leg:-}" ] && [ -z "${extra:-}" ] || die "malformed row for '$consumer' in $table (want 6 fields)"
  row="$repository $ref $input $leg"
done <"$table"
[ -n "$row" ] || die "'$consumer' is not a consumer declared in $table"
read -r repository ref input leg <<<"$row"
case "$leg" in /*) ;; *) leg="$LANE_ROOT/$leg" ;; esac
[ -f "$leg" ] || die "the Linux leg for '$consumer' ($leg) does not exist"

# --- the checkouts ------------------------------------------------------------
[ -f "$runquota_dir/runquota.nimble" ] || die "$runquota_dir is not a runquota checkout (no runquota.nimble)"
runquota_dir="$(cd "$runquota_dir" && pwd)"
[ -n "$consumer_dir" ] || consumer_dir="$runquota_dir/../$consumer"
if ! git -C "$consumer_dir" rev-parse --show-toplevel >/dev/null 2>&1; then
  die "no $consumer checkout at $consumer_dir. Clone it first:
  git clone --branch $ref https://github.com/$repository.git $consumer_dir"
fi
consumer_dir="$(cd "$consumer_dir" && pwd)"

tracked_changes() { git -C "$1" status --porcelain --untracked-files=no; }
if [ -n "$(tracked_changes "$runquota_dir")" ]; then
  tracked_changes "$runquota_dir" >&2
  die "the runquota checkout $runquota_dir has uncommitted changes. The lane tests a committed revision; commit them first."
fi
if [ -n "$(tracked_changes "$consumer_dir")" ]; then
  tracked_changes "$consumer_dir" >&2
  die "the $consumer checkout $consumer_dir has uncommitted changes. The lane tests the consumer at a committed revision."
fi
[ -f "$consumer_dir/flake.lock" ] || die "$consumer_dir has no flake.lock, so it does not pin runquota through a flake input"

rev="$(git -C "$runquota_dir" rev-parse HEAD)"
consumer_rev="$(git -C "$consumer_dir" rev-parse HEAD)"
echo "downstream-lane: runquota $rev ($runquota_dir)"
echo "downstream-lane: $consumer $repository@$consumer_rev (tested ref: $ref; flake input: $input)"

work="$(mktemp -d "${TMPDIR:-/tmp}/runquota-downstream.XXXXXX")"
results="$work/results"
: >"$results"
log_dir="${RUNQUOTA_DOWNSTREAM_LOG_DIR:-$runquota_dir/build/downstream/$consumer}"
mkdir -p "$log_dir"
log_dir="$(cd "$log_dir" && pwd)"
cp "$consumer_dir/flake.lock" "$work/flake.lock.orig"

# Restore the consumer's lock and print the counts on every exit path.
finish() {
  local status=$?
  cp "$work/flake.lock.orig" "$consumer_dir/flake.lock"
  local passed failed
  passed="$(grep -c '^pass ' "$results" || true)"
  failed="$(grep -c '^fail ' "$results" || true)"
  if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
    failed=1
    echo "fail the lane stopped with status $status before recording a failed check" >>"$results"
  fi
  echo "downstream-lane: checks for $consumer against runquota $rev:"
  sed 's/^/  /' "$results"
  echo "TEST-COUNTS: executed=$((passed + failed)) passed=$passed failed=$failed skipped=0"
  rm -rf "$work"
  if [ "$failed" -gt 0 ]; then exit 1; fi
  exit "$status"
}
trap finish EXIT
# A lane stopped by a signal (a job cancelled or timed out, a watchdog) has
# not passed: without this, bash runs `finish` with the status of the last
# command that completed and the lane reported `failed=0` for a run it never
# finished (seen 2026-12-04 when a hung reprobuild test build was killed).
interrupted() {
  echo "fail the lane was interrupted by SIG$1 before it finished" >>"$results"
  exit $((128 + $2))
}
trap 'interrupted TERM 15' TERM
trap 'interrupted INT 2' INT
trap 'interrupted HUP 1' HUP

# --- relock and verify --------------------------------------------------------
# A Nix expression that resolves a consumer root input to its lock node, through
# `follows` (a list path from the root) as often as it takes. Used against the
# lock file named by $1; prints the node id.
#
# WHICH INPUT IS RELOCKED. The table names the consumer's runquota input, but
# the consumer may not pin runquota there itself: CodeTracer `dev` declares
# `runquota.follows = "reprobuild/runquota-src"`. Overriding `runquota` then
# writes a lock entry that every evaluation discards, because flake.nix still
# says `follows` (measured 2026-12-04, nix 2.34.8: the lock read back the new
# revision while `getFlake` still evaluated the old one). So the lane relocks
# the input the consumer's COMMITTED lock resolves the name to -- the input
# itself, or the path it follows -- and then checks the result by evaluation,
# not only by reading the lock.
resolve_expr() {
  echo "
    let
      lock = builtins.fromJSON (builtins.readFile \"$1\");
      step = id: name:
        let r = lock.nodes.\${id}.inputs.\${name} or (throw \"the lock has no input '\${name}' under node '\${id}'\");
        in if builtins.isList r then resolve r else r;
      resolve = path: builtins.foldl' step lock.root path;
    in"
}
target="$(nix eval --impure --raw --expr "
  $(resolve_expr "$work/flake.lock.orig")
    let r = lock.nodes.\${lock.root}.inputs.\"$input\" or (throw \"the consumer's flake.lock has no input named '$input'\");
    in if builtins.isList r then builtins.concatStringsSep \"/\" r else \"$input\"
" 2>"$work/eval.log")" || {
  cat "$work/eval.log" >&2
  echo "fail the consumer's flake.lock does not resolve an input named '$input'" >>"$results"
  exit 1
}
[ "$target" = "$input" ] || echo "downstream-lane: $consumer's '$input' follows '$target'; relocking '$target'"

# A shallow runquota checkout -- what actions/checkout makes by default
# (fetch-depth 1) -- is refused by nix's git fetcher unless the flake ref says
# `shallow=1`. The source tree and the locked rev are the same either way.
runquota_ref="git+file://$runquota_dir?rev=$rev"
if [ "$(git -C "$runquota_dir" rev-parse --is-shallow-repository)" = true ]; then
  runquota_ref="$runquota_ref&shallow=1"
fi
if ! (cd "$consumer_dir" && nix flake lock --override-input "$target" "$runquota_ref") >"$work/lock.log" 2>&1; then
  cat "$work/lock.log" >&2
  echo "fail nix flake lock --override-input $target $runquota_ref" >>"$results"
  exit 1
fi
node="$(nix eval --impure --raw --expr "
  $(resolve_expr "$consumer_dir/flake.lock")
    resolve [ \"$input\" ]
" 2>"$work/eval.log")" || node=""
locked=""
[ -n "$node" ] && locked="$(nix eval --impure --raw --expr "
  (builtins.fromJSON (builtins.readFile \"$consumer_dir/flake.lock\")).nodes.\"$node\".locked.rev or \"<no rev>\"
" 2>>"$work/eval.log")"
if [ "$locked" != "$rev" ]; then
  cat "$work/lock.log" "$work/eval.log" >&2
  echo "fail the consumer's flake input '$input' locks ${locked:-<unresolvable>} after the relock, not $rev" >>"$results"
  exit 1
fi
echo "pass $consumer's flake input '$input' locks $rev" >>"$results"
# What an evaluation of the consumer's flake sees, which is what its builds
# and shells will see. stderr to a log: nix warns that the tree is dirty.
seen="$(nix eval --impure --raw --expr \
  "(builtins.getFlake \"git+file://$consumer_dir\").inputs.\"$input\".rev" \
  2>"$work/eval.log")" || seen="<eval failed: $(tail -5 "$work/eval.log")>"
if [ "$seen" != "$rev" ]; then
  echo "fail $consumer's flake, evaluated, carries runquota $seen as '$input', not $rev" >>"$results"
  exit 1
fi
echo "pass $consumer's flake, evaluated, carries runquota $rev as '$input'" >>"$results"

# runquota's own dependencies, as the relocked consumer lock carries them,
# against runquota's COMMITTED flake.lock. One line per input the runquota node
# locks for itself: `ok <name> <rev>` or `bad <name> <consumer rev> <runquota rev>`.
git -C "$runquota_dir" show HEAD:flake.lock >"$work/runquota.flake.lock" \
  || die "runquota $rev has no committed flake.lock"
deps="$(nix eval --impure --raw --expr "
  let
    con = builtins.fromJSON (builtins.readFile \"$consumer_dir/flake.lock\");
    own = builtins.fromJSON (builtins.readFile \"$work/runquota.flake.lock\");
    rq = con.nodes.\"$node\";
    ownInputs = own.nodes.\${own.root}.inputs;
    revOf = lock: id: lock.nodes.\${id}.locked.rev or null;
    line = name:
      let
        c = rq.inputs.\${name};
        o = ownInputs.\${name} or null;
      in
        if !(builtins.isString c) then \"\"
        else if !(builtins.isString o) then \"bad \${name} \${toString (revOf con c)} <not-in-runquota-lock>\\n\"
        else if revOf con c == revOf own o then \"ok \${name} \${toString (revOf own o)}\\n\"
        else \"bad \${name} \${toString (revOf con c)} \${toString (revOf own o)}\\n\";
  in
    builtins.concatStringsSep \"\" (map line (builtins.attrNames (rq.inputs or { })))
" 2>"$work/eval.log")" || {
  cat "$work/eval.log" >&2
  echo "fail the relocked '$input' node's own inputs cannot be read from the consumer's flake.lock" >>"$results"
  exit 1
}
while read -r verdict dep got want; do
  [ -n "${verdict:-}" ] || continue
  if [ "$verdict" = ok ]; then
    echo "pass $consumer's '$input' carries runquota's own '$dep' at runquota's pin $got" >>"$results"
  else
    echo "fail $consumer's '$input' carries runquota's '$dep' at $got, but runquota $rev locks $want" >>"$results"
  fi
done <<<"$deps"
if grep -q '^fail ' "$results"; then exit 1; fi

# --- the leg ------------------------------------------------------------------
leg_status=0
(
  cd "$consumer_dir"
  export RUNQUOTA_DOWNSTREAM_DIR="$runquota_dir"
  export RUNQUOTA_DOWNSTREAM_REV="$rev"
  export RUNQUOTA_DOWNSTREAM_INPUT="$input"
  export RUNQUOTA_DOWNSTREAM_RESULTS="$results"
  export RUNQUOTA_DOWNSTREAM_LOG_DIR="$log_dir"
  bash "$leg"
) || leg_status=$?
if [ "$leg_status" -ne 0 ]; then
  echo "fail the $consumer leg exited $leg_status" >>"$results"
elif ! grep -qv "^pass $consumer's " "$results"; then
  echo "fail the $consumer leg recorded no check" >>"$results"
fi
