## Runs one Windows tool with a time limit, for tests that drive `net`, `sc`,
## `reg`, `icacls` or a compiler.
##
## WHY. A wait without a limit turns one stuck tool into a silent stop of the
## whole test program, and the runner that ends it can only say that time ran
## out. Here the step has a name, and the error says which step it was and
## what the tool had printed until then.
##
## THE OUTPUT IS READ WHILE THE TOOL RUNS, before its exit is waited for: a
## tool that fills the pipe would otherwise never exit. It is read without
## blocking, and the end of the TOOL ends the reading, not the end of the
## pipe: a process the tool left behind can hold the pipe open for good.
##
## NO MOCKS: real processes.
when defined(windows):
  import std/[monotimes, os, osproc, strtabs, times, winlean]

  type
    ToolResult* = tuple[code: int, output: string]

    StepTimeout* = object of CatchableError
      ## A step did not end within its limit. The message names the step.

  proc readAvailable*(process: Process; text: var string) =
    ## Appends what the pipe holds now; never waits for more.
    let pipe = Handle(process.outputHandle)
    while true:
      var available: int32 = 0
      if not peekNamedPipe(pipe, lpTotalBytesAvail = addr available) or
          available <= 0:
        return
      let start = text.len
      var got: int32 = 0
      text.setLen(start + int(available))
      let ok = readFile(pipe, addr text[start], available, addr got, nil)
      text.setLen(start + (if ok == 0: 0 else: int(got)))
      if ok == 0 or got == 0:
        return

  proc announceStep*(step: string) =
    ## Prints that a step begins, at once: a buffered line would be lost with
    ## the process.
    echo "  step: ", step
    flushFile(stdout)

  proc runStep*(step, exe: string; args: openArray[string];
                limitSeconds = 60; env: StringTableRef = nil;
                announce = true): ToolResult =
    ## Runs ``exe`` and returns its exit code with its output, stderr
    ## included. Ends the tool and raises `StepTimeout` after
    ## ``limitSeconds``. Prints a line when it starts, so a run that is ended
    ## from outside shows where it was; ``announce = false`` is for a question
    ## that is asked again and again.
    if announce:
      announceStep(step)
    var process = startProcess(exe, args = args, env = env,
      options = {poStdErrToStdOut})
    defer: process.close()
    let deadline = getMonoTime() + initDuration(seconds = limitSeconds)
    var text = ""
    while true:
      # Asked before the pipe is read, so nothing the tool printed at its
      # end is lost.
      let ended = not process.running
      readAvailable(process, text)
      if ended:
        return (process.peekExitCode, text)
      if getMonoTime() >= deadline:
        process.terminate()
        discard process.waitForExit(5_000)
        readAvailable(process, text)
        raise newException(StepTimeout, "the step '" & step &
          "' did not end within " & $limitSeconds & " s; its output so far: " &
          (if text.len > 0: text else: "(none)"))
      sleep(20)
