#!/usr/bin/env bash
set -euo pipefail

mkdir -p build/bin build/nimcache

# shellcheck source=scripts/lib/build_mode.sh
. "$(dirname "$0")/lib/build_mode.sh"
resolve_build_mode debug

# TEST KNOBS ARE COMPILED IN ONLY WHEN ASKED FOR. Some client behaviour is
# too brief for a test to reach reliably (a client's wait for jobserver
# tokens lasts a tenth of a second), and the apps read a test-only variable
# to lengthen it only when built with -d:runquotaTestKnobs. `run_tests.sh`
# asks for it with RUNQUOTA_TEST_KNOBS=1; every other build, packaging and
# releases included, leaves it out, so a shipped binary ignores the variable.
knob_flags=()
if [ "${RUNQUOTA_TEST_KNOBS:-0}" = 1 ]; then
  knob_flags=(-d:runquotaTestKnobs)
fi

# WHICH COMMIT, for `--version` (`runquota_core/source_commit`). A caller that
# knows better says so (the flake builds from a copy without git); otherwise
# it is this checkout's.
# shellcheck source=scripts/lib/source_commit.sh
. "$(dirname "$0")/lib/source_commit.sh"
if [ -z "${RUNQUOTA_SOURCE_COMMIT+set}" ]; then
  RUNQUOTA_SOURCE_COMMIT="$(source_commit .)"
fi

# WHICH APPS. apps/entrypoints.txt by default; the fleet hub's
# (apps/hub-entrypoints.txt), which no host installs, only when asked for.
entrypoints="${RUNQUOTA_ENTRYPOINTS:-apps/entrypoints.txt}"

while read -r name path _; do
  name="${name%$'\r'}"
  path="${path%$'\r'}"
  case "${name}" in
    ""|\#*) continue ;;
  esac
  nim c \
    --parallelBuild:"${NIX_BUILD_CORES:-0}" \
    --threads:on \
    ${nim_mode_flags[@]+"${nim_mode_flags[@]}"} \
    ${knob_flags[@]+"${knob_flags[@]}"} \
    --nimcache:"build/nimcache/${name}" \
    --out:"build/bin/${name}" \
    "${path}"
  built="build/bin/${name}"
  [ -f "${built}" ] || built="${built}.exe"
  write_source_commit "${built}" "${RUNQUOTA_SOURCE_COMMIT}"
done < "${entrypoints}"

# RECORD WHAT WAS BUILT, so a later consumer can ask rather than assume.
# `build/bin/runquotad` is an INPUT to the integration tests and to every
# benchmark; its mere existence says nothing about how it was compiled, and a
# benchmark that reused a debug daemon published a number for a pair of
# binaries built two different ways.
# The mode, and whether the test knobs are in (`apps_mode_label`).
apps_mode_label "${RUNQUOTA_RESOLVED_BUILD_MODE}" > "$(build_apps_mode_stamp)"
