#!/usr/bin/env bash
# The downstream lane hands a consumer THIS runquota revision, with runquota's
# own dependency pins, and only through the consumer's own flake input.
#
# WHY. scripts/downstream_lane.sh tests runquota's consumers (reprobuild,
# CodeTracer) against a runquota change by relocking the consumer flake input
# that carries runquota (`nix flake lock --override-input`) and then running
# the consumer's own entry points. If the relock silently did nothing -- a
# renamed input, an override nix ignores -- the lane would build the consumer
# against the runquota it already pins and report green for a change it never
# saw. The lane also claims that runquota's own source dependency
# (nim-shm-lease) arrives with it through the nested lock, and checks that
# claim on every run. This test proves both on a consumer small enough to
# evaluate in seconds, and the refusals that keep the lane's verdict attached
# to one committed runquota revision (docs/ci.md, "The downstream lane").
#
# WHAT IT CHECKS, against a throwaway runquota repository (a flake that locks
# a dependency `nim-shm-lease`) and a throwaway consumer whose flake input
# names the runquota repository's PREVIOUS commit, which locked an older
# dependency revision:
#   1. the lane passes, its leg sees the runquota HEAD (rev and tree content)
#      and the dependency revision runquota HEAD's committed flake.lock locks,
#      not the one the consumer's old pin carried; it prints TEST-COUNTS with
#      failed=0; the same holds from a shallow runquota clone, which is what
#      CI's actions/checkout makes;
#   2. the consumer's flake.lock is restored byte for byte and the consumer
#      checkout is clean afterwards;
#   3. a failing leg fails the lane, with failed>=1 in TEST-COUNTS, and so
#      does a leg that exits non-zero without recording a failed check, and a
#      leg that records no check at all; a relock that `nix flake lock`
#      reports as done but that left the lock as it was is refused by the
#      lane's read-back of the lock; a
#      consumer whose runquota input `follows` another input's (as CodeTracer
#      `dev` follows `reprobuild/runquota-src`) gets the followed input
#      relocked, and the lane checks the result by evaluating the flake; a
#      lane killed by a signal mid-leg reports a failure, not failed=0;
#   4. a consumer table naming an input the consumer's flake does not have is
#      refused by name, and a consumer that pins runquota's dependency itself
#      at another revision is reported by the dependency check;
#   5. an uncommitted runquota change, a dirty consumer, a missing consumer
#      checkout and a row without a Windows leg are each refused before
#      anything is relocked.
#
# MOCK JUSTIFICATION. The consumer and the runquota repository are synthetic.
# This test is about the substitution mechanism alone; building the real
# consumers takes hours and is what the lane itself does in CI
# (.github/workflows/downstream.yml). The real lane script, the real
# `nix flake lock` and the real `nix eval` run everywhere except in one case
# (3e): there a `nix` wrapper on PATH turns `nix flake lock` into a no-op that
# exits 0, because a real nix that reports an override it did not apply
# cannot be produced on demand, and that is exactly the failure the lane's
# read-back of the lock exists to catch. Every other nix call in that case
# goes to the real nix.
set -euo pipefail

# THIS TESTS THE LINUX LEG (`scripts/downstream_lane.sh`), which relocks a
# Nix consumer and evaluates it; the Windows leg
# (`scripts/downstream_lane_windows.ps1`) uses no Nix and is not tested here.
# A Windows host has no Nix, so there this is a capability record in the
# shape `tests/support/reasoned_skip.nim` gives every platform gap, not a
# failure, and it comes before anything is created. Everywhere else a
# missing `nix` is a broken dev shell, and fails below.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    if ! command -v nix >/dev/null; then
      echo "CAPABILITY: nix = unavailable on windows (this tests the Linux downstream leg's Nix relock; the Windows leg needs no Nix)"
      echo "test_downstream_lane_substitutes_runquota: SKIPPED (no nix on Windows)"
      exit 0
    fi
    ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANE="$ROOT/scripts/downstream_lane.sh"
# The physical path: on macOS `TMPDIR` under `nix develop` is
# `/tmp/nix-shell.*`, `/tmp` is a symlink to `/private/tmp`, and Nix refuses a
# `git+file` input whose path goes through a symlink, so the synthetic
# consumer's flake did not evaluate. `scripts/run_tests.sh` resolves its own
# scratch root the same way.
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/runquota-downstream-test.XXXXXX")" && pwd -P)"
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); echo "ok   $*"; }

for tool in nix git; do
  command -v "$tool" >/dev/null || fail "'$tool' is not on PATH; run this from the dev shell"
done
[ -f "$LANE" ] || fail "the lane script $LANE does not exist"

