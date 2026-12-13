#!/usr/bin/env bash
# `just format` exits 0 on a clean tip and leaves no diff, and `just lint`
# fails when a source is not formatted. Run by `just lint`.
#
# Before this test, `just format` piped every *.nim under apps/, libs/ and
# tests/ through one `xargs nimpretty`. Six files did not survive nimpretty's
# own round-trip ("nimpretty_bug.nim(380, 5) Error: invalid indentation"),
# so the first of them stopped the run with exit 123, after it had rewritten
# dozens of files nobody had changed and without naming the file at fault;
# about 230 files were not formatted at all. Nothing checked formatting, so
# the tree drifted.
#
# Asserted:
#   1. The tree is formatted: `format_sources.sh --check` exits 0.
#   2. `format_sources.sh` (what `just format` runs), on a scratch copy of
#      the tree, exits 0 and changes no file.
#   3. In a scratch tree holding one formatted file, one unformatted file and
#      one file nimpretty cannot round-trip (a comment inside a
#      `for x in [ ... ]:` literal, one of the six constructs above):
#      a. --check exits 1, names the unformatted file and the broken one,
#         and writes nothing;
#      b. the rewrite exits 1, names the broken file and leaves it as it
#         was, still formats the unformatted file, and leaves the formatted
#         one alone. These are the negative controls for 1 and 2: the check
#         can fail, and it fails for the reasons the issue describes.
#   4. Without nimpretty on PATH the script refuses (exit 1) rather than
#      skipping the Nim sources in silence, as it used to.
#
# Needs the dev shell (nimpretty, nixfmt); run from `nix develop` or
# `repro shell` like the rest of `just lint`.
set -euo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# --- 1. the tree is formatted -------------------------------------------------
if ! out="$(bash scripts/format_sources.sh --check 2>&1)"; then
  fail "the tree is not formatted (run 'just format'):
$out"
fi
echo "ok: format_sources.sh --check passes on the tree"

# --- 2. `just format` on a copy of the tree leaves no diff -------------------
# Only what the script reads is copied: the tracked files under apps/, libs/,
# tests/ and scripts/, and flake.nix.
copy="$scratch/tree"
mkdir -p "$copy"
git ls-files -z -- apps libs tests scripts flake.nix |
  while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    mkdir -p "$copy/$(dirname -- "$f")"
    cp -p -- "$f" "$copy/$f"
  done
cp -R "$copy" "$scratch/before"
if ! out="$(bash "$copy/scripts/format_sources.sh" 2>&1)"; then
  fail "format_sources.sh exits non-zero on a copy of the tree:
$out"
fi
if ! changed="$(diff -r "$scratch/before" "$copy" 2>&1)"; then
  fail "format_sources.sh changed files in a copy of the tree:
$(printf '%s\n' "$changed" | head -40)"
fi
echo "ok: format_sources.sh exits 0 and changes nothing on the tree"

# --- 3. the controls ------------------------------------------------------------
fx="$scratch/fixture"
mkdir -p "$fx/scripts" "$fx/apps" "$fx/libs" "$fx/tests"
cp scripts/format_sources.sh "$fx/scripts/"
cp flake.nix "$fx/"
cat >"$fx/apps/formatted.nim" <<'EOF'
proc formatted*(x: int): int =
  x + 1
EOF
cat >"$fx/libs/unformatted.nim" <<'EOF'
proc unformatted*(x:int):int=
  x+1
EOF
# The construct t_extension_ladder.nim and t_overhead_gate_memory_cap_macos.nim
# carried: nimpretty renders this, re-parses its own output, and gives up.
cat >"$fx/tests/cannot_round_trip.nim" <<'EOF'
proc f() =
  block:
    for state in [
        # A comment inside the literal.
        "a" &
          "b",
        ""]:
      echo state
EOF
cp -R "$fx" "$scratch/fixture-before"

