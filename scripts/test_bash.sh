# shellcheck shell=bash
#
# Sourced by `scripts/run_tests.sh` and `scripts/run_test_binary.sh`, the two
# runners that start the test binaries. Exports RUNQUOTA_TEST_BASH: the bash
# this runner runs in, the one the dev environment and `repro.nim` declare,
# as a path a test binary can start itself.
#
# WHY. `tests/unit/t_test_case_verdict.nim` runs `scripts/test_case_verdict.sh`
# itself, and used to take the first `bash` on PATH. On a Windows host that
# can be the WSL launcher (`WindowsApps\bash.exe`), which cannot run the
# script. A test needing bash takes this one instead, never a PATH lookup.
#
# On Windows, Git for Windows' bash names itself with a POSIX path
# (`/usr/bin/bash`), which a Windows program cannot start. `cygpath`, which
# that bash's launcher puts on PATH, gives its Windows form. Elsewhere `$BASH`
# is already an absolute path. A value already set by the caller is kept.
if [ -z "${RUNQUOTA_TEST_BASH:-}" ]; then
  RUNQUOTA_TEST_BASH="${BASH}"
  if command -v cygpath >/dev/null 2>&1; then
    RUNQUOTA_TEST_BASH="$(cygpath -m "${BASH}")"
    # `cygpath` adds the `.exe` itself; add it only where it did not.
    case "${RUNQUOTA_TEST_BASH}" in
      *.exe) ;;
      *) if [ -f "${BASH}.exe" ]; then
        RUNQUOTA_TEST_BASH="${RUNQUOTA_TEST_BASH}.exe"
      fi ;;
    esac
  fi
fi
export RUNQUOTA_TEST_BASH
