## How a process finds the `runquota jobserver` bridge it runs under.
##
## A bridge gives its command `MAKEFLAGS` and `CARGO_MAKEFLAGS` naming its
## FIFO (`--jobserver-auth=fifo:PATH`, GNU make 4.4's spelling:
## https://www.gnu.org/software/make/manual/html_node/POSIX-Jobserver.html)
## and `RUNQUOTA_JOBSERVER_FIFO=PATH`. A process runs inside that bridge's
## jobserver when the marker and the flags still name the same FIFO: a
## nested `runquota jobserver` then joins it, and a nested `runquota run`
## or `runquota acquire` takes its width from it as tokens. Both find it
## here, the same way.
##
## Kept apart from `jobserver_command` so that `run_command`, which that
## module imports, can use it too.
import std/[os, strutils]
when defined(posix):
  import std/posix

const
  JobserverFifoEnvVar* = "RUNQUOTA_JOBSERVER_FIFO"
    ## Exported to the command: the bridge's FIFO. A nested
    ## `runquota jobserver` that finds it, and finds `MAKEFLAGS` still naming
    ## it, joins this jobserver instead of taking a lease of its own.
  JobserverFlagsVars* = ["MAKEFLAGS", "CARGO_MAKEFLAGS"]
    ## Where a bridge's jobserver is named, in the order they are read.
    ## Make reads the first; cargo and the tools it starts read the second,
    ## and a tool between the bridge and this process may have passed on
    ## only one of them. The first that names any jobserver decides
    ## (`inheritedJobserver`).

const GrowRequestName* = "grow"
  ## The file name, beside a bridge's token FIFO in the bridge's own 0700
  ## directory, of the FIFO a nested supervising client writes one byte into
  ## to ask the bridge to grow (`growRequestPath`). It exists only while a
  ## request could change anything: the bridge narrowed itself since it
  ## last asked to grow, and its target is below its preferred width.

proc growRequestPath*(bridgeFifo: string): string =
  ## Where the bridge whose token FIFO is `bridgeFifo` takes requests to grow.
  ## Derived from the FIFO's path rather than passed in a variable of its
  ## own, so the one variable that names a bridge (`JobserverFifoEnvVar`)
  ## also names this, and a client of a bridge that has none finds nothing.
  if bridgeFifo.len == 0: "" else: parentDir(bridgeFifo) / GrowRequestName

proc fifoNamedByMakeflags*(makeflags: string): string =
  ## The FIFO a `MAKEFLAGS` names (its last `--jobserver-auth=fifo:` word,
  ## which is the one make itself honours), or "".
  for word in makeflags.splitWhitespace():
    const prefix = "--jobserver-auth=fifo:"
    if word.startsWith(prefix):
      result = word[prefix.len .. ^1]

proc joinsInheritedBridge*(makeflags, bridgeFifo: string): bool =
  ## Whether this process runs inside another bridge's jobserver: the
  ## bridge's marker names a FIFO and the `MAKEFLAGS` the tools below it
  ## pass on still names the same one. A marker alone is not enough -- a
  ## tool in between may have started its own jobserver, and then that one
  ## is what this process's implicit token belongs to.
  bridgeFifo.len > 0 and fifoNamedByMakeflags(makeflags) == bridgeFifo

proc jobCountOfMakeflags*(makeflags: string): int =
  ## The job count a `MAKEFLAGS` names (its last `-jN` word), or 0 when it
  ## names none. For a bridge's flags it is the width the bridge was
  ## granted when it started its command.
  for word in makeflags.splitWhitespace():
    if word.len > 2 and word.startsWith("-j") and
        word[2 .. ^1].allCharsInSet({'0' .. '9'}) and word.len <= 8:
      result = parseInt(word[2 .. ^1])

type
  InheritedJobserver* = object
    ## The bridge's jobserver this process runs inside (`fifo`), or none
    ## (`fifo` ""), and whether it is inside a bridge's tree all the same
    ## under a nearer jobserver (`nearer`).
    fifo*: string
    jobs*: int ## the bridge's `-jN`: its width at its command's start; 0 unknown
    nearer*: bool
      ## The bridge's marker is set, but the first variable naming a
      ## jobserver names another one: a tool between the bridge and this
      ## process (a sub-make run with its own `-jN`) started its own, and
      ## this process's implicit token belongs to that one. `fifo` is "".
    markerGone*: bool
      ## The bridge's marker names a path that does not exist (`lstat`):
      ## no bridge to join (`fifo` "" and not `nearer`). The bridge may have
      ## ended, or be live and only hidden from this process (a private
      ## `/tmp`); a client then tries a sub-lease of `RUNQUOTA_BRIDGE_LEASE`
      ## before it asks the host (`bridge_join.hiddenBridgeParent`).

proc namesAJobserver*(makeflags: string): bool =
  ## Whether a `MAKEFLAGS` names any jobserver at all: a FIFO, a pipe's
  ## descriptors (`--jobserver-auth=R,W`, or the older `--jobserver-fds=`)
  ## or a Windows semaphore.
  for word in makeflags.splitWhitespace():
    if word.startsWith("--jobserver-auth=") or
        word.startsWith("--jobserver-fds="):
      return true

proc inheritedJobserver*(): InheritedJobserver =
  ## The bridge's jobserver named by this process's environment, or none.
  ##
  ## THE FIRST VARIABLE THAT NAMES ANY JOBSERVER DECIDES, alone:
  ## `MAKEFLAGS`, else `CARGO_MAKEFLAGS` when `MAKEFLAGS` names none
  ## (`JobserverFlagsVars`). It joins only when that variable names the
  ## bridge's FIFO and the marker agrees (`joinsInheritedBridge`). A make
  ## between the bridge and this process that started its own jobserver
  ## rewrites `MAKEFLAGS` and leaves `CARGO_MAKEFLAGS` naming the bridge;
  ## this process's implicit token then belongs to that make's jobserver,
  ## and reading `CARGO_MAKEFLAGS` instead would put it in the wrong one.
  ##
  ## A MARKER WHOSE PATH IS GONE NAMES NO BRIDGE. Variables a bridge left
  ## behind when it ended, or set by hand, would otherwise let a client run
  ## at once at width 1 without any admission (on a full host too). So a
  ## marker whose path `lstat` does not find is treated as no bridge at all,
  ## and the client asks the host. A path that exists but is not a FIFO is
  ## still a bridge's leftover the client must not write into: it is kept,
  ## and `bridge_join` runs at width 1 on it as before.
  let marker = getEnv(JobserverFifoEnvVar)
  when defined(posix):
    if marker.len > 0:
      var info: Stat
      if lstat(marker.cstring, info) != 0 and errno == ENOENT:
        return InheritedJobserver(markerGone: true)
  for name in JobserverFlagsVars:
    let flags = getEnv(name)
    if namesAJobserver(flags):
      if joinsInheritedBridge(flags, marker):
        return InheritedJobserver(fifo: marker,
          jobs: jobCountOfMakeflags(flags))
      return InheritedJobserver(nearer: marker.len > 0)