gitc() { git -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false "$@"; }
lock() { (cd "$1" && nix flake lock >/dev/null 2>&1) || fail "could not lock $1"; }

# --- a synthetic nim-shm-lease with two commits --------------------------------
DEP="$WORK/nim-shm-lease"
mkdir -p "$DEP"
echo dep-old >"$DEP/marker"
git -C "$DEP" init -q
gitc -C "$DEP" add -A
gitc -C "$DEP" commit -qm old
DEP_OLD="$(git -C "$DEP" rev-parse HEAD)"
echo dep-new >"$DEP/marker"
gitc -C "$DEP" commit -qam new
DEP_NEW="$(git -C "$DEP" rev-parse HEAD)"

# --- a synthetic runquota: OLD locks DEP_OLD, NEW locks DEP_NEW ----------------
RQ="$WORK/runquota"
mkdir -p "$RQ/src"
touch "$RQ/runquota.nimble"
write_rq_flake() {
  cat >"$RQ/flake.nix" <<NIX
{
  inputs.nim-shm-lease = { url = "git+file://$DEP?rev=$1"; flake = false; };
  outputs = { self, nim-shm-lease }: { };
}
NIX
}
echo old >"$RQ/src/marker"
write_rq_flake "$DEP_OLD"
git -C "$RQ" init -q
gitc -C "$RQ" add -A
lock "$RQ"
gitc -C "$RQ" add -A
gitc -C "$RQ" commit -qm old
OLD_REV="$(git -C "$RQ" rev-parse HEAD)"
echo new >"$RQ/src/marker"
write_rq_flake "$DEP_NEW"
rm "$RQ/flake.lock"
lock "$RQ"
gitc -C "$RQ" add -A
gitc -C "$RQ" commit -qm new
NEW_REV="$(git -C "$RQ" rev-parse HEAD)"

# --- a synthetic consumer pinning the OLD revision ------------------------------
# It reads runquota's dependency through the runquota input's nested lock, as
# reprobuild does (`runquota-src.inputs.nim-shm-lease`).
make_consumer() { # <dir> <extra flake inputs>
  mkdir -p "$1"
  cat >"$1/flake.nix" <<EOF
{
  inputs.runquota-src.url = "git+file://$RQ?rev=$OLD_REV";
  $2
  outputs = { self, runquota-src, ... }: {
    rqRev = runquota-src.rev;
    rqMarker = builtins.readFile "\${runquota-src}/src/marker";
    depRev = runquota-src.inputs.nim-shm-lease.rev;
  };
}
EOF
  git -C "$1" init -q
  gitc -C "$1" add flake.nix
  lock "$1"
  gitc -C "$1" add flake.lock
  gitc -C "$1" commit -qm consumer
}
CON="$WORK/consumer"
make_consumer "$CON" ""
LOCK_BEFORE="$(cksum <"$CON/flake.lock")"

# The leg the lane runs inside the consumer. It records what it saw.
LEG="$WORK/leg.sh"
cat >"$LEG" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# A leg that exits non-zero having recorded only a pass (3c), and one that
# records nothing at all (3d).
if [ -n "${LEG_EXIT_ONLY:-}" ]; then
  echo "pass a check before the leg failed" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"
  exit "$LEG_EXIT_ONLY"
fi
[ "${LEG_SILENT:-0}" = 1 ] && exit 0
rev="$(nix eval --raw .#rqRev)"
marker="$(nix eval --raw .#rqMarker)"
dep="$(nix eval --raw .#depRev)"
printf '%s %s %s\n' "$rev" "$marker" "$dep" >"$LEG_SAW"
if [ "$rev" = "$RUNQUOTA_DOWNSTREAM_REV" ]; then
  echo "pass consumer evaluates the runquota under test" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"
else
  echo "fail consumer evaluates $rev, not $RUNQUOTA_DOWNSTREAM_REV" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"
