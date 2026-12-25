set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

REPOMIX_OUT_DIR := env('REPOMIX_OUT_DIR', 'repomix')

default:
    just lint

build:
    mkdir -p test-logs
    bash scripts/build_apps.sh 2>&1 | tee test-logs/build.log

# Every step always runs; the recipe exits non-zero if any failed. Without
# the `|| rc=$?` the failing test suite would abort before the static helper
# gate was ever invoked, hiding that check behind an unrelated failure.
test:
    mkdir -p test-logs
    rc=0; \
    bash scripts/run_tests.sh 2>&1 | tee test-logs/test.log || rc=$?; \
    bash scripts/static_helper_gate.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    bash tests/test_runner_streams_only_this_runs_test_log.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    bash tests/test_runner_names_a_check_that_no_case_carries.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    bash tests/test_downstream_lane_substitutes_runquota.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    bash tests/test_windows_just_test_prerequisites.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    bash tests/test_source_commit.sh 2>&1 | tee -a test-logs/test.log || rc=$?; \
    exit $rc

t: test

# THE FLEET HUB'S SUITE (hub-tests/): every test runs a real ClickHouse
# server, so it runs in the `hub` dev shell, which carries one
# (`nix develop .#hub --command just test-hub`). Without a server its tests
# fail, naming what is missing; they never skip.
test-hub:
    mkdir -p test-logs
    RUNQUOTA_TEST_ROOT=hub-tests bash scripts/run_tests.sh 2>&1 | tee test-logs/test-hub.log

# THE SAME SUITE, COMPILED OPTIMISED. Not a nicety: a memory-ordering defect
# is invisible at -O0, so a clause about release/acquire fences that only ever
# ran under `just test` has asserted nothing. `RUNQUOTA_BUILD_MODE` is the
# variable `scripts/build_apps.sh` already reads; `scripts/run_tests.sh` now
# reads it too, and the tests that compile a fixture binary of their own pass
# `-d:release` down to that inner compile when they were themselves built with
# it. Slower than `just test` and meant to be run in addition to it, not
# instead of it: ci.yml's `test-release` job runs it on both Linux
# architectures. Every recipe's CI schedule is in docs/ci.md.
test-release:
    mkdir -p test-logs
    rc=0; \
    RUNQUOTA_BUILD_MODE=release bash scripts/run_tests.sh 2>&1 | tee test-logs/test-release.log || rc=$?; \
    bash scripts/static_helper_gate.sh 2>&1 | tee -a test-logs/test-release.log || rc=$?; \
    exit $rc

lint:
    mkdir -p test-logs
    bash scripts/check_repo_requirements.sh 2>&1 | tee test-logs/lint.log
    bash scripts/check_nim_sources.sh 2>&1 | tee -a test-logs/lint.log
    nim r --hints:off --nimcache:build/nimcache/check-windows-generated-c-tool scripts/check_windows_generated_c.nim 2>&1 | tee -a test-logs/lint.log
    bash scripts/check_nix_host_config.sh 2>&1 | tee -a test-logs/lint.log
    bash scripts/check_recipe_test_discovery.sh 2>&1 | tee -a test-logs/lint.log
    bash scripts/check_recipe_schedule.sh 2>&1 | tee -a test-logs/lint.log
    bash scripts/check_private_references.sh 2>&1 | tee -a test-logs/lint.log
    bash tests/test_private_names.sh 2>&1 | tee -a test-logs/lint.log
    bash tests/test_format_sources.sh 2>&1 | tee -a test-logs/lint.log

format:
    bash scripts/format_sources.sh

fmt: format

bump-version version:
    bash scripts/bump_version.sh {{version}}

# ONE DISTRIBUTION CHANNEL'S ARTIFACT, for this host. The channel
# vocabulary is msi / scoop / deb / rpm / arch / tarball / nix, and
# `scripts/build_package.sh` says what each one produces.
#
# A channel this host cannot produce is a REFUSAL and never a skip: the
# MSI producer's tools are Windows-native PE executables and the Linux
# producers stage through patchelf and an ELF closure walk, so
# `build-package msi` on a Linux runner must stop rather than report
# success having produced no installer.
build-package channel:
    mkdir -p test-logs
    bash scripts/build_package.sh {{channel}} 2>&1 | tee test-logs/build-package-{{channel}}.log

# The same artifact, read back OVER THE SHIPPED BYTES -- the MSI's own
# tables through WindowsInstaller, the archive's own member list, the
# .deb's own control fields. Never the intermediate files the producer
# generated: a check over those could only establish that the renderer
# agrees with itself.
verify-package channel:
    mkdir -p test-logs
    bash scripts/verify_package.sh {{channel}} 2>&1 | tee test-logs/verify-package-{{channel}}.log

bench *args:
    mkdir -p bench-results test-logs
    bash scripts/collect-benchmark-metrics.sh {{args}} > bench-results/benchmark_results.json 2> >(tee test-logs/bench.log >&2)

bench-quick:
    just bench --quick

bench-runquota-process-execution *args:
    mkdir -p bench-results test-logs
    bash scripts/run-process-ipc-benchmark.sh process {{args}} 2> >(tee test-logs/bench-runquota-process-execution.log >&2)

