## The switches of enforcement below admission, resolved the way a LAUNCHING
## CLIENT resolves them: RunQuota's CLI launchers (`runquota run`, `acquire
## -- CMD`, `jobserver`), `runquota status`, and Reprobuild, which prints the
## capability record in its build header and run report.
##
## WHY ONE MODULE. The client variable and the host file's `[enforcement]`
## table decide three switches: `cgroups` (Linux), `qos` (macOS) and
## `job-priority` (Windows) (RunQuota-Host-Configuration.md § "Enforcement
## below admission"). Each consumer used to resolve them itself, and they
## drifted: Reprobuild's record read the cgroup switch from the host file but
## the other two from the environment only, so a host file that turned `qos`
## on had the launchers apply the background policy while the build header
## said it was off. Every consumer now resolves them here, so the record
## cannot say anything other than what the launchers do.
##
## PRECEDENCE, for every switch: the client variable decides when it is set
## (`off` wins over everything), and the host file is read only when it is
## not; a file that does not set the key gives the switch's default; a file
## that cannot be read or parsed leaves the switch off and says why: a
## launcher never fails over a setting it only consults.
##
## `hostConfig` names another host file than the system's: tests only.

import std/[options, os, strutils]

import runquota_core/memory_cap
import runquota_daemon/host_config
import runquota_process/cgroup_placement
import runquota_process/enforcement
import runquota_process/job_priority
import runquota_process/qos_priority

type
  LauncherSwitch* = object
    ## A `qos` or `job-priority` switch as a launcher resolved it.
    on*: bool
      ## Whether the launcher applies the mechanism.
    offReason*: string
      ## Why it is off, for the capability record's gap; "" when on.

proc unreadableHostFile(problem: string): string =
  ## The reason a switch is off because the host file could not be read.
  "the host file could not be read (" & problem & ")"

proc placementSwitch*(rootEnv: string;
                      setting: proc (problem: var string): Option[bool]):
    tuple[switchOn, byDefault: bool; problem: string] =
  ## The host switch a launcher hands `currentCgroupRoot`: with
  ## `RUNQUOTA_CGROUP_ROOT` set the variable decides and the host file is
  ## not read (`setting` is not called); otherwise the file's
  ## `[enforcement] cgroups`, or `DefaultCgroupsOn` with `byDefault` when
  ## the file does not set it, so a default the host cannot have resolves
  ## to off. A file that cannot be read or parsed turns placement OFF, with
  ## `problem`: a broken file must not turn on what it may have turned off.
  if rootEnv.strip().len > 0:
    return (false, false, "")
  var problem = ""
  let value = setting(problem)
  if problem.len > 0:
    return (false, false, problem)
  (value.get(DefaultCgroupsOn), value.isNone, "")

proc launcherCgroupRoot*(mayAsk = true;
                         hostConfig = hostConfigPath): CgroupRoot =
  ## The cgroup root a launcher places trees under: the variable, then the
  ## host file's `[enforcement] cgroups`, on by default on Linux
  ## (`DefaultCgroupsOn`). A default the host cannot have resolves to off
  ## with the reason (`resolveCgroupRoot`'s `switchByDefault`). A host file
  ## that cannot be read or parsed leaves placement off and says why.
  ## `mayAsk` false for a command that only reports or adjusts (`status`,
  ## `session set`, a build header): it never asks systemd or records
  ## anything, and a caller's cgroup whose delegation is not yet known reads
  ## as such.
  let (switchOn, byDefault, problem) = placementSwitch(
    getEnv(CgroupRootEnvVar),
    proc (problem: var string): Option[bool] =
      enforcementCgroupsSetting(problem, hostConfig))
  result = currentCgroupRoot(switchOn, mayAsk, switchByDefault = byDefault)
  if problem.len > 0:
    result.reason = "off: " & unreadableHostFile(problem)

proc launcherQosSwitch*(hostConfig = hostConfigPath): LauncherSwitch =
  ## The `qos` switch (macOS: the background policy for reclaimed and `low`
  ## trees): `RUNQUOTA_QOS`, then the host file's `[enforcement] qos`, off
  ## when absent. Resolved on any OS (the record of another OS can be asked
  ## for); only a macOS launcher applies it (`launcherQosOn`).
  var hostOn = false
  var problem = ""
  if getEnv(QosEnvVar).strip().len == 0:
    hostOn = enforcementQosOn(problem, hostConfig)
  result.on = currentQosOn(hostOn)
  if not result.on:
    result.offReason =
      if problem.len > 0: unreadableHostFile(problem)
      else: qosOffReason(hostOn)

proc launcherJobPrioritySwitch*(hostConfig = hostConfigPath):
    LauncherSwitch =
  ## The `job-priority` switch (Windows: each leased tree's Job Object forced
  ## to its group's priority class): `RUNQUOTA_JOB_PRIORITY`, then the host
  ## file's `[enforcement] job-priority`, off when absent. Resolved on any
  ## OS; only a Windows launcher applies it (`launcherJobPriorityOn`).
  var hostOn = false
  var problem = ""
  if getEnv(JobPriorityEnvVar).strip().len == 0:
    hostOn = enforcementJobPriorityOn(problem, hostConfig)
  result.on = currentJobPriorityOn(hostOn)
  if not result.on:
    result.offReason =
      if problem.len > 0: unreadableHostFile(problem)
      else: jobPriorityOffReason(hostOn)

proc launcherQosOn*(): bool =
  ## Whether this launcher applies its group's priority policy to each
  ## leased tree (`runquota_process/qos_priority`): `launcherQosSwitch` on
  ## macOS; always off elsewhere, where there is no such policy to apply
  ## (and no host file is read for it).
  when defined(macosx): launcherQosSwitch().on
  else: false

proc launcherJobPriorityOn*(): bool =
  ## Whether this launcher forces each leased tree's Job Object to its
  ## group's priority class: `launcherJobPrioritySwitch` on Windows; always
  ## off elsewhere, where there are no Job Objects to limit (and no host file
  ## is read for it).
  when defined(windows): launcherJobPrioritySwitch().on
  else: false

proc launcherEnforcementRecord*(root: CgroupRoot;
                                memoryCapMode = mcmOff;
                                hostConfig = hostConfigPath;
                                os = hostOsName()): EnforcementRecord =
  ## The capability record of what a launcher on this host applies below
  ## admission (Build-Engine-And-Scheduler.md § "Enforcement below
  ## admission", "Capability records"): `root` the launcher's cgroup root
  ## (`launcherCgroupRoot`, probed here without creating anything), the
  ## `qos` switch on macOS and the `job-priority` switch on Windows resolved
  ## from the variable and `hostConfig` as the launchers resolve them, and
  ## `memoryCapMode` the memory-cap mode the caller resolved. `os` is the
  ## host's; a test names another to read that OS's record.
  var qos, jobPriority: LauncherSwitch
  case os
  of "macos": qos = launcherQosSwitch(hostConfig)
  of "windows": jobPriority = launcherJobPrioritySwitch(hostConfig)
  else: discard
  let memory =
    when defined(linux): probeMemory(root)
    else: MemoryProbe()
  enforcementRecordFor(os, root, probeRoot(root),
    jobPriority.on, jobPriority.offReason, qos.on, qos.offReason, memory,
    memoryCapMode)
