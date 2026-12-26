## A minimal SCM-compliant Windows service that runs ONE command as whichever
## account the SCM started it under (`NT AUTHORITY\LocalService`,
## `NT AUTHORITY\NetworkService`, ...), then stops itself.
##
## WHY THIS EXISTS. `t_participant_reads_aggregates_only`-equivalent tests
## need a genuinely distinct, real, non-administrator Windows identity for
## "the participant" -- the Windows analogue of the POSIX test's Nix build
## users, which Windows has no equivalent of. The built-in service SIDs
## (`LocalService` S-1-5-19, `NetworkService` S-1-5-20) are real, always
## present on every Windows host, and never administrators -- exactly what
## is needed, with no new account to create and nothing to mock. The
## standard way anything runs AS those SIDs is as a Windows service (the
## account has no interactive logon), so this is the smallest program that
## qualifies as one.
##
## USAGE: installed with `sc.exe create <name> binPath= "<this.exe> <verb>
## <args...>" obj= "NT AUTHORITY\LocalService" type= own start= demand`, then
## `sc.exe start <name>`. One-shot: never responds meaningfully to a stop
## control (there is nothing to stop; the real work either runs to
## completion, or to its own stop signal, before SERVICE_STOPPED goes out).
##
## * `run <outFile> <command...>`: runs `cmd.exe /c <command...>` (merged
##   stdout+stderr) to completion and writes its output to `<outFile>`. For
##   a client command that itself polls a release/stop flag and exits on its
##   own (as `participant_client declare-pool` and the POSIX fixture's
##   held-lease scripts do) -- this blocks exactly as long as that takes.
## * `daemonize <outFile> <stopFlag> <exe> <args...>`: starts `<exe> <args...>`
##   WITHOUT waiting (it is meant to run indefinitely, like `runquotad`),
##   polls for `<stopFlag>` to appear, then terminates it (`terminate`, then
##   `kill` if that is not enough -- the same cascade
##   `windows_daemon_fixture.stop` uses) and writes a short completion line
##   to `<outFile>`. What `<exe>` prints meanwhile goes to
##   `<outFile>.debug`, beside the helper's own lines: a daemon that cannot
##   start says why there. This is how a daemon the test needs to run under a
##   DIFFERENT account than the elevated-administrator reader gets
##   launched: the elevated-administrator check (`elevatedAdministrator`)
##   is otherwise impossible to test in isolation from the "same account as
##   the daemon" check, when there is only one real admin-capable account to
##   test with.
import std/[os, osproc, strutils]
import winlean
import bounded_tool_windows

type
  ServiceStatus = object
    serviceType, currentState, controlsAccepted, win32ExitCode,
      serviceSpecificExitCode, checkPoint, waitHint: uint32

  ServiceTableEntryW = object
    serviceName: WideCString
    serviceProc: proc(argc: uint32; argv: pointer) {.stdcall.}

const
  ServiceWin32OwnProcess = 0x10'u32
  ServiceRunning = 0x4'u32
  ServiceStopped = 0x1'u32
  AcceptStop = 0x1'u32

proc startServiceCtrlDispatcherW(table: ptr ServiceTableEntryW): WINBOOL {.
  stdcall, dynlib: "advapi32.dll", importc: "StartServiceCtrlDispatcherW".}
proc registerServiceCtrlHandlerExW(name: WideCString;
  handler: proc(control, eventType: uint32; eventData, context: pointer):
    uint32 {.stdcall.}; context: pointer): Handle {.
  stdcall, dynlib: "advapi32.dll", importc: "RegisterServiceCtrlHandlerExW".}
proc setServiceStatusW(handle: Handle; status: ptr ServiceStatus): WINBOOL {.
  stdcall, dynlib: "advapi32.dll", importc: "SetServiceStatus".}

var gStatusHandle: Handle = 0
var gOutFile: string
var gVerb: string
var gRunCommand: string
var gDaemonStopFlag, gDaemonExe: string
var gDaemonArgs: seq[string]

