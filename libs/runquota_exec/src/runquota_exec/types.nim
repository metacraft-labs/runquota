from runquota_process import ProcessBackendProfile, ProcessCompletion

type
  LibraryInfo* = object
    name*: string

  ExecutionState* = enum
    esWaitingForLease
    esStarting
    esRunning
    esFinished
    esReleased

  LeaseExecutionResult* = object
    state*: ExecutionState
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
    daemonLost*: string
      ## Why the finish or the release failed after the command had ended
      ## (the daemon was lost then: a client error or the socket's own, such
      ## as EPIPE), "" when both were answered. The command's verdict in
      ## `process` stands; only the run's statistics are lost with the
      ## daemon. The launcher says it once.
