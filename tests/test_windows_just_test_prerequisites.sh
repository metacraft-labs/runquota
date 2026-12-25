#!/usr/bin/env bash
# `just test` can start in the Windows dev environment: its two prerequisites
# that named a Linux-only answer now take Windows' own.
#
#   1. `scripts/resolve_sqlite_library.sh` (the SQLite prerequisite of
#      `scripts/run_tests.sh`) resolves `RUNQUOTA_SQLITE_LIBRARY` by the
#      store's own Windows rule (`windowsLibraryPath`): a drive-qualified
#      absolute path as it is, a BARE name as that file in the system
#      directory (`winsqlite3.dll`, which `repro.nim` sets in the Windows dev
#      environment and in every test action), everything else refused.
#      Elsewhere a value is a path. Each acceptance has its refusal beside it.
#   2. `scripts/run_tests.sh` runs its prerequisite through that resolver:
#      from a scratch tree holding the real runner scripts, on the imitated
#      Windows, `winsqlite3.dll` passes the prerequisite and a bare name that
#      is not in the system directory is refused by it. (The run then stops
#      at the app build, which the scratch tree cannot do; only the
#      prerequisite's verdict is read.)
#   3. `tests/test_downstream_lane_substitutes_runquota.sh` prints a
#      capability record and exits 0 on a Windows host without `nix` (it
#      tests the Linux leg's Nix relock), and still FAILS, naming `nix`, on
#      any other host without it.
#   4. On a real Windows host only: the resolver, with the real `uname` and
#      `cygpath` and no shim at all, finds `winsqlite3.dll` in the real system
#      directory.
#
# THE STAND-INS (justified: the behaviour under test is how bash scripts
# branch on `uname -s` and what they ask `cygpath`). Windows is imitated by
# a `uname` that answers `MINGW64_NT-...` and a `cygpath` that maps `C:\...`
# into a scratch directory standing for the drive, whose system directory
# (`-S`) is `<drive>/Windows/System32`. The scripts, the files and the exit
# codes are real. The shims come FIRST on PATH; on Windows the rest of PATH
# is the real one, because Git bash's tools need its runtime DLL from their
# own directory and cannot be copied out of it. Off Windows the rest is a
# directory of links to the few tools the scripts need, so that `nix` is
# absent for check 3 even inside the dev shell.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
RESOLVE="$ROOT/scripts/resolve_sqlite_library.sh"
DOWNSTREAM="$ROOT/tests/test_downstream_lane_substitutes_runquota.sh"
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/runquota-windows-prereq.XXXXXX")" && pwd -P)"
retained=()
cleanup() {
  rm -rf "$WORK"
  # `run_tests.sh` keeps its macOS scratch directory when it exits non-zero,
  # which the runner checks below always do; remove exactly the ones it
  # reported.
  local dir
  for dir in ${retained[@]+"${retained[@]}"}; do rm -rf -- "$dir"; done
}
trap cleanup EXIT
BASH_BIN="$(command -v bash)"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ON_WINDOWS=1 ;; *) ON_WINDOWS=0 ;; esac

checks=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); echo "ok   $*"; }

DRIVE="$WORK/drive-c"
mkdir -p "$DRIVE/Windows/System32" "$DRIVE/lib" "$WORK/cwd/build"
: >"$DRIVE/Windows/System32/winsqlite3.dll"
: >"$DRIVE/lib/sqlite3.dll"
: >"$WORK/cwd/build/sqlite3.dll"
: >"$WORK/libsqlite3.so"

# The base of every imitated PATH: the real one on Windows, else links.
TOOLS="$WORK/tools"
if (( ON_WINDOWS )); then
  BASE_PATH="$PATH"
else
  mkdir -p "$TOOLS"
  for tool in bash dirname mktemp chmod rm mkdir cat timeout; do
    ln -sf "$(command -v "$tool")" "$TOOLS/$tool"
  done
  BASE_PATH="$TOOLS"
fi

# shims <dir> <uname answer> [windows]: a `uname` answering that, and for an
# imitated Windows a `cygpath` (-u, -m and -S) over $DRIVE.
shims() {
  mkdir -p "$1"
  printf '#!%s\necho %q\n' "$BASH_BIN" "$2" >"$1/uname"
  chmod +x "$1/uname"
  if [ "${3:-}" = windows ]; then
    cat >"$1/cygpath" <<SHIM
#!$BASH_BIN
# A stand-in for cygpath over a scratch drive C: (see the test's header).
case "\$1" in
  -S) printf '%s\n' "$DRIVE/Windows/System32"; exit 0 ;;
  -u|-m) shift; [ "\${1:-}" = -- ] && shift ;;