# nimpretty must really refuse the third file, or the control proves nothing.
if nimpretty --out:"$scratch/probe.nim" "$fx/tests/cannot_round_trip.nim" >/dev/null 2>&1; then
  fail "nimpretty round-trips the control file; the control no longer exercises a nimpretty failure"
fi

set +e
out="$(bash "$fx/scripts/format_sources.sh" --check 2>&1)"
rc=$?
set -e
[ "$rc" = 1 ] || fail "--check exited $rc on an unformatted tree, expected 1:
$out"
grep -q 'libs/unformatted.nim' <<<"$out" || fail "--check does not name the unformatted file:
$out"
grep -q 'tests/cannot_round_trip.nim' <<<"$out" || fail "--check does not name the file nimpretty cannot round-trip:
$out"
if grep -q 'apps/formatted.nim' <<<"$out"; then
  fail "--check names a formatted file:
$out"
fi
diff -r "$scratch/fixture-before" "$fx" >/dev/null || fail "--check wrote to the tree"
echo "ok: --check fails, naming the unformatted and the broken file, and writes nothing"

set +e
out="$(bash "$fx/scripts/format_sources.sh" 2>&1)"
rc=$?
set -e
[ "$rc" = 1 ] || fail "format exited $rc with a file nimpretty cannot round-trip, expected 1:
$out"
grep -q 'cannot round-trip 1 file' <<<"$out" || fail "format does not report the broken file:
$out"
grep -q 'tests/cannot_round_trip.nim' <<<"$out" || fail "format does not name the broken file:
$out"
cmp -s "$scratch/fixture-before/tests/cannot_round_trip.nim" "$fx/tests/cannot_round_trip.nim" ||
  fail "format modified the file nimpretty cannot round-trip"
cmp -s "$scratch/fixture-before/apps/formatted.nim" "$fx/apps/formatted.nim" ||
  fail "format modified an already formatted file"
if cmp -s "$scratch/fixture-before/libs/unformatted.nim" "$fx/libs/unformatted.nim"; then
  fail "format did not format the unformatted file because another file failed"
fi
grep -q 'proc unformatted\*(x: int): int =' "$fx/libs/unformatted.nim" ||
  fail "the unformatted file was rewritten, but not into nimpretty's form:
$(cat "$fx/libs/unformatted.nim")"
if find "$fx" -name 'nimpretty_bug*' | grep -q .; then
  fail "format left a nimpretty_bug file behind"
fi
echo "ok: format fails naming the broken file, leaves it alone, and formats the rest"

# --- 4. no nimpretty, no silent skip -------------------------------------------
# The same PATH without the directories that hold nimpretty. Filtering the
# real PATH, rather than building a PATH of symlinks to chosen tools, keeps
# every tool's own directory (and so, on Windows, the MSYS DLLs next to it).
no_nimpretty_path=""
IFS=: read -r -a path_dirs <<<"$PATH"
for d in "${path_dirs[@]}"; do
  [ -n "$d" ] || continue
  if [ -e "$d/nimpretty" ] || [ -e "$d/nimpretty.exe" ]; then
    continue
  fi
  no_nimpretty_path="${no_nimpretty_path:+$no_nimpretty_path:}$d"
done
if PATH="$no_nimpretty_path" command -v nimpretty >/dev/null 2>&1; then
  fail "nimpretty is still reachable without the directories that hold it"
fi
PATH="$no_nimpretty_path" command -v dirname >/dev/null 2>&1 ||
  fail "dropping nimpretty's directories from PATH also dropped dirname; the control cannot run"
set +e
out="$(PATH="$no_nimpretty_path" "$BASH" "$fx/scripts/format_sources.sh" --check 2>&1)"
rc=$?
set -e
[ "$rc" = 1 ] || fail "without nimpretty the script exited $rc, expected 1:
$out"
grep -q 'nimpretty is not on PATH' <<<"$out" || fail "without nimpretty the script does not say so:
$out"
echo "ok: without nimpretty the script refuses instead of skipping"
