#!/usr/bin/env bash
# Prints the file `RUNQUOTA_SQLITE_LIBRARY` names, as the stores will load it,
# and exits 0; prints nothing and exits 1 when it names no existing file the
# stores would load.
#
# Windows follows the store's own rule (`windowsLibraryPath` in
# libs/runquota_core/src/runquota_core/sqlite_inproc.nim):
#   * a drive-qualified absolute path (`C:\...` or `C:/...`) is taken as it is;
#   * a BARE file name (no directory, no drive) is that file in the system
#     directory, as `GetSystemDirectoryW` reports it (`cygpath -S` asks the
#     same call); it is never searched for on PATH. `winsqlite3.dll`, which
#     `repro.nim` sets in the dev environment and in every test action, is
#     read this way;
#   * anything else (a relative path, `\name`, `C:name`, a UNC path, a POSIX
#     path such as `/c/...`) is refused, as the store refuses it.
# Elsewhere the value is a path, taken as it is.
#
# Used by `scripts/run_tests.sh`'s SQLite prerequisite.
set -euo pipefail
value="${RUNQUOTA_SQLITE_LIBRARY:-}"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    case "${value}" in
      [A-Za-z]:[\\/]*) file="$(cygpath -u -- "${value}")" || exit 1 ;;
      ""|.|..|*[\\/:]*) exit 1 ;;
      *)
        system_dir="$(cygpath -S)" || exit 1
        [ -n "${system_dir}" ] || exit 1
        file="${system_dir}/${value}"
        ;;
    esac
    ;;
  *) file="${value}" ;;
esac
[ -n "${file}" ] && [ -f "${file}" ] || exit 1
printf '%s\n' "${file}"
