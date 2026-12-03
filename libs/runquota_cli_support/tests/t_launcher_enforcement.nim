## The enforcement switches a launching client resolves
## (`runquota_cli_support/launcher_enforcement`), and the capability record
## built from them: the one resolution RunQuota's launchers, `runquota
## status` and Reprobuild's build header share.
##
## WHAT IS GUARDED.
##
## * `launcherQosSwitch` and `launcherJobPrioritySwitch` read the host file
##   when the client variable is unset: a file that turns the switch on turns
##   it on. Mutation: resolving from the environment only (the defect of
##   reprobuild-pm issue 2026-11-17, "enforcement record reads the qos and
##   job-priority switches from the environment only"): every "file on" row
##   goes red.
## * The variable decides when set, `off` winning over a file that turns the
##   switch on, `on` over a file that turns it off. Mutations: reading the
##   file first; letting the file's `on` beat the variable's `off`.
## * A file that does not set the key, a missing file and a file that cannot
##   be parsed leave the switch off, each with its own reason (the default,
##   or "the host file could not be read"). Mutation: reporting a broken file
##   as "off by default".
## * `launcherEnforcementRecord` for macOS and Windows carries the switch the
##   file sets: priority `degraded` / reclaimed `enforced` on macOS, priority
##   held by the Job Object priority class (`degraded`, for the urgent tier
##   only) on Windows, and with it off the gap names the reason.
##   Mutation: building the record from the environment-only defaults.
## * `launcherCgroupRoot` with an unreadable file is off and says why.
##
## NO MOCKS: real host files in a scratch directory, the real environment
## variables (saved and restored around each case), and the real record
## builder. Placement is kept off by `RUNQUOTA_CGROUP_ROOT=off` so no case
## writes or probes the user's real cgroup root.

import std/[os, strutils, unittest]

import runquota_cli_support/launcher_enforcement
import runquota_process
import runquota_process/cgroup_placement

let scratch = getTempDir() / ("rq-launcher-enforcement-" &
  $getCurrentProcessId())
createDir(scratch)

proc hostFile(name, body: string): string =
  ## A host file named `name` in the scratch directory, holding `body`.
  result = scratch / name
  writeFile(result, body)

proc withEnv(name, value: string; body: proc ()) =
  ## Runs `body` with `name` set to `value` ("" unsets it), restoring the
  ## previous value afterwards.
  let had = existsEnv(name)
  let previous = getEnv(name)
  if value.len == 0: delEnv(name) else: putEnv(name, value)
  try:
    body()
  finally:
    if had: putEnv(name, previous) else: delEnv(name)

proc entryOf(record: EnforcementRecord;
             mechanism: EnforcementMechanism): EnforcementEntry =
  for item in record.entries:
    if item.mechanism == mechanism:
      return item
  raise newException(KeyError, "no " & $mechanism & " entry")

let
  qosOnFile = hostFile("qos-on.toml", "[enforcement]\nqos = \"on\"\n")
  qosOffFile = hostFile("qos-off.toml", "[enforcement]\nqos = \"off\"\n")
  jobOnFile = hostFile("job-on.toml",
    "[enforcement]\njob-priority = \"on\"\n")
  jobOffFile = hostFile("job-off.toml",
    "[enforcement]\njob-priority = \"off\"\n")
  silentFile = hostFile("silent.toml", "[enforcement]\nmemoryCap = \"kill\"\n")
  brokenFile = hostFile("broken.toml", "[enforcement]\nqos = \"sometimes\"\n" &
    "job-priority = \"sometimes\"\n")
  absentFile = scratch / "absent.toml"
  placementOff = CgroupRoot(state: crsOff, reason: "test: placement off")

putEnv(CgroupRootEnvVar, "off")

