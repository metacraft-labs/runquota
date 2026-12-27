# Shared build-mode resolution. Source, do not execute.
#
# WHY THIS EXISTS. `scripts/build_apps.sh` and `scripts/run_tests.sh` each
# resolved `RUNQUOTA_BUILD_MODE` with their own copy of the same case
# statement, and the two benchmark scripts resolved it not at all -- they
# compiled with a bare `--threads:on`, so every benchmark this repository has
# ever published came out of a Nim DEBUG build (`opt: none`).
#
# THAT IS NOT A SLOW NUMBER, IT IS A WRONG COMPARISON. The shm arm of the
# preemption study is built `-d:release` on all three of its arms
# (`nim-shm-lease`'s `just preemption-study`). Measuring RunQuota's socket arm
# debug and comparing the two would bias the result toward shared memory by
# whatever debug costs on this code -- and that study's verdict decides
# whether admission over shared memory, and non-blocking admission in the
# engine's readiness loop, get built at all. A benchmark that answers a design question has to
# be built the way the thing it is deciding about was built.
#
# SO BENCHMARKS DEFAULT TO RELEASE and everything else defaults to debug.
# The default belongs to the caller because the correct answer differs: a test
# run wants debug's checks, a measurement wants the code that will ship.

# A DEBUG TEST BUILD SAYS ITS OWN OPTIMISATION LEVEL, on Linux: `-Og`. It
# used to say none, and then the toolchain picks one: in the Nix dev shell the
# compiler wrapper adds `-O2`, because its fortify hardening needs an
# optimiser, and that was about half of what compiling a test cost. `-Og` is
# an optimiser too, so the fortified libc calls stay. A debug build is
# therefore no evidence about code only `-O2` or `-O3` reorders: A CHANGE TO
# ATOMICS, FENCES OR SHARED MEMORY NEEDS `just test-release` BEFORE IT LANDS.
#
# Only the default suite's builds (`run_tests.sh` sets RUNQUOTA_TEST_KNOBS=1;
# RUNQUOTA_TEST_ROOT names a separate suite, which `test-release` does not
# run). What `just build` makes can be packaged and keeps the toolchain's
# level: NEITHER SUITE COMPILES THE APPS EXACTLY AS SUCH A PACKAGE HAS THEM
# (`-O2` with strict aliasing; Nim's -d:release passes -fno-strict-aliasing).
# Not on macOS, where no CI job runs the release suite.
debug_test_build_flags() {
  if [ "${RUNQUOTA_TEST_KNOBS:-0}" = 1 ] && [ -z "${RUNQUOTA_TEST_ROOT:-}" ] &&
      [ "$(uname -s)" = Linux ]; then
    nim_mode_flags=(--passC:-Og)
  else
    nim_mode_flags=()
  fi
}

# Resolve the build mode from the environment, honouring a caller-supplied
# default. Sets RUNQUOTA_RESOLVED_BUILD_MODE and nim_mode_flags.
resolve_build_mode() {
  local fallback="${1:-debug}"
  local requested="${RUNQUOTA_BUILD_MODE:-${REPROBUILD_BUILD_MODE:-${fallback}}}"
  case "${requested}" in
    ""|debug)
      RUNQUOTA_RESOLVED_BUILD_MODE=debug
      debug_test_build_flags
      ;;
    release)
      RUNQUOTA_RESOLVED_BUILD_MODE=release
      nim_mode_flags=(-d:release)
      ;;
    *)
      echo "unknown RUNQUOTA_BUILD_MODE: ${requested}" >&2
      exit 2
      ;;
  esac
}

# The mode `build/bin` was last built with, or the empty string when nothing
# recorded one. `build_apps.sh` is what writes it.
build_apps_mode_stamp() { echo "build/bin/.build-mode"; }

# The label `build_apps.sh` writes to the stamp for a build in mode $1:
# the mode, with `+test-knobs` when RUNQUOTA_TEST_KNOBS=1 compiled the apps'
# test knobs in (`build_apps.sh`). A test build therefore never matches a
# plain mode: `ensure_apps_built_in_mode` rebuilds over it, and
# `stage_package_payload.sh` refuses to package it.
apps_mode_label() {
  if [ "${RUNQUOTA_TEST_KNOBS:-0}" = 1 ]; then
    echo "$1+test-knobs"
  else
    echo "$1"
  fi
}

recorded_apps_mode() {
  local stamp
  stamp="$(build_apps_mode_stamp)"
  if [ -f "${stamp}" ]; then
    cat "${stamp}"
  else
    echo ""
  fi
}

# True when any `.nim` under `libs/` or `apps/` is newer than `build/bin`.
apps_are_stale() {
  [ -x build/bin/runquotad ] || return 0
  [ -n "$(find libs apps -name '*.nim' -newer build/bin/runquotad -print -quit \
      2>/dev/null)" ]
}

# Rebuild `build/bin` unless it already exists, was built in the mode we need,
# AND is newer than the sources it was built from.
#
# EXISTENCE IS THE WRONG QUESTION, which is the bug this replaces. The
# benchmark scripts asked `[ ! -x build/bin/runquotad ]` and reused whatever
# was there -- so a daemon left behind by a debug `just test` silently became
# the subject of a release benchmark, and the published number described a
# pair of binaries built two different ways. Same class as a stale binary
# reading green: the input was never checked, only counted.
#
# THE MODE STAMP ALONE WAS ALSO THE WRONG QUESTION, and that was this
# function's own bug rather than the one it was written to fix. Matching the
# mode says how `build/bin` was compiled and nothing about WHEN, so an
# experiment that edited the daemon and re-ran a benchmark measured the
# PREVIOUS daemon and reported a difference of zero. That cost real time: two
# consecutive "decisive experiments" measured nothing and were only caught
# because their numbers made no sense. `tests/support/daemon_binary.nim`
# already refuses a stale binary for the same reason on the test path; a
# benchmark deserves the check at least as much, because it publishes.
ensure_apps_built_in_mode() {
  local want="$1"
  if [ -x build/bin/runquotad ] && [ -x build/bin/runquota ] &&
      [ "$(recorded_apps_mode)" = "${want}" ] && ! apps_are_stale; then
    return 0
  fi
  local why="mode '$(recorded_apps_mode)'"
  if apps_are_stale; then
    why="${why}, sources newer than the binary"
  fi
  echo "building apps in ${want} mode (${why})" >&2
  RUNQUOTA_BUILD_MODE="${want}" ./scripts/build_apps.sh
}
