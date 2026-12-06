## EVERY CI JOB THAT RUNS THE SUITE ON LINUX GIVES IT USER NAMESPACES FIRST.
##
## The suite's namespace tests (`t_class_sockets`,
## `t_session_group_admission`, `t_foreign_namespace_client`,
## `t_stats_table_on_a_full_filesystem`) need an unprivileged user to be able
## to use a user namespace. GitHub's hosted `ubuntu-24.04` and
## `ubuntu-24.04-arm` images, which `reusable-choose-runner.yml` selects for
## this public repository, restrict that through AppArmor
## (`kernel.apparmor_restrict_unprivileged_userns=1`), and with the
## restriction in place those four tests failed on every hosted Linux leg.
## `scripts/ci_allow_user_namespaces.sh` lifts it (and does nothing on a host
## without it); this contract holds every job that runs the suite on Linux
## to that step, ahead of the suite, so a new suite job, or a reordered one,
## cannot drop it silently.
##
## THE SAME FILE HOLDS THE SECOND RUNNER SETUP, THE DELEGATED CGROUP. The
## cgroup tests take their root from the user's systemd-delegated subtree
## (`tests/support/cgroup_test_root.nim`), and a hosted runner starts each
## step outside it, so they skipped on every hosted Linux leg.
## `scripts/ci_run_in_user_scope.sh` runs the suite in a delegated scope of
## the runner user's own systemd manager; the second suite below holds the
## `ci.yml` jobs' suite steps to it.
##
## A source contract over the real workflow files, the same shape as
## `t_workflow_triggers`: GitHub runs steps in the order written, so the
## order in the file is the order on the runner. No mocks and no CI run.

import std/[os, strutils, unittest]

const
  workflowDir = currentSourcePath().parentDir().parentDir().parentDir() /
    ".github" / "workflows"
  allowStep = "run: bash scripts/ci_allow_user_namespaces.sh"
  linuxOnly = "if: runner.os == 'Linux'"

proc jobBlock(workflow, job: string): string =
  ## The text of the top-level job `job`: from its `  <job>:` line under
  ## `jobs:` to the next job key at the same indentation.
  var inJobs = false
  var found = false
  for line in workflow.splitLines():
    if line == "jobs:":
      inJobs = true
      continue
    if not inJobs:
      continue
    let isJobKey = line.len > 2 and line.startsWith("  ") and
      line[2] notin {' ', '#'} and line.endsWith(":")
    if isJobKey:
      if found: break
      found = line == "  " & job & ":"
    if found:
      result.add line & "\n"
  doAssert found, "workflow has no job " & job

proc stepIndex(jobText, needle: string): int =
  ## The `- name:` step that contains `needle`, counted from 0; -1 if none.
  var index = -1
  for line in jobText.splitLines():
    if line.strip().startsWith("- name:") or line.strip().startsWith("- uses:"):
      inc index
    if needle in line:
      return index
  -1

proc stepText(jobText, needle: string): string =
  ## The whole step that contains `needle`.
  var current = ""
  for line in jobText.splitLines():
    let stripped = line.strip()
    if stripped.startsWith("- name:") or stripped.startsWith("- uses:"):
      if needle in current: return current
      current = ""
    current.add line & "\n"
  if needle in current: current else: ""

template checkAllowsBefore(file, job, suiteRun: string) =
  ## A template, not a proc: `check` marks the enclosing `test` FAILED only
  ## when it expands inside it. From a proc it would only set the exit code,
  ## and the case would still be reported `[OK]`.
  let text = jobBlock(readFile(workflowDir / file), job)
  checkpoint file & " job " & job & ", suite step: " & suiteRun
  let allow = stepIndex(text, allowStep)
  let suite = stepIndex(text, suiteRun)
  check suite >= 0
  check allow >= 0
  check allow < suite
  # Linux only: the macOS leg has neither the switch nor `unshare`, and the
  # step must never be what fails it.
  check linuxOnly in stepText(text, allowStep)

suite "CI provides unprivileged user namespaces to the suite":
  test "ci.yml test lifts the restriction before just test":
    checkAllowsBefore("ci.yml", "test", "--command just test")

  test "ci.yml test-release lifts the restriction before just test-release":
    checkAllowsBefore("ci.yml", "test-release", "--command just test-release")

  test "ci-reprobuild.yml lifts the restriction before repro build and test":
    let text = jobBlock(readFile(workflowDir / "ci-reprobuild.yml"), "reprobuild")
    let allow = stepIndex(text, allowStep)
    check allow >= 0
    for suiteRun in ["run: dev-exec repro test", "run: dev-exec just test"]:
      checkpoint suiteRun
      let suite = stepIndex(text, suiteRun)
      check suite >= 0
      check allow < suite
    check linuxOnly in stepText(text, allowStep)

  test "the script lifts only the AppArmor switch and proves the result":
    # Vacuity guard for the cases above: the step they look for must do
    # what its name says.
    let script = readFile(workflowDir.parentDir().parentDir() / "scripts" /
      "ci_allow_user_namespaces.sh")
    check "sysctl -w kernel.apparmor_restrict_unprivileged_userns=0" in script
    check "unshare --user --map-root-user -- true" in script

suite "CI runs the suite in a delegated cgroup on Linux":
  const runInScope = "run: bash scripts/ci_run_in_user_scope.sh "

  test "ci.yml test runs just test through the delegated-scope wrapper":
    let text = jobBlock(readFile(workflowDir / "ci.yml"), "test")
    let step = stepText(text, "--command just test")
    checkpoint step
    check runInScope in step

  test "ci.yml test-release runs just test-release through the wrapper":
    let text = jobBlock(readFile(workflowDir / "ci.yml"), "test-release")
    let step = stepText(text, "--command just test-release")
    checkpoint step
    check runInScope in step

  test "the wrapper starts the user manager and runs in a delegated scope":
    # Vacuity guard: the wrapper the cases above look for must do what its
    # header says, and stay a no-op off Linux.
    let script = readFile(workflowDir.parentDir().parentDir() / "scripts" /
      "ci_run_in_user_scope.sh")
    check "loginctl enable-linger" in script
    check "systemd-run --user --scope" in script
    check "-p Delegate=yes" in script
    check "!= Linux" in script
