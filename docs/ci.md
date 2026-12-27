# What CI Runs

Every `Justfile` recipe is listed below once, with where CI runs it or why CI
does not. `scripts/check_recipe_schedule.sh` (part of `just lint`) holds this
table to the `Justfile` and to `.github/workflows/`: a recipe without a row, a
`ci` row whose workflow does not call the recipe, or a recipe CI does not run
with no reason given fails the lint. So a new test recipe has to be scheduled,
or documented here as manual with its reason, in the same change that adds it.

Classes:

- **ci**: a workflow in "Runs in" calls `just <recipe>`, or the command in
  "Signature" when the workflow calls the recipe's script directly.
- **within**: the recipe's command is part of the recipe in "Runs in", and CI
  runs that recipe.
- **alias**: another name for the recipe in "Runs in".
- **tool**: a developer command that asserts nothing, such as a build or a
  formatter.
- **bench**: a measurement that writes a report and has no pass or fail.
- **manual**: a gate that CI does not run. A recipe may stay manual only when
  it needs something CI does not have, and the reason must be recorded here.

<!-- recipe-schedule:begin -->
| Recipe | Class | Runs in | Signature | Notes |
|---|---|---|---|---|
| `default` | alias | `lint` | | |
| `build` | ci | `ci-reprobuild.yml` | | Cross-check of `repro build`, on every platform of that workflow. |
| `test` | ci | `ci.yml` | | Linux x64, Linux ARM64 and macOS ARM64; `ci-reprobuild.yml` runs it too. On Linux the apps and test programs are compiled with `-Og` (`scripts/lib/build_mode.sh`), so a change to atomics, fences or shared memory needs `just test-release` before it lands. |
| `t` | alias | `test` | | |
| `test-hub` | manual | | | The fleet hub's suite (`hub-tests/`), run as `nix develop .#hub --command just test-hub`: every test starts a real ClickHouse server, which only the `hub` dev shell carries (its closure is about 1.4 GB, so the default shell does not). No CI job runs it yet; one is to be added, on Linux x64, before the hub is deployed. Without a server its tests fail rather than skip. |
| `test-release` | ci | `ci.yml` | | The suite compiled with `-d:release`, job `test-release`, on Linux x64 and Linux ARM64. A memory-ordering defect need not show in a debug build, and ARM64 is the weakly ordered host. Runs in addition to `just test`. |
| `lint` | ci | `ci.yml` | | |
| `format` | tool | | | Rewrites sources. `just lint` checks the formatting. |
| `fmt` | alias | `format` | | |
| `bump-version` | tool | | | Edits the version for a release. |
| `build-package` | ci | `ci.yml` | | Job `packages`: `tarball`, `deb`, `rpm`, `arch` and `nix` on Linux x64, with the Reprobuild CLI that `pins/reprobuild.json` in metacraft-github-actions names. The Windows channels, `msi` and `scoop`, are not run by CI yet. Both come from one Windows build of the packaging recipe, and that build fails at the pinned Reprobuild: its Windows monitor cannot start a 32-bit root process, and WiX v3's `candle.exe` is one (`child is a 32-bit (WOW64) process but the 32-bit shim is missing`). A Windows job is to be added here once the pinned Reprobuild runs 32-bit tools. Until then the release workflow builds and checks the MSI and Scoop artifacts that are shipped, with the same `scripts/verify_windows_package.ps1` (`docs/releasing.md`). |
| `verify-package` | ci | `ci.yml` | | Job `packages`, over each Linux artifact `build-package` produced. |
| `bench` | bench | | | Writes `bench-results/benchmark_results.json`. |
| `bench-quick` | bench | | | `just bench --quick`. |
| `bench-runquota-process-execution` | bench | | | Writes a JSON report. |
| `bench-overhead-gate` | manual | | | A pass/fail gate (exit 0 pass, 1 fail, 3 inconclusive), but it needs a quiet host: it resolves a ±0.5 % confidence interval on wall and CPU time, and a shared CI runner's noise makes that inconclusive rather than a result. Its default case also needs a Reprobuild engine built against this checkout, which no CI job builds. Its instrument is tested in the suite (`tests/integration/t_overhead_gate_detects_overhead.nim`). Run it by hand before changing what a measurement costs. |
| `bench-runquota-ipc` | bench | | | Writes a JSON report. |
| `bench-observation-write-path` | bench | | | Writes a JSON report. |
| `bench-socket-baseline` | bench | | | Writes a JSON report; needs a built sibling `reprobuild` checkout. |
| `repomix` | tool | | | Writes a source snapshot. |
| `check-repo-requirements` | within | `lint` | `bash scripts/check_repo_requirements.sh` | |
| `check-static-helpers` | within | `test` | `bash scripts/static_helper_gate.sh` | |
| `test-dev-shell` | ci | `ci.yml` | | Job `test`, on every leg. The test enters `nix develop` itself, from a scratch repository and from a copy of this one. |
| `test-flake-lint-check` | ci | `ci.yml` | | Job `lint`, on every leg. The test runs `nix build` of `checks.<system>.pre-commit-check` itself, on a scratch copy of this tree and on one that `just lint` refuses, so it cannot be part of `just lint`, which that check runs. |
| `test-secret-scan` | manual | | | Run it after changing `.pre-commit-config.yaml`, `.secrets.baseline` or `scripts/detect_secrets_github_pat.py`. No workflow runs it yet. It fetches the pinned detect-secrets hook repository, so it cannot be part of `just lint`, which the flake's sandboxed `pre-commit-check` runs. The secret scan itself runs on every commit. |
| `dev-docs` | tool | | | Serves the documentation site locally. |
| `build-docs` | tool | | | Builds the documentation site; `docs-pages.yml` builds and deploys it, after running the book's own `test` recipe (`docs/book-isonim/Justfile`) in the book's flake shell. |
| `serve-docs` | tool | | | Serves the documentation site locally. |
| `open-docs` | tool | | | Opens the documentation site. |
| `test-ci-engine-lock` | ci | `ci-reprobuild.yml` | `python3 tests/test_ci_engine_reads_committed_lock.py` | Linux legs, against the engine the workflow installed. |
| `test-downstream` | ci | `downstream.yml` | | The downstream lane's Linux legs: jobs `reprobuild` and `codetracer`, Linux x64, each against the consumer's `dev` head; see "The downstream lane" below. |
| `test-downstream-windows` | ci | `downstream.yml` | `scripts/downstream_lane_windows.ps1 -Consumer` | The downstream lane's Windows legs: jobs `reprobuild-windows` and `codetracer-windows`, Windows x64, which call the driver directly from `pwsh`. |
<!-- recipe-schedule:end -->