esac
p="\${1//\\\\//}"
case "\$p" in [Cc]:/*) p="$DRIVE\${p#?:}" ;; esac
printf '%s\n' "\$p"
SHIM
    chmod +x "$1/cygpath"
  fi
}
WIN="$WORK/win-bin"; shims "$WIN" "MINGW64_NT-10.0-26100" windows
LIN="$WORK/lin-bin"; shims "$LIN" "Linux"

resolve() {  # resolve <shim dir> <value> -> "rc|stdout", run from $WORK/cwd
  local out rc=0
  out="$(cd "$WORK/cwd" && env -i PATH="$1:$BASE_PATH" RUNQUOTA_SQLITE_LIBRARY="$2" \
    "$BASH_BIN" "$RESOLVE" 2>/dev/null)" || rc=$?
  printf '%s|%s' "$rc" "$out"
}
expect() {  # expect <shim dir> <value> <want "rc|out"> <label>
  local got
  got="$(resolve "$1" "$2")"
  [ "$got" = "$3" ] || fail "$4: RUNQUOTA_SQLITE_LIBRARY='$2' gave '$got', expected '$3'"
  ok "$4"
}

# 1. The resolver.
expect "$WIN" winsqlite3.dll "0|$DRIVE/Windows/System32/winsqlite3.dll" \
  "Windows: a bare name is the file in the system directory"
expect "$WIN" nosuch.dll "1|" \
  "Windows: a bare name that is not in the system directory is refused"
expect "$WIN" 'C:\lib\sqlite3.dll' "0|$DRIVE/lib/sqlite3.dll" \
  "Windows: a drive path with backslashes is taken as it is"
expect "$WIN" 'C:/lib/sqlite3.dll' "0|$DRIVE/lib/sqlite3.dll" \
  "Windows: a drive path with slashes is taken as it is"
expect "$WIN" 'C:\lib\nosuch.dll' "1|" \
  "Windows: a drive path to no file is refused"
expect "$WIN" 'build/sqlite3.dll' "1|" \
  "Windows: a relative path is refused, though the file exists"
expect "$WIN" 'C:sqlite3.dll' "1|" "Windows: a drive-relative name is refused"
expect "$WIN" '\lib\sqlite3.dll' "1|" "Windows: a path on the current drive is refused"
expect "$WIN" '\\server\share\sqlite3.dll' "1|" "Windows: a UNC path is refused"
expect "$LIN" "$WORK/libsqlite3.so" "0|$WORK/libsqlite3.so" \
  "elsewhere: a path is taken as it is"
expect "$LIN" winsqlite3.dll "1|" \
  "elsewhere: a bare name is not read as the system directory"
expect "$LIN" "" "1|" "an unset value is refused"

# 2. The runner's prerequisite uses the resolver.
TREE="$WORK/tree"
mkdir -p "$TREE"
cp -R "$ROOT/scripts" "$TREE/scripts"
printf '#!%s\nexit 0\n' "$BASH_BIN" >"$WIN/sqlite3"; chmod +x "$WIN/sqlite3"
run_runner() {  # run_runner <value> -> sets out and rc
  rc=0
  out="$(cd "$TREE" && env -i PATH="$WIN:$BASE_PATH" HOME="$WORK" TMPDIR="$WORK" \
    RUNQUOTA_SQLITE_LIBRARY="$1" "$BASH_BIN" scripts/run_tests.sh 2>&1)" || rc=$?
  local kept
  kept="$(sed -n 's/^Test scratch retained at //p' <<<"$out")"
  [ -z "$kept" ] || retained+=("$kept")
}
run_runner winsqlite3.dll
! grep -q 'does not name a SQLite library' <<<"$out" ||
  fail "runner, Windows, winsqlite3.dll: the prerequisite refused it: $out"
[ "$rc" -ne 0 ] || fail "runner: expected to stop at the app build, got exit 0: $out"
ok "runner, Windows: winsqlite3.dll passes the SQLite prerequisite"
run_runner nosuch.dll
[ "$rc" -ne 0 ] && grep -q 'does not name a SQLite library' <<<"$out" ||
  fail "runner, Windows, nosuch.dll: expected the prerequisite to refuse, got exit $rc: $out"
ok "runner, Windows: a bare name not in the system directory is refused"
rm -f "$WIN/sqlite3"

# 3. The downstream self-test without nix.
run_downstream() {  # run_downstream <shim dir> -> sets out and rc
  rc=0
  out="$(env -i PATH="$1:$BASE_PATH" TMPDIR="$WORK" "$BASH_BIN" "$DOWNSTREAM" 2>&1)" || rc=$?
}
if (( ON_WINDOWS )) && PATH="$WIN:$BASE_PATH" command -v nix >/dev/null; then
  fail "this Windows host has nix on PATH, so the no-nix checks cannot run here"
fi
run_downstream "$WIN"
[ "$rc" -eq 0 ] || fail "Windows without nix: expected exit 0, got $rc: $out"
grep -q '^CAPABILITY: nix = unavailable on windows (' <<<"$out" ||
  fail "Windows without nix: no capability record: $out"
ok "Windows without nix: a capability record, exit 0"
if (( ! ON_WINDOWS )); then
  run_downstream "$LIN"
  [ "$rc" -ne 0 ] || fail "Linux without nix: expected a failure, got exit 0: $out"
  grep -q "'nix' is not on PATH" <<<"$out" || fail "Linux without nix: the failure does not name nix: $out"
  ok "elsewhere without nix: a failure naming nix"
fi

# 4. The real Windows system directory, with no shim.
if (( ON_WINDOWS )); then
  got="$(RUNQUOTA_SQLITE_LIBRARY=winsqlite3.dll "$BASH_BIN" "$RESOLVE")" ||
    fail "real Windows: winsqlite3.dll was not found in the system directory"
  shopt -s nocasematch
  [[ "$got" == */system32/winsqlite3.dll ]] || fail "real Windows: resolved to '$got'"
  shopt -u nocasematch
  ok "real Windows: winsqlite3.dll is in the system directory cygpath -S names"
fi

echo "test_windows_just_test_prerequisites: PASS ($checks checks)"