suite "the qos switch a launching client resolves":
  test "the host file decides when RUNQUOTA_QOS is unset":
    withEnv(QosEnvVar, "", proc () =
      check launcherQosSwitch(qosOnFile) == LauncherSwitch(on: true)
      let off = launcherQosSwitch(qosOffFile)
      check not off.on
      check "does not set [enforcement] qos" in off.offReason)

  test "the variable decides when set, off winning":
    withEnv(QosEnvVar, "off", proc () =
      let off = launcherQosSwitch(qosOnFile)
      check not off.on
      check off.offReason == "turned off by RUNQUOTA_QOS=off")
    withEnv(QosEnvVar, "on", proc () =
      check launcherQosSwitch(qosOffFile).on
      check launcherQosSwitch(brokenFile).on)

  test "a silent, missing or broken file leaves it off, saying why":
    withEnv(QosEnvVar, "", proc () =
      for path in [silentFile, absentFile]:
        checkpoint(path)
        let off = launcherQosSwitch(path)
        check not off.on
        check off.offReason.startsWith("off by default")
      let broken = launcherQosSwitch(brokenFile)
      check not broken.on
      check broken.offReason.startsWith("the host file could not be read ("))

suite "the job-priority switch a launching client resolves":
  test "the host file decides when RUNQUOTA_JOB_PRIORITY is unset":
    withEnv(JobPriorityEnvVar, "", proc () =
      check launcherJobPrioritySwitch(jobOnFile) == LauncherSwitch(on: true)
      let off = launcherJobPrioritySwitch(jobOffFile)
      check not off.on
      check "does not set [enforcement] job-priority" in off.offReason)

  test "the variable decides when set, off winning":
    withEnv(JobPriorityEnvVar, "off", proc () =
      let off = launcherJobPrioritySwitch(jobOnFile)
      check not off.on
      check off.offReason == "turned off by RUNQUOTA_JOB_PRIORITY=off")
    withEnv(JobPriorityEnvVar, "on", proc () =
      check launcherJobPrioritySwitch(jobOffFile).on)

  test "a silent, missing or broken file leaves it off, saying why":
    withEnv(JobPriorityEnvVar, "", proc () =
      for path in [silentFile, absentFile]:
        checkpoint(path)
        check launcherJobPrioritySwitch(path).offReason.startsWith(
          "off by default")
      let broken = launcherJobPrioritySwitch(brokenFile)
      check not broken.on
      check broken.offReason.startsWith("the host file could not be read ("))

suite "the capability record a launching client builds":
  test "macOS: a host file that turns qos on is recorded on":
    withEnv(QosEnvVar, "", proc () =
      let on = launcherEnforcementRecord(placementOff,
        hostConfig = qosOnFile, os = "macos")
      check on.entryOf(emReclaimed).level == elEnforced
      check on.entryOf(emPriority).level == elDegraded
      check on.placementProblem == ""
      let off = launcherEnforcementRecord(placementOff,
        hostConfig = qosOffFile, os = "macos")
      check off.entryOf(emReclaimed).level == elDegraded
      check "does not set [enforcement] qos" in off.placementProblem)

  test "macOS: RUNQUOTA_QOS=off wins over the file, and the record says so":
    withEnv(QosEnvVar, "off", proc () =
      let off = launcherEnforcementRecord(placementOff,
        hostConfig = qosOnFile, os = "macos")
      check off.entryOf(emReclaimed).level == elDegraded
      check "RUNQUOTA_QOS=off" in off.placementProblem)

  test "Windows: a host file that turns job-priority on is recorded on":
    withEnv(JobPriorityEnvVar, "", proc () =
      let on = launcherEnforcementRecord(placementOff,
        hostConfig = jobOnFile, os = "windows")
      check on.entryOf(emPriority).level == elDegraded
      check "Job Object priority class" in on.entryOf(emPriority).how
      check on.placementProblem == ""
      let off = launcherEnforcementRecord(placementOff,
        hostConfig = jobOffFile, os = "windows")
      check off.entryOf(emPriority).level == elAdmissionOnly
      check "does not set [enforcement] job-priority" in
        off.entryOf(emPriority).gap)

suite "the cgroup root a launching client resolves":
  test "a broken host file leaves placement off and says why":
    withEnv(CgroupRootEnvVar, "", proc () =
      let broken = hostFile("cgroups-broken.toml",
        "[enforcement]\ncgroups = \"sometimes\"\n")
      let root = launcherCgroupRoot(mayAsk = false, hostConfig = broken)
      check root.state == crsOff
      check root.reason.startsWith("off: the host file could not be read ("))

removeDir(scratch)