proc setStatus(state: uint32): int =
  var status = ServiceStatus(serviceType: ServiceWin32OwnProcess,
    currentState: state,
    controlsAccepted: (if state == ServiceRunning: AcceptStop else: 0'u32),
    waitHint: 15 * 60 * 1000'u32)
    ## 15 minutes: the longest a declare-pool participant_client is ever
    ## asked to hold a session open.
  int(setServiceStatusW(gStatusHandle, addr status))

proc controlHandler(control, eventType: uint32; eventData,
    context: pointer): uint32 {.stdcall.} =
  # Also invoked on an SCM-owned foreign thread; see `serviceMain`. This
  # handler does nothing GC-managed, but setting up costs nothing and
  # removes the question if that ever changes.
  setupForeignThreadGc()
  0'u32 # NO_ERROR. One-shot: there is nothing a STOP control should do.

proc debugLog(line: string) =
  try:
    let f = open(gOutFile & ".debug", fmAppend)
    f.writeLine(line)
    f.close()
  except CatchableError: discard

proc serviceMain(argc: uint32; argv: pointer) {.stdcall.} =
  # FOREIGN THREAD: the SCM invokes this on a thread it created itself,
  # never through Nim's own thread machinery, so Nim's thread-local
  # allocator was never initialized here -- every GC-managed operation
  # below (strings, `writeLine`, exceptions) would otherwise crash with
  # no diagnostic (confirmed: the process died, SCM reported
  # ERROR_PROCESS_ABORTED, before even the first debug line landed).
  setupForeignThreadGc()
  debugLog("serviceMain entered")
  gStatusHandle = registerServiceCtrlHandlerExW(newWideCString("RQIdTest"),
    controlHandler, nil)
  debugLog("registerServiceCtrlHandlerExW -> " & $gStatusHandle)
  let ok1 = setStatus(ServiceRunning)
  debugLog("setStatus(running) -> " & $ok1)
  try:
    if gVerb == "daemonize":
      var process = startProcess(gDaemonExe, args = gDaemonArgs,
        options = {poStdErrToStdOut, poUsePath})
      debugLog("daemonize: started, waiting for stop flag " &
        gDaemonStopFlag)
      proc passOutputOn() =
        # Read while the process runs, so it never blocks on a full pipe.
        var text = ""
        readAvailable(process, text)
        if text.len > 0:
          debugLog("the process printed: " & text)
      while not fileExists(gDaemonStopFlag):
        passOutputOn()
        if not process.running:
          debugLog("daemonize: the process exited on its own before " &
            "the stop flag appeared")
          break
        sleep(200)
      if process.running:
        process.terminate()
        discard process.waitForExit(10_000)
      if process.running:
        process.kill()
        discard process.waitForExit(10_000)
      passOutputOn()
      process.close()
      writeFile(gOutFile, "daemonize: stopped\n")
      debugLog("daemonize: stopped")
    else:
      let output = execProcess("cmd.exe", args = ["/c", gRunCommand],
        options = {poStdErrToStdOut, poUsePath})
      writeFile(gOutFile, output)
      debugLog("run: command ran, output length " & $output.len)
  except CatchableError as error:
    debugLog("command raised: " & error.msg)
    try: writeFile(gOutFile, "rq_identity_service: " & error.msg)
    except CatchableError: discard
  let ok2 = setStatus(ServiceStopped)
  debugLog("setStatus(stopped) -> " & $ok2)

proc main() =
  let params = commandLineParams()
  if params.len < 3:
    stderr.writeLine("usage: rq_identity_service run <outFile> <command...> | " &
      "rq_identity_service daemonize <outFile> <stopFlag> <exe> <args...>")
    quit(2)
  gVerb = params[0]
  gOutFile = params[1]
  case gVerb
  of "run":
    gRunCommand = params[2 .. ^1].join(" ")
  of "daemonize":
    if params.len < 5:
      stderr.writeLine("usage: rq_identity_service daemonize <outFile> " &
        "<stopFlag> <exe> <args...>")
      quit(2)
    gDaemonStopFlag = params[2]
    gDaemonExe = params[3]
    gDaemonArgs = params[4 .. ^1]
  else:
    stderr.writeLine("rq_identity_service: unknown verb " & gVerb)
    quit(2)
  # SCM-terminated array: a trailing {nil, nil} entry marks its end.
  debugLog("main: verb=" & gVerb & " outFile=" & gOutFile)
  var table = [
    ServiceTableEntryW(serviceName: newWideCString(""),
      serviceProc: serviceMain),
    ServiceTableEntryW(serviceName: nil, serviceProc: nil)]
  if startServiceCtrlDispatcherW(addr table[0]) == 0:
    let err = osLastError().int
    debugLog("StartServiceCtrlDispatcherW failed, error " & $err)
    quit(1)
  debugLog("StartServiceCtrlDispatcherW returned normally")

main()