# THE MEASUREMENT OVERHEAD GATE: wall and CPU time of a real build with every
# RunQuota measurement off versus on, repeated until the 95% interval of the
# difference is within +-0.5%; fails above a 1% overhead. The default case is
# the 64-action Reprobuild build and needs a reprobuild engine built against
# this checkout (see scripts/run-overhead-gate.sh). Takes tens of minutes on
# a shared host; `just bench-overhead-gate synthetic` checks the instrument in
# about a minute.
bench-overhead-gate *args:
    mkdir -p bench-results test-logs
    bash scripts/run-overhead-gate.sh {{args}} 2> >(tee test-logs/bench-overhead-gate.log >&2)

bench-runquota-ipc *args:
    mkdir -p bench-results test-logs
    bash scripts/run-process-ipc-benchmark.sh ipc {{args}} 2> >(tee test-logs/bench-runquota-ipc.log >&2)

# Per-execution latency the SOCKET observation write path adds, against a
# `--no-write-stats` control. The fallback path's cost; the shared-memory
# observation ring carries the default-on decision.
bench-observation-write-path *args:
    mkdir -p bench-results test-logs
    bash scripts/run-observation-write-benchmark.sh {{args}} 2> >(tee test-logs/bench-observation-write-path.log >&2)

# The socket baseline -- what RunQuota's socket costs a REAL `repro`
# build and a REAL parallel test run, broken down into admission versus
# reporting. THE ONLY BENCHMARK HERE WHOSE CLIENT IS NOT SYNTHETIC: the
# `ipc` and observation write-path suites drive a real daemon from a tight loop, which
# is the right shape for what they measure and the wrong shape for this. It
# needs a built sibling `reprobuild` checkout and runs its subjects under that
# checkout's dev shell.
#
#   just bench-socket-baseline calibrate      instrument check only, seconds
#   just bench-socket-baseline tap-overhead   the relay's own cost
#   just bench-socket-baseline client-cost    syscalls per round trip
#   just bench-socket-baseline wide-build     65 parallel compile actions
#   just bench-socket-baseline wide-build-capture-off   the same, store off
#   just bench-socket-baseline test-run       reprobuild's own test suite
#   just bench-socket-baseline all            everything above
bench-socket-baseline *args:
    mkdir -p bench-results test-logs
    bash scripts/run-socket-baseline-benchmark.sh {{args}} 2> >(tee test-logs/bench-socket-baseline.log >&2)

# repomix comes from the dev shell on every platform (reprobuild-packages:
# packages/interfaces/repomix), so a missing one says where to get it instead
# of failing with "command not found".
repomix *args:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! command -v repomix >/dev/null 2>&1; then
      echo "repomix: not on PATH; run this from the dev shell (nix develop, or repro shell)." >&2
      exit 1
    fi
    mkdir -p {{REPOMIX_OUT_DIR}}
    repomix \
        . \
        --output {{REPOMIX_OUT_DIR}}/RunQuota.md \
        --style markdown \
        --header-text "RunQuota public repository" \
        --ignore "repomix/**,bench-results/**,build/**" \
        {{args}}

check-repo-requirements:
    bash scripts/check_repo_requirements.sh

check-static-helpers:
    bash scripts/static_helper_gate.sh

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes; ci.yml's
# `test` job runs it as a step of its own.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh

# The flake's pure `pre-commit-check` passes on this tree, and fails on one
# `just lint` refuses. Runs `nix build` itself (the check is a Nix build), so
# it is not part of `just lint`, which that check runs; ci.yml's `lint` job
# runs it as a step of its own.
test-flake-lint-check:
    bash tests/test_flake_lint_check_passes.sh

# The commit hooks' secret scan refuses a staged token and passes the same
# file without it. Runs pre-commit on a scratch repository, which fetches the
# pinned detect-secrets hook repository on first use, so it cannot be part of
# `just lint`: the flake's `pre-commit-check` runs that lint in a sandbox with
# no network.
test-secret-scan:
    bash tests/test_secret_scan_refuses_a_token.sh

# Documentation-site recipes (delegating to docs/book-isonim)
dev-docs *args:
    just -f docs/book-isonim/Justfile --working-directory docs/book-isonim dev-docs {{args}}

build-docs:
    just -f docs/book-isonim/Justfile --working-directory docs/book-isonim build

serve-docs:
    just -f docs/book-isonim/Justfile --working-directory docs/book-isonim serve-docs

open-docs *args:
    just -f docs/book-isonim/Justfile --working-directory docs/book-isonim open-docs {{args}}

# runquota's downstream lane: build and test one consumer (reprobuild,
# codetracer; `.github/downstream-consumers`) at its `dev` head against THIS
# committed runquota revision, with the consumer's runquota flake input
# relocked to it. Needs nix and a consumer checkout beside this one
# (../<consumer>). The Windows leg is `test-downstream-windows`. Both run in
# .github/workflows/downstream.yml; the rule is docs/ci.md, "The downstream
# lane".
test-downstream consumer:
    bash scripts/downstream_lane.sh {{consumer}}

# The same lane's Windows leg: no Nix; the consumer's own env.ps1 and a
# native compile with RUNQUOTA_SRC naming this checkout.
test-downstream-windows consumer:
    pwsh -NoProfile -File scripts/downstream_lane_windows.ps1 -Consumer {{consumer}}

# Compile the CI engine's real reader (the fleet Reprobuild pin) against the
# shipping lock. Needs adjacent metacraft-github-actions (pins/reprobuild.json)
# and Reprobuild Git checkouts, the latter containing the pinned revision.
test-ci-engine-lock:
    python3 tests/test_ci_engine_reads_committed_lock.py
