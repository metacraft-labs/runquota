from runquota_process import CommandSpec, LaunchedProcess,
  ProcessBackendProfile, ProcessCompletion

type
  LibraryInfo* = object
    name*: string

  ExecutionState* = enum
    esWaitingForLease
    esStarting
    esRunning
    esFinished
    esReleased

  TerminationHooks* = object
    ## How a launcher takes part in the life of the command it runs under a
    ## lease, so that a signal which ends the launcher ends the command too.
    ## A library installs no signal handlers of its own accord: the program
    ## that owns the process passes these (`runquota acquire` does). A hook
    ## left nil is not called.
    beforeLaunch*: proc (): int {.closure, gcsafe, raises: [].}
      ## Called once the lease is granted, before anything is started. A
      ## number other than 0 is the signal that told the launcher to stop:
      ## nothing is started and the lease is given back.
    launch*: proc (spec: CommandSpec): LaunchedProcess {.closure, gcsafe.}
      ## Launches the command in place of `launchProcess`, and raises as that
      ## does. For a launcher that passes signals on: `launchForwarding`
      ## (`runquota_process/stop_forwarding`), which must be the program's
      ## choice, because a process has one set of signal handlers and may run
      ## many commands.
    stopEndsLeaf*: bool
      ## The launcher forwards its stop signals and takes the stop rule: a
      ## SIGTERM or SIGHUP ends the step's own leaf after the stop grace
      ## (`RUNQUOTA_STOP_GRACE`), and the lease is finished only once that
      ## leaf is empty (protocol spec, "A step ends with its launcher's
      ## stop"). Only with `launch` set to `launchForwarding`.
    stopGraceGiven*: int
      ## With `stopEndsLeaf`: the launcher's `--stop-grace` in milliseconds,
      ## or -1 when it was not given (`stopGraceMillisFor`).

  LeaseExecutionResult* = object
    state*: ExecutionState
    leafLines*: seq[string]
      ## The launcher's lines about the step's own leaf (`leafSettleLines`),
      ## for it to print with its other reports.
    leafHeld*: bool
      ## A stopped step's leaf still held processes: the lease was not
      ## finished, the daemon holds it until the leaf is empty.
    leaseId*: uint64
    process*: ProcessCompletion
    backend*: ProcessBackendProfile
    leaseFinishedSent*: bool
    leaseReleased*: bool
    stdoutBytes*: uint64
    stderrBytes*: uint64
    cgroupPath*: string
      ## The cgroup the tree ran in, or "" (`cgroupProblem` says why when a
      ## placement was asked for).
    cgroupProblem*: string
    memoryCapNote*: string
      ## "memory cap not enforced: <why>" when a kill-mode cap applied and
      ## the platform layer did not enforce it (`memoryCapNotEnforced`), ""
      ## when it did, when no cap applied, or when the cap is advisory. The
      ## launcher shows it.
    memoryCapReport*: string
      ## The report of a tree that passed its memory cap
      ## (`memoryCapReport`), "" when it did not. The launcher shows it.
    stoppedBySignal*: int
      ## The signal that arrived before the command was started
      ## (`TerminationHooks.beforeLaunch`), so that nothing ran; else 0.
    daemonLost*: string
      ## Why the finish or the release failed after the command had ended
      ## (the daemon was lost then: a client error or the socket's own, such
      ## as EPIPE), "" when both were answered. The command's verdict in
      ## `process` stands; only the run's statistics are lost with the
      ## daemon. The launcher says it once.