fi
[ "${LEG_FORCE_FAIL:-0}" = 1 ] && { echo "fail forced leg failure" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"; exit 1; }
exit 0
EOF
chmod +x "$LEG"
TABLE="$WORK/consumers"
echo "synthetic example/synthetic dev runquota-src $LEG $WORK/leg.ps1" >"$TABLE"
export LEG_SAW="$WORK/saw"
export RUNQUOTA_DOWNSTREAM_LOG_DIR="$WORK/logs"

run_lane() {
  bash "$LANE" synthetic --consumers-file "$TABLE" --consumer-dir "${1:-$CON}" --runquota "${2:-$RQ}"
}

# 1. substitution
out="$(run_lane 2>&1)" || { echo "$out" >&2; fail "the lane failed on a consumer it can substitute"; }
read -r saw_rev saw_marker saw_dep <"$LEG_SAW"
[ "$saw_rev" = "$NEW_REV" ] || fail "the consumer saw runquota $saw_rev, not the HEAD $NEW_REV"
[ "$saw_marker" = new ] || fail "the consumer read runquota content '$saw_marker', not HEAD's 'new'"
ok "the consumer evaluated runquota HEAD ($NEW_REV), not its pinned $OLD_REV"
[ "$saw_dep" = "$DEP_NEW" ] || fail "the consumer's runquota carries nim-shm-lease $saw_dep, not runquota HEAD's pin $DEP_NEW"
grep -q "^  pass synthetic's 'runquota-src' carries runquota's own 'nim-shm-lease' at runquota's pin $DEP_NEW$" <<<"$out" \
  || { echo "$out" >&2; fail "the lane did not record that runquota's own nim-shm-lease pin arrived"; }
ok "runquota's own nim-shm-lease pin ($DEP_NEW) arrives through the nested lock, and the lane checks it"
grep -Eq '^TEST-COUNTS: executed=[1-9][0-9]* passed=[1-9][0-9]* failed=0 skipped=0$' <<<"$out" \
  || { echo "$out" >&2; fail "no TEST-COUNTS line with failed=0"; }
ok "the lane prints TEST-COUNTS with failed=0"

# 1b. a shallow runquota checkout, which is what CI's actions/checkout makes
RQS="$WORK/runquota-shallow"
git clone -q --depth 1 "file://$RQ" "$RQS"
[ "$(git -C "$RQS" rev-parse --is-shallow-repository)" = true ] || fail "the control clone $RQS is not shallow"
out="$(run_lane "$CON" "$RQS" 2>&1)" || { echo "$out" >&2; fail "the lane failed on a shallow runquota checkout"; }
read -r saw_rev saw_marker saw_dep <"$LEG_SAW"
[ "$saw_rev" = "$NEW_REV" ] && [ "$saw_marker" = new ] && [ "$saw_dep" = "$DEP_NEW" ] \
  || fail "from a shallow runquota checkout the consumer saw $saw_rev/'$saw_marker'/$saw_dep"
ok "a shallow runquota checkout (CI's actions/checkout) is substituted too"

# 2. restoration
[ "$(cksum <"$CON/flake.lock")" = "$LOCK_BEFORE" ] || fail "the consumer's flake.lock was not restored"
[ -z "$(git -C "$CON" status --porcelain)" ] || fail "the consumer checkout is dirty after the lane"
ok "the consumer's flake.lock is restored and its checkout is clean"

# 3. a failing leg fails the lane
if out="$(LEG_FORCE_FAIL=1 run_lane 2>&1)"; then
  echo "$out" >&2; fail "a failing leg did not fail the lane"
fi
grep -Eq '^TEST-COUNTS: executed=[0-9]+ passed=[0-9]+ failed=[1-9][0-9]* skipped=0$' <<<"$out" \
  || { echo "$out" >&2; fail "a failing leg was not counted as failed"; }
[ "$(cksum <"$CON/flake.lock")" = "$LOCK_BEFORE" ] || fail "flake.lock not restored after a failing leg"
ok "a failing leg fails the lane, is counted, and flake.lock is still restored"

# 3c. a leg that exits non-zero without recording a failed check
if out="$(LEG_EXIT_ONLY=3 run_lane 2>&1)"; then
  echo "$out" >&2; fail "a leg that exited 3 did not fail the lane"
fi
grep -q "^  fail the synthetic leg exited 3$" <<<"$out" \
  || { echo "$out" >&2; fail "the leg's exit status was not recorded as a failed check"; }
grep -Eq '^TEST-COUNTS: executed=[0-9]+ passed=[0-9]+ failed=[1-9][0-9]* skipped=0$' <<<"$out" \
  || { echo "$out" >&2; fail "a leg that exited 3 was not counted as failed"; }
ok "a leg that exits non-zero without recording a failure fails the lane"

# 3d. a leg that exits 0 having recorded no check
if out="$(LEG_SILENT=1 run_lane 2>&1)"; then
  echo "$out" >&2; fail "a leg that recorded no check passed the lane"
fi
grep -q "^  fail the synthetic leg recorded no check$" <<<"$out" \
  || { echo "$out" >&2; fail "a leg that recorded no check was not reported by name"; }
ok "a leg that records no check fails the lane"

# 3e. a relock nix reports as done but that left the lock as it was. Only
# `nix flake lock` is replaced (see MOCK JUSTIFICATION); the lane's own
# read-back of the lock must refuse it, naming the revision still locked.
SHIM="$WORK/nix-shim"
mkdir -p "$SHIM"
# shellcheck disable=SC2016 # expanded by the wrapper, not here
printf '#!/usr/bin/env bash\nif [ "${1:-}" = flake ] && [ "${2:-}" = lock ]; then exit 0; fi\nexec %q "$@"\n' "$(command -v nix)" >"$SHIM/nix"
chmod +x "$SHIM/nix"
rm -f "$LEG_SAW"
if out="$(PATH="$SHIM:$PATH" run_lane 2>&1)"; then
  echo "$out" >&2; fail "a relock that did not change the lock passed the lane"
fi
grep -q "^  fail the consumer's flake input 'runquota-src' locks $OLD_REV after the relock, not $NEW_REV$" <<<"$out" \
  || { echo "$out" >&2; fail "the lane did not refuse a relock that left the old revision locked"; }
[ ! -e "$LEG_SAW" ] || fail "the leg ran although the relock did not take"
[ "$(cksum <"$CON/flake.lock")" = "$LOCK_BEFORE" ] || fail "flake.lock not restored after a relock that did not take"
ok "a relock that nix reports as done but did not apply is refused by the lock read-back"

# 3a. a lane stopped by a signal mid-leg (a cancelled or timed-out job, a
# watchdog) reports a failure, never failed=0, and still restores the lock.
SLOW="$WORK/slow-leg.sh"
# shellcheck disable=SC2016 # expanded by the leg, not here
printf '#!/usr/bin/env bash\necho "pass a check before the hang" >>"$RUNQUOTA_DOWNSTREAM_RESULTS"\ntouch "$LEG_STARTED"\nsleep 300\n' >"$SLOW"
echo "synthetic example/synthetic dev runquota-src $SLOW $WORK/leg.ps1" >"$WORK/slowtable"
export LEG_STARTED="$WORK/leg-started"
rm -f "$LEG_STARTED"
# The lane runs in a process group of its own, so the signal below reaches
# the lane and its leg and never this script. Job control (`set -m`) gives a
# background job that group on every platform; `setsid(1)` is util-linux's,
# and macOS has none.
set -m
bash "$LANE" synthetic --consumers-file "$WORK/slowtable" --consumer-dir "$CON" --runquota "$RQ" >"$WORK/slow.out" 2>&1 &
slow_pid=$!
set +m
for _ in $(seq 1 600); do [ -e "$LEG_STARTED" ] && break; sleep 0.2; done
[ -e "$LEG_STARTED" ] || { cat "$WORK/slow.out" >&2; fail "the slow leg never started"; }
kill -TERM -- "-$slow_pid"
slow_status=0
wait "$slow_pid" || slow_status=$?
[ "$slow_status" -ne 0 ] || { cat "$WORK/slow.out" >&2; fail "a lane killed by SIGTERM exited 0"; }
grep -Eq '^TEST-COUNTS: executed=[0-9]+ passed=[0-9]+ failed=[1-9][0-9]* skipped=0$' "$WORK/slow.out" \
  || { cat "$WORK/slow.out" >&2; fail "a lane killed by SIGTERM did not count a failure"; }
grep -q "interrupted by SIGTERM" "$WORK/slow.out" || { cat "$WORK/slow.out" >&2; fail "the interruption is not named"; }
[ "$(cksum <"$CON/flake.lock")" = "$LOCK_BEFORE" ] || fail "flake.lock not restored after the lane was killed"
ok "a lane killed by a signal mid-leg reports a failure and restores flake.lock"

# 3b. a consumer whose runquota input FOLLOWS another input's runquota, as
# CodeTracer `dev` does (`runquota.follows = "reprobuild/runquota-src"`).
# Overriding the consumer's own name would write a lock entry evaluation
# ignores; the lane must relock the followed input, and must see the new
# revision by evaluating the flake.
MID="$WORK/mid"
make_consumer "$MID" ""
CONF="$WORK/consumer-follows"
mkdir -p "$CONF"
cat >"$CONF/flake.nix" <<EOF
{
  inputs.mid.url = "git+file://$MID";
  inputs.runquota-src.follows = "mid/runquota-src";
  outputs = { self, mid, runquota-src, ... }: {
    rqRev = runquota-src.rev;
    rqMarker = builtins.readFile "\${runquota-src}/src/marker";
    depRev = runquota-src.inputs.nim-shm-lease.rev;
  };
}
EOF
git -C "$CONF" init -q
gitc -C "$CONF" add flake.nix
lock "$CONF"
gitc -C "$CONF" add flake.lock
gitc -C "$CONF" commit -qm consumer-follows
[ "$(cd "$CONF" && nix eval --raw .#rqRev 2>/dev/null)" = "$OLD_REV" ] || fail "the follows control consumer does not start at $OLD_REV"
out="$(run_lane "$CONF" 2>&1)" || { echo "$out" >&2; fail "the lane failed on a consumer whose runquota input follows another input"; }
read -r saw_rev saw_marker saw_dep <"$LEG_SAW"
[ "$saw_rev" = "$NEW_REV" ] && [ "$saw_marker" = new ] && [ "$saw_dep" = "$DEP_NEW" ] \
  || { echo "$out" >&2; fail "through 'follows' the consumer saw $saw_rev/'$saw_marker'/$saw_dep, not $NEW_REV/'new'/$DEP_NEW"; }
grep -q "relocking 'mid/runquota-src'" <<<"$out" || { echo "$out" >&2; fail "the lane did not relock the followed input"; }
grep -q "^  pass synthetic's flake, evaluated, carries runquota $NEW_REV as 'runquota-src'$" <<<"$out" \
  || { echo "$out" >&2; fail "the lane did not check the relock by evaluation"; }
[ -z "$(git -C "$CONF" status --porcelain)" ] || fail "the follows consumer is dirty after the lane"
ok "a runquota input that follows another input's runquota is relocked where it is pinned, and checked by evaluation"

# 4a. an input the consumer does not have
echo "synthetic example/synthetic dev no-such-input $LEG $WORK/leg.ps1" >"$WORK/badtable"
if out="$(bash "$LANE" synthetic --consumers-file "$WORK/badtable" --consumer-dir "$CON" --runquota "$RQ" 2>&1)"; then
  echo "$out" >&2; fail "a table naming an input the consumer lacks was accepted"
fi
grep -q "no-such-input" <<<"$out" || { echo "$out" >&2; fail "the refusal does not name the missing input"; }
[ "$(cksum <"$CON/flake.lock")" = "$LOCK_BEFORE" ] || fail "flake.lock not restored after refusing a bad input"
ok "a relock that did not take is refused by name"

# 4b. a consumer that pins runquota's dependency itself, at another revision
CON2="$WORK/consumer-pins-dep"
make_consumer "$CON2" "inputs.runquota-src.inputs.nim-shm-lease.url = \"git+file://$DEP?rev=$DEP_OLD\";"
if out="$(run_lane "$CON2" 2>&1)"; then
  echo "$out" >&2; fail "a consumer building runquota against another nim-shm-lease was accepted"
fi
grep -q "carries runquota's 'nim-shm-lease' at $DEP_OLD, but runquota $NEW_REV locks $DEP_NEW" <<<"$out" \
  || { echo "$out" >&2; fail "the dependency mismatch was not reported by name and revision"; }
ok "a consumer pinning runquota's own dependency elsewhere is reported"

# 5. refusals before any relock
echo dirty >"$RQ/src/marker"
if out="$(run_lane 2>&1)"; then fail "an uncommitted runquota change was accepted"; fi
grep -qi "uncommitted" <<<"$out" || { echo "$out" >&2; fail "the dirty runquota refusal does not say why"; }
git -C "$RQ" checkout -q -- src/marker
ok "an uncommitted runquota change is refused"

echo stray >>"$CON/flake.nix"
if out="$(run_lane 2>&1)"; then fail "a dirty consumer was accepted"; fi
grep -qi "uncommitted" <<<"$out" || { echo "$out" >&2; fail "the dirty consumer refusal does not say why"; }
git -C "$CON" checkout -q -- flake.nix
ok "a dirty consumer checkout is refused"

if out="$(run_lane "$WORK/absent" 2>&1)"; then
  fail "a missing consumer checkout was accepted"
fi
grep -q "git clone" <<<"$out" || { echo "$out" >&2; fail "the missing-consumer refusal does not print the clone command"; }
ok "a missing consumer checkout is refused with the clone command"

echo "synthetic example/synthetic dev runquota-src $LEG" >"$WORK/nowin"
if out="$(bash "$LANE" synthetic --consumers-file "$WORK/nowin" --consumer-dir "$CON" --runquota "$RQ" 2>&1)"; then
  fail "a row without a Windows leg was accepted"
fi
grep -q "want 6 fields" <<<"$out" || { echo "$out" >&2; fail "the short-row refusal does not say why"; }
ok "a consumer row without a Windows leg is refused"

echo "test_downstream_lane_substitutes_runquota: PASS ($checks checks)"