## Pull Requests From Forks

A job that can run on our own runners, and a job that chooses a runner, runs
for a pull request only when its branch is in this repository. For a pull
request from a fork these jobs are skipped, and GitHub reports a skipped job
as successful, so a green result there says nothing about the change. To test
such a change, a maintainer puts its commits on a branch of this repository.
Jobs that name a GitHub-hosted image outright need not carry the condition.
`tests/unit/t_workflow_triggers.nim` fails when a job of a workflow that runs
on pull requests lacks the condition.

## What the Linux Runners Must Provide

The Linux legs run on GitHub's hosted `ubuntu-24.04` and `ubuntu-24.04-arm`
images, which `reusable-choose-runner.yml` selects for this public repository,
or on the self-hosted fleet when it does not.

**Unprivileged user namespaces.** `t_class_sockets`,
`t_session_group_admission`, `t_foreign_namespace_client`,
`t_stats_table_on_a_full_filesystem` and `t_nix_hook_holder_groups` use
`unshare --user` to get a second
kernel uid, real accounts or a private mount without root. Ubuntu 23.10 and
later restrict that through AppArmor
(`kernel.apparmor_restrict_unprivileged_userns=1`): the namespace is created,
but the process has no capabilities in it, so the tests cannot map their ids.
Every job that runs the suite on Linux (`ci.yml` `test` and `test-release`,
`ci-reprobuild.yml`) therefore runs `scripts/ci_allow_user_namespaces.sh`
first. It lifts the switch with the hosted image's passwordless `sudo`, does
nothing on a host without the switch, and fails the step, naming the switch,
where it is on and cannot be lifted. `tests/unit/t_ci_user_namespaces.nim`
holds each of those jobs to the step. Lifting the switch in CI is the
operator's ruling of 2026-12-05: the step stays on the hosted runners rather
than moving these legs to runners without the restriction. The hosted images
are discarded after each job, so the change does not outlive the job.

**A delegated cgroup.** The cgroup tests (`t_cgroup_placement`,
`t_memory_cap_linux`, `t_priority_enforcement`, `t_group_weight_race` and the
others that take a root from `tests/support/cgroup_test_root.nim`) place
process trees below the user's own systemd-delegated subtree,
`user@<uid>.service`, the way RunQuota does. They find it from the cgroup the
test runs in. A hosted runner starts each step in
`/system.slice/hosted-compute-agent.service`, outside any user subtree, so
those tests skipped on every hosted Linux leg. The `ci.yml` `test` and
`test-release` jobs therefore run the suite through
`scripts/ci_run_in_user_scope.sh`. On Linux it starts the runner user's
systemd manager (`loginctl enable-linger`, with the hosted image's
passwordless `sudo`) and runs the suite in a delegated scope of it
(`systemd-run --user --scope -p Delegate=yes`). It is a no-op off Linux and
where the process is already inside its user's subtree. It fails the step,
naming what is missing, where the manager, its bus or the cpu and memory
controllers do not appear. This is the promotions manager's decision of
2026-12-06, consistent with the operator's ruling on the user-namespace step.
`tests/unit/t_ci_user_namespaces.nim` holds both jobs to it.

