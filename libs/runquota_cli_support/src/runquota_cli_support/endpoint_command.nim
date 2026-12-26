## `runquota endpoint attest [--fd] -- COMMAND [ARG...]`: the attesting half
## of an endpoint attestation, put in front of the command that creates a
## user namespace, OUTSIDE it.
##
## A client inside a Linux user namespace that maps neither the daemon's
## account nor its group reads the endpoint as owned by the kernel's overflow
## ids, and its ordinary owner check refuses it. This verb makes that check
## here, where it can be made (`runquota_ipc.attestEndpoint`), and hands the
## result to the namespace as `RUNQUOTA_ENDPOINT_ATTESTED`. The client inside
## then accepts the endpoint only when the socket it reaches is the attested
## object (`runquota_ipc/endpoint_attestation`).
##
## IT IS AN EXEC WRAPPER, on the pattern of `systemd-socket-activate(1)`: it
## prepares the variable (and, with `--fd`, an inheritable `O_PATH`
## descriptor of the socket file) and then executes COMMAND in its own place
## (`execvp(3)`). A descriptor does not outlive the process that holds it, so
## executing is the only way the namespace's first process can inherit one.
##
## * EVERY descriptor and environment variable the caller gave is passed on
##   unchanged, except `RUNQUOTA_ENDPOINT_ATTESTED`: replaced when the
##   endpoint is attested, removed when it is not, so a stale attestation is
##   never carried on. The only descriptor this adds is the socket's: the
##   endpoint's directory is opened close-on-exec and closed before the exec,
##   so the command is never given a descriptor of a directory.
## * A REFUSAL STILL RUNS THE COMMAND. Whatever makes the check refuse (an
##   absent, untrusted or unreadable endpoint), one line goes to standard
##   error, no descriptor is opened, no variable is set, and COMMAND runs. A
##   creator that wraps every launch in the verb so never fails a launch
##   because the endpoint failed; the client inside then warns, or refuses
##   under `RUNQUOTA_STRICT`, as it would without the wrapper.
## * Exit status: COMMAND's own once it is executed; otherwise as `env(1)`
##   (https://www.gnu.org/software/coreutils/manual/html_node/env-invocation.html):
##   127 when COMMAND is not found, 126 when it cannot be run, 2 for a usage
##   error.

import std/os

when defined(posix):
  import std/posix
else:
  import std/osproc

import runquota_core/standard_streams
from runquota_ipc import defaultEndpoint, rendezvousPolicy, attestEndpoint,
  AttestationEnvVar, EndpointAttestResult

const EndpointUsage* =
  "  runquota endpoint attest [--fd] -- COMMAND [ARG...]\n" &
  "    checks the endpoint as a client would, from outside a user namespace\n" &
  "    that cannot name the daemon's account, sets RUNQUOTA_ENDPOINT_ATTESTED\n" &
  "    (path=<socket>;sockid=<dev>:<ino>) and executes COMMAND in its place.\n" &
  "    --fd also hands COMMAND an inherited descriptor of the socket file\n" &
  "    (fd=<n>). A refused endpoint is said on stderr and COMMAND runs without\n" &
  "    the attestation. Exit: COMMAND's; 127 not found, 126 cannot run, 2 usage\n"

const
  UsageExitCode = 2
  CannotRunExitCode = 126
  NotFoundExitCode = 127

proc runEndpoint*(args: seq[string]): int =
  ## The `endpoint` verb family; `args` follows the word `endpoint`.
  if args.len == 0 or args[0] != "attest":
    stderr.write("usage:\n" & EndpointUsage)
    return UsageExitCode
  var keepDescriptor = false
  var command: seq[string] = @[]
  var sawSeparator = false
  var i = 1
  while i < args.len:
    case args[i]
    of "--fd":
      keepDescriptor = true
    of "--":
      sawSeparator = true
      command = args[i + 1 .. ^1]
      break
    else:
      stderr.writeLine("runquota endpoint attest: unknown argument " &
        args[i] & "\nusage:\n" & EndpointUsage)
      return UsageExitCode
    inc i
  if not sawSeparator or command.len == 0:
    stderr.writeLine("runquota endpoint attest: no command: the verb " &
      "executes the command it attests for (runquota endpoint attest [--fd] " &
      "-- COMMAND [ARG...])")
    return UsageExitCode
  var endpointPath = ""
  var attested = EndpointAttestResult(descriptor: -1)
  try:
    let endpoint = defaultEndpoint()
    endpointPath = endpoint.path
    attested = attestEndpoint(endpoint, rendezvousPolicy(), keepDescriptor)
  except CatchableError as error:
    # A policy that cannot be resolved (`RUNQUOTA_ENDPOINT_SCOPE`) refuses
    # the attestation like any other check, and the command still runs.
    attested = EndpointAttestResult(descriptor: -1, refusal: error.msg)
  if attested.ok:
    putEnv(AttestationEnvVar, attested.value)
  else:
    delEnv(AttestationEnvVar)
    sayNotice("runquota endpoint attest: not attesting " &
      (if endpointPath.len > 0: endpointPath else: "the endpoint") & ": " &
      attested.refusal & "; running the command without an attestation")
  when defined(posix):
    let argv = allocCStringArray(command)
    discard execvp(command[0].cstring, argv)
    let code = errno
    deallocCStringArray(argv)
    if attested.descriptor >= 0:
      discard posix.close(cint(attested.descriptor))
    stderr.writeLine("runquota endpoint attest: " & command[0] & ": " &
      $strerror(code))
    if code == ENOENT or code == ENOTDIR: NotFoundExitCode
    else: CannotRunExitCode
  else:
    # Off POSIX the attestation is always refused above, and the command is
    # run as a child whose status is passed through.
    try:
      let process = startProcess(command[0], args = command[1 .. ^1],
        options = {poParentStreams, poUsePath})
      defer: process.close()
      process.waitForExit()
    except OSError as error:
      stderr.writeLine("runquota endpoint attest: " & command[0] & ": " &
        error.msg)
      NotFoundExitCode