**`unshare` and `nsenter` from the dev shell.** The second-uid case of
`t_session_group_admission` maps two id ranges with two `--map-users` options,
and util-linux before 2.40 keeps only the last one; the hosted Ubuntu 24.04
image ships 2.39.3. The Linux dev shell therefore puts util-linux's `unshare`
and `nsenter` on `PATH` (only those two: `newuidmap` and `newgidmap` stay the
host's set-user-id ones), and the case fails naming the version where the
`unshare` it finds maps only one range.

On a host that still refuses, these tests fail and name the prerequisite
(`tests/support/user_namespaces.nim`, or the test's own probe); they do not
skip. To run them on such a
host by hand, run `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`.

**A Nix the tests support.** `t_nix_daemon_builds_within_budget` runs the
`nix-daemon` and `nix-build` it finds on `PATH`: the host's Nix. The hosted
images get upstream Nix from the Determinate Systems installer that
`setup-nix` runs (2.36.0 on 2026-12-04); the self-hosted fleet runs its own.
The test and the build hook work with both the fork-per-connection daemon
(Nix 2.34, 2.35) and the re-executing one of Nix 2.36.

## The downstream lane

runquota is a library other repositories compile against and pin, and a
daemon whose package they run. A consumer's own CI meets a runquota change
only when it next moves its pin, which is after the change has reached
runquota's `dev`. That is how a removed API (`LeaseFinishOutcome`) and two
Windows-only compile errors (an unguarded `posix.close` in `runquota_ipc`, and
unguarded `std/posix` and `shm_lease/*` imports in `runquota_stats_table`'s
publisher) were found downstream instead of here.

So `.github/workflows/downstream.yml` builds and tests every consumer named in
`.github/downstream-consumers` (today reprobuild and CodeTracer) at the
consumer's `dev` head against each runquota pull request from a branch of this
repository and each push to `dev`, on Linux x64 and on Windows x64. Everything
the consumer builds against other than runquota stays at the consumer's own
pins, so a red lane means this runquota commit breaks that consumer as it
stands: the consumer moves with runquota, or the runquota change is reworked.
The lane is never made green by dropping a consumer, narrowing a leg or
skipping a test. It is not a required check.

- **Linux** (`just test-downstream <consumer>`, `scripts/downstream_lane.sh`):
  relocks the consumer's runquota flake input to this commit
  (`nix flake lock --override-input`, with `shallow=1` for a shallow
  checkout; when that input `follows` another input's runquota, as
  CodeTracer's `runquota` follows `reprobuild/runquota-src`, the followed
  input is relocked), reads the lock back and evaluates the consumer's flake
  and fails unless both see this commit, checks that
  runquota's own dependency pins (nim-shm-lease) arrived with it through the
  nested lock, runs the consumer's leg, and restores the consumer's
  `flake.lock`. The reprobuild leg builds the engine and runs every reprobuild
  test that imports a runquota module, in reprobuild's dev shell, whose
  `runquotad` is then built from this commit too. The CodeTracer leg builds
  `ct` and `ct-test` from CodeTracer's Nix package and runs `ct test run`.
- **Windows** (`just test-downstream-windows <consumer>`,
  `scripts/downstream_lane_windows.ps1`): no Nix. The leg enters the
  consumer's own `env.ps1`, sets `RUNQUOTA_SRC` to this checkout (and refuses a
  `../runquota` beside the consumer that is not this checkout), places the
  other sources the covered code needs beside the consumer at the revisions
  the consumer's committed `flake.lock` locks, and compiles natively with the
  consumer's `config.nims`: reprobuild's RunQuota client (and runs the tests in
  its `libs/repro_runquota/tests/`), and every CodeTracer module that imports a
  runquota module. CodeTracer publishes no Windows build, so a native compile
  is what there is to protect there.

Both drivers refuse an uncommitted change in either checkout, print
`TEST-COUNTS: executed=N passed=N failed=N skipped=0`, and never skip. The lane
sets no time limit of its own: its bound is the job's `timeout-minutes`, and a
lane stopped by a signal (a job timeout or cancellation) records the
interruption as a failed check, so a consumer that hangs leaves the lane red,
never green.
`tests/unit/t_ci_downstream_lane.nim` fails `just test` when a consumer leaves
the table or the workflow, a row lacks either leg, or the workflow stops running
on pull requests; `tests/test_downstream_lane_substitutes_runquota.sh` tests the
Linux substitution against a synthetic consumer.
