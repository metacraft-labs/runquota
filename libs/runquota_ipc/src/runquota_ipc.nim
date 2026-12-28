import std/[net, nativesockets, os, strutils, times, monotimes]
# `newWideCString`, on every host: `pipeNameLength` counts its output, which
# is what the Windows W APIs receive.
import std/widestrs

when defined(posix):
  import std/posix
  var msgDontWait {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint
  when defined(macosx) or defined(freebsd) or defined(openbsd):
    proc getpeereid(socket: SocketHandle; euid: ptr Uid; egid: ptr Gid): cint {.
      importc, header: "<unistd.h>".}
  when defined(linux):
    type
      LinuxPeerCred {.importc: "struct ucred", header: "<sys/socket.h>",
          bycopy.} = object
        pid {.importc: "pid".}: Pid
        uid {.importc: "uid".}: Uid
        gid {.importc: "gid".}: Gid

    const SoPeerCred = cint(17)

when defined(windows):
  # Windows: native named-pipe transport implementation. We use winlean for
  # the low-level pieces and call a handful of advapi32 functions that
  # winlean does not expose directly. The Windows daemon spawns one
  # listener thread that pre-creates a pipe instance, calls
  # ConnectNamedPipe to wait for a client, hands the connected handle to
  # a worker thread, then loops to pre-create the next instance.
  import std/winlean

  const
    # Windows: PIPE_UNLIMITED_INSTANCES from winbase.h.
    PIPE_UNLIMITED_INSTANCES = 255'i32
    PIPE_ACCESS_DUPLEX_W = 0x00000003'i32
    PIPE_TYPE_BYTE_W = 0x00000000'i32
    PIPE_READMODE_BYTE_W = 0x00000000'i32
    PIPE_WAIT_W = 0x00000000'i32
    PIPE_REJECT_REMOTE_CLIENTS_W = 0x00000008'i32
    pipeBusyBudgetMillis = 5_000'i64
      ## How long a client keeps waiting for a free instance of a pipe that
      ## exists. Generous on purpose: the pipe existing means a daemon is
      ## serving, and the alternative to waiting is running without it.
    GENERIC_READ_W = 0x80000000'i32
    GENERIC_WRITE_W = 0x40000000'i32
    OPEN_EXISTING_W = 3'i32
    DefaultPipeBufferSize = 65536'i32
    ERROR_PIPE_CONNECTED = 535'i32
    ERROR_NO_DATA = 232'i32
    ERROR_BROKEN_PIPE = 109'i32
    ERROR_FILE_NOT_FOUND_W = 2'i32
    ERROR_PATH_NOT_FOUND_W = 3'i32
    # Windows: the Security Quality of Service bits `CreateFile`'s
    # `dwFlagsAndAttributes` accepts (winbase.h; Microsoft Learn,
    # "CreateFileW function", the dwFlagsAndAttributes parameter's SQOS
    # table names these flags but its current rendering drops their
    # hex column -- these are the standard, unchanged-since-NT values).
    # `SECURITY_IMPERSONATION` (0x00020000) is what a client gets WITHOUT
    # this flag: the server can fully impersonate it. With
    # `SECURITY_IDENTIFICATION`, a server can only learn who the client
    # is, never act as it -- so a server this client goes on to refuse
    # (the owner check below) can impersonate nothing.
    SECURITY_SQOS_PRESENT_W = 0x00100000'i32
    SECURITY_IDENTIFICATION_W = 0x00010000'i32
    LocalSystemSid = "S-1-5-18"
      ## The well-known SID of the `LocalSystem` account: what the shipped
      ## MSI service's pipe is owned by when it sets an explicit owner: a
      ## client authenticates the daemon as that service account.

  type
    WinHandle = winlean.Handle

  proc createNamedPipeW(
    lpName: WideCString;
    dwOpenMode: int32;
    dwPipeMode: int32;
    nMaxInstances: int32;
    nOutBufferSize: int32;
    nInBufferSize: int32;
    nDefaultTimeOut: int32;
    lpSecurityAttributes: pointer
  ): WinHandle {.stdcall, dynlib: "kernel32.dll", importc: "CreateNamedPipeW".}

  proc connectNamedPipe(
    hNamedPipe: WinHandle; lpOverlapped: pointer
  ): WINBOOL {.stdcall, dynlib: "kernel32.dll", importc: "ConnectNamedPipe".}

  proc disconnectNamedPipe(
    hNamedPipe: WinHandle
  ): WINBOOL {.stdcall, dynlib: "kernel32.dll", importc: "DisconnectNamedPipe".}

  proc waitNamedPipeW(
    lpName: WideCString; nTimeOut: int32
  ): WINBOOL {.stdcall, dynlib: "kernel32.dll", importc: "WaitNamedPipeW".}

  proc getNamedPipeClientProcessId(
    Pipe: WinHandle; ClientProcessId: ptr int32
  ): WINBOOL {.stdcall, dynlib: "kernel32.dll",
      importc: "GetNamedPipeClientProcessId".}

  proc closeHandleW(hObject: WinHandle): WINBOOL {.stdcall,
      dynlib: "kernel32.dll", importc: "CloseHandle".}

import runquota_ipc/types as ipcTypes
import runquota_ipc/segment_mode
import runquota_ipc/owner_identity as ownerIdentity
import runquota_ipc/endpoint_attestation
import runquota_core
import runquota_protocol
when defined(windows):
  import runquota_host_windows/security as windowsSecurity
  export windowsSecurity

export ipcTypes
export segment_mode
export ownerIdentity
export endpoint_attestation

const libraryName* = "runquota_ipc"

proc libraryInfo*(): ipcTypes.LibraryInfo =
  ipcTypes.LibraryInfo(name: libraryName)

proc unixEndpoint*(path: string): Endpoint =
  Endpoint(kind: endpointUnixSocket, path: path, rendezvousPath: path)

when defined(windows):
  proc namedPipeEndpoint*(path: string): Endpoint =
    Endpoint(kind: endpointNamedPipe, path: path)

  const windowsHostWideEndpointPath* = r"\\.\pipe\runquota\runquotad"
    ## THE FIXED HOST-WIDE NAMED PIPE, AND NOTHING CALLER-DERIVED IN IT.
    ##
    ## This used to be `\\.\pipe\runquota-$USERNAME`, and the `$USERNAME`
    ## is the whole defect -- the SAME defect the POSIX arm records under
    ## `hostWideEndpointDir`, for the same reason and in the same words.
    ## User B did not fail to reach user A's daemon, B COMPUTED A
    ## DIFFERENT PATH, found nothing, and started a second daemon. Two
    ## daemons then admitted against their own view of one machine's
    ## budget, which is RunQuota's primary mission failing in the case it
    ## was built for -- and it failed SILENTLY, because both users saw a
    ## working system.
    ##
    ## On Windows the same defect also made the SHIPPED SERVICE unusable
    ## rather than merely wrong, which is how it was found. The MSI
    ## registers `runquotad` under LocalSystem; LocalSystem's `USERNAME`
    ## is not any human's, so the service created a pipe no interactive
    ## user could name and every `runquota status` on the machine
    ## reported no daemon at all.
    ##
    ## The NPFS subdirectory (`pipe\runquota\runquotad`) mirrors the
    ## POSIX rendezvous (`/run/runquota/runquotad.sock`) deliberately:
    ## one name that reads the same in both places, and room for a second
    ## endpoint later without a second naming convention.
    ##
    ## WHAT THIS DOES NOT DO, stated rather than implied, AND MEASURED.
    ## The POSIX endpoint is `0660` and gated on `runquota` group
    ## membership, and that gate IS the admission boundary for "may you
    ## participate in the managed-resource system on this host". A named
    ## pipe created with a NULL security descriptor gets NPFS's default
    ## DACL instead, which is not that boundary and is not equivalent to
    ## it. Giving the Windows endpoint an explicit security descriptor is
    ## a real design decision about who may hold leases on a Windows
    ## host, and this constant does not make it.
    ##
    ## THE DEFAULT IS NOT PERMISSIVE, IT IS ADMIN-ONLY -- which is the
    ## opposite of the reading a NULL SD invites, so it is written down
    ## here as a measurement rather than left to intuition. Read off the
    ## running service installed by the shipped MSI
    ## (`GetNamedSecurityInfoW` on the live pipe):
    ##
    ##   O:BA G:SY D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;BA)(A;;FR;;;WD)(A;;FR;;;AN)
    ##
    ## SYSTEM and Administrators get FILE_ALL_ACCESS; Everyone and
    ## Anonymous get FILE_GENERIC_READ and nothing more. RQSP is
    ## request/response, so a client must open the pipe for
    ## GENERIC_READ|GENERIC_WRITE -- which `FR` does not permit. Measured
    ## consequence: under the MSI's LocalSystem service, `runquota
    ## status` from an ordinary UAC-filtered, medium-integrity token
    ## fails with `CreateFileW failed ...: Windows error 5`, while the
    ## same command from an elevated token succeeds.
    ##
    ## So a HOST-WIDE NAME IS NECESSARY AND NOT SUFFICIENT. This constant
    ## fixes the half of the defect in which no user could COMPUTE the
    ## service's endpoint; the half in which an ordinary user may not
    ## OPEN it is still open, and closing it means choosing the Windows
    ## admission boundary and building the SD that expresses it. Until
    ## then the shipped service is usable by administrators only, and the
    ## packaging runbook records that where an operator will meet it.

  proc defaultWindowsPipePath(): string =
    windowsHostWideEndpointPath

  proc windowsPipeToken(path: string): string =
    ## A stable, short, pipe-name-safe token derived from `path` (FNV-1a over
    ## the case-folded path -- Windows paths are case-insensitive). Computed
    ## inline rather than via std/hashes so it does not depend on that
    ## module's build-specific string hashing: a server and a client given
    ## the same path must always derive the same pipe name.
    var h = 0xcbf29ce484222325'u64
    for ch in path.toLowerAscii():
      h = h xor uint64(ord(ch))
      h = h * 0x100000001b3'u64
    toHex(h)

proc endpointForPath*(path: string): Endpoint =
  ## Resolve a user-supplied endpoint path -- a `--socket` argument or the
  ## RUNQUOTA_SOCKET override -- to a concrete endpoint. On POSIX this is a
  ## Unix-domain socket. On Windows, which this transport serves with named
  ## pipes, a path already in `\\.\pipe\...` form is used as-is; any other
  ## path (e.g. a `.sock` path from a cross-platform caller such as the CMake
  ## generator benchmark) is mapped deterministically onto a named pipe, so a
  ## server and a client handed the same path always meet on the same pipe.
  when defined(windows):
    if path.startsWith(r"\\.\pipe\") or path.startsWith(r"\\?\pipe\"):
      namedPipeEndpoint(path)
    else:
      # THE PATH IS KEPT, not only the pipe it maps to: it is the directory
      # the caller named, and the published stats table lives beside it
      # exactly as it lives beside a Unix socket (`defaultStatsTablePath`).
      var endpoint = namedPipeEndpoint(r"\\.\pipe\runquota-" &
        windowsPipeToken(path))
      endpoint.rendezvousPath = path
      endpoint
  else:
    unixEndpoint(path)

# ---------------------------------------------------------------------------
# The rendezvous path, and the trust that has to be verified rather than
# assumed.
#
# ``runquotad`` is ONE DAEMON PER HOST, not one per user: bounding load on a
# machine requires a single authority over that machine's resources, and
# per-user daemons would each admit against their own view of a budget they
# in fact share. Everything below follows from that.
#
# THE RENDEZVOUS IS SHARED, NOT PER-USER, AND THAT FOLLOWS FROM THE DAEMON
# BEING HOST-WIDE. The endpoint used to be ``<runtime>/runquota-$UID/…``,
# and the failure that produced is worse than unreachability: the path was
# DERIVED FROM THE CALLER'S IDENTITY, so a second user did not get
# ``EACCES`` -- they computed a DIFFERENT path, found nothing there, and
# started a daemon of their own. The deployment degraded silently to one
# daemon per user, which is exactly what the host-wide decision exists to
# prevent, and every scope check in this file then guarded a boundary
# nothing could cross. So the endpoint now lives at a FIXED system path
# with nothing caller-derived anywhere in it, and reaching it is gated by
# GROUP MEMBERSHIP rather than by uid.
#
# The attack this defends against is on the PATH, not on the connection.
# ``<tmp>/runquota-$UID`` is a predictable name, and where
# ``XDG_RUNTIME_DIR`` is absent -- bare Linux, containers, any session
# without ``pam_systemd`` -- its parent is a world-writable ``/tmp``. Another
# user can create that directory BEFORE the daemon starts and thereby own the
# rendezvous point. Checking the credentials of whoever connects
# (``peerIdentity`` below, and it is still required) cannot detect this,
# because by then the socket is already sitting in a directory somebody else
# controls.
#
# Relying on ``umask`` is equally insufficient, and worse because it is
# quiet: ``createDir`` with no mode asks for ``0o777`` and gets whatever the
# umask leaves, typically ``0755``, and the happy path works either way. So
# the mode is explicit on creation AND verified on every daemon start and
# every client attach, and wrong ownership or mode is a refusal rather than a
# fallback.
#
# THE TWO REQUIREMENTS PULL AGAINST EACH OTHER AND THAT IS THE DESIGN.
# Shared access is why the mode cannot be ``0700``; squatting is why the
# mode cannot be assumed. They reconcile because the directory is
# DAEMON-OWNED at a FIXED path: group members traverse and connect, nobody
# but the daemon creates or replaces, and both facts are checked rather
# than trusted.
#
# WHICH LAYER REFUSES A NON-MEMBER MATTERS. The refusal that counts is the
# KERNEL's -- no search permission on a ``0750`` directory whose group the
# caller is not in -- and the predicate below is deliberately written so it
# does NOT fire for a legitimate non-member: a non-member sees the correct
# owner, the correct group and the correct mode, so ``trustOk`` comes back
# and the ``connect(2)`` that follows is refused by the filesystem. An
# application-level check that fired first would leave the real boundary
# untested.
# ---------------------------------------------------------------------------

type
  PathTrustReason* = enum
    ## Why a rendezvous path was accepted or refused.
    ##
    ## The reason is part of the API rather than only part of the message:
    ## "was refused" and "was refused FOR THE RIGHT REASON" are different
    ## assertions, and a caller that can only see a message cannot tell an
    ## ownership check that fired from one that was skipped while the mode
    ## check happened to refuse the same path anyway.
    trustOk
    trustMissing
      ## Nothing at that path. Not an error by itself: the daemon is about
      ## to create it, and a client gets a plain connect failure.
    trustUnreadable
    trustWrongType
      ## Checked with ``lstat``, so a symlink planted at the rendezvous
      ## path lands here rather than being followed to a target whose mode
      ## says nothing about the link.
    trustForeignOwner
    trustForeignGroup
      ## The directory is owned by the right uid but carries the wrong
      ## GROUP. Distinct from ``trustForeignOwner`` because it is a
      ## different deployment mistake with a different repair: the group is
      ## what the kernel admits callers by, so a rendezvous in the wrong
      ## group is one no client can reach, or -- worse -- one the wrong
      ## population can.
    trustBadMode
    trustBadAcl
      ## WINDOWS ONLY: the directory's DACL lets a principal other than its
      ## owner, the daemon's account, SYSTEM or Administrators write in it
      ## (or has no DACL at all, which grants Everyone full control). The
      ## Windows counterpart of ``trustBadMode``'s "group- or
      ## world-writable": a DACL, not a mode, is what the kernel checks
      ## there, so a separate reason rather than a mode that was never read.

  PathTrust* = object
    reason*: PathTrustReason
    path*: string
    mode*: int
      ## The mode found on disk, or -1 when it could not be read.
    ownerUid*: int64
      ## The owning uid found on disk, or -1 when it could not be read.
    groupGid*: int64
      ## The owning gid found on disk, or -1 when it could not be read.
    ownerSid*: string
      ## WINDOWS: the owning SID found on disk, or "" when it could not be
      ## read. Empty on POSIX, where ``ownerUid`` carries the same fact.
    message*: string
      ## Empty exactly when ``reason`` is ``trustOk``. Always names the
      ## offending path, and names the mode whenever one was read.

  EndpointTrustError* = object of OSError
    ## Raised instead of falling back. A rendezvous directory that fails
    ## these checks is not a degraded mode to carry on in.
    attestation*: AttestationVerdict
      ## What an endpoint attestation decided when one was consulted
      ## (`avNotConsulted` otherwise). The message is the ordinary refusal
      ## for every verdict but the two `recreatedVerdict` names.
    recreated*: bool
      ## The attested socket was recreated (a daemon restart) after the
      ## attestation: the message says so, and that the sandbox must be
      ## relaunched.
    unmappedIdentity*: bool
      ## The endpoint was refused for an owner or a group this process's user
      ## namespace cannot name: the id read is the kernel's stand-in for
      ## every unmapped account. It explains the refusal and decides nothing.

  EndpointBusyError* = object of OSError
    ## Something is bound at the endpoint but did not take the connection
    ## within the budget: a Unix socket whose listen backlog stayed full, or
    ## a named pipe every instance of which stayed busy. A daemon is THERE;
    ## a caller must not read this as "no daemon".

  EndpointPathTooLongError* = object of OSError
    ## The Unix socket path does not fit `sun_path` (`errorCode` is
    ## `ENAMETOOLONG`), or the pipe name is longer than
    ## `windowsPipeNameLimit` (`errorCode` is Windows'
    ## `ERROR_FILENAME_EXCED_RANGE`, 206), or the pipe name holds a NUL
    ## character (`pipeNameHoldsNul`; `errorCode` is Windows'
    ## `ERROR_INVALID_NAME`, 123), so no connect or open was made.
    ## Nothing can listen at such a path, so a caller must not read this as
    ## a daemon that may yet answer: it never will until the path is
    ## shorter.

  SegmentScope* = enum
    ## THE PER-USER RULE IS NOT UNIFORM, and code that assumes it is will
    ## break the design rather than enforce it.
    ##
    ## The budget and the observation ring are written by clients, so they
    ## are one per user and ``0600``. The aggregate stats table is written
    ## only by ``runquotad`` and read by every client: a page no client can
    ## write cannot be used by one user to perturb another, so it needs no
    ## isolation at all, and every client MUST be able to read it or the
    ## zero-IPC estimate becomes one account's privilege. Group-readable
    ## rather than world-readable because the keys are opaque but the table
    ## still exposes the shape of another user's work.
    ##
    ## Applying ``0600`` uniformly here would make the host-wide table
    ## unreadable by every user but one.
    segmentPerUser
    segmentHostWide

const
  endpointDirectoryMode* = 0o750
    ## The rendezvous directory. NOT ``0700``: a private mode on a SHARED
    ## rendezvous locks out every user but one, which is the same defect as
    ## running a daemon per user. Daemon-owned, traversable by the
    ## ``runquota`` group, and never group- or other-WRITABLE -- that last
    ## is the invariant, and the exact mode is how it is enforced.
  endpointSocketMode* = 0o660
    ## The socket itself: group ``runquota``, so a member may connect and a
    ## non-member is refused by the filesystem. NOT decoration: Darwin
    ## enforces a Unix socket's own mode on ``connect(2)``, verified by a
    ## paired control from a second uid through one traversable ``0755``
    ## directory -- ``0660`` refused, ``0666`` connected, ``0600``
    ## refused.
  singleUserEndpointDirectoryMode* = 0o700
    ## THE DEGRADED RENDEZVOUS, used when the ``runquota`` group cannot be
    ## resolved on this host. See ``RendezvousScope``.
  singleUserEndpointSocketMode* = 0o600
  perUserSegmentMode* = 0o600
    ## Budget and observation-ring segments. PER-USER STATE DOES NOT FOLLOW
    ## THE RENDEZVOUS. The rendezvous became group-accessible because it is
    ## where a client FINDS the daemon; the budget word and the observation
    ## ring are where a client's own work is written, and widening those to
    ## match would satisfy every other rule here while destroying the
    ## boundary the rules exist for.
  hostWideSegmentMode* = 0o640
    ## The aggregate stats table: daemon-written, group-readable, and
    ## deliberately NOT ``0600``.
  hostStateDirectoryMode* = 0o755
    ## The host-wide state directory (``/var/db/runquota``,
    ## ``/var/lib/runquota``). This is the mode all three provisioning
    ## routes in ``nix/host-state.nix``, the NixOS module and the by-hand
    ## runbook write, and the daemon verifies it rather than merely
    ## checking the directory exists.
  defaultRendezvousGroup* = "runquota"
    ## The group whose membership is the admission control for "may you
    ## participate in the managed-resource system on this host".
  defaultRendezvousUser* = "runquota"
    ## The account ``runquotad`` runs as under the shipped install step.
  endpointSocketName* = "runquotad.sock"

  # THE FIXED SYSTEM PATH. Nothing in it derives from the caller: no uid,
  # no `HOME`, no `XDG_RUNTIME_DIR`, no `TMPDIR`. Two different users
  # compute the same string, which is the only way a host-wide daemon is
  # reachable at all -- and the only way a second user gets `EACCES`
  # instead of quietly starting a daemon of their own.
  #
  # Duplicated, machine-readably, in `nix/host-state.nix`, which is what
  # the install step provisions from;
  # `tests/integration/t_host_identity_refusal.nim` asserts the two agree.
  hostWideEndpointDir* =
    when defined(windows):
      ""
    elif defined(macosx):
      "/var/run/runquota"
    else:
      "/run/runquota"

type
  RendezvousScope* = enum
    ## WHAT THE ENDPOINT'S ADMISSION BOUNDARY ACTUALLY IS on this host.
    ##
    ## A GROUP THAT CANNOT BE RESOLVED MUST NOT SILENTLY SWITCH THE GROUP
    ## CHECK OFF. The group IS the admission boundary: with no group there
    ## is no boundary, and an endpoint that kept ``0750`` while skipping
    ## the group comparison would be traversable by whatever group it
    ## happened to inherit -- a real boundary nobody chose, verified
    ## against nothing.
    ##
    ## Refusing to start is the wrong answer here, and the reason it is
    ## wrong is the same reason it was RIGHT for ``host_id``: admission is
    ## the mission. A host that has not created the group yet would lose
    ## its whole build-capacity governor over a missing group entry.
    ##
    ## So the degradation is VISIBLE INSTEAD OF SILENT, and it degrades
    ## the CLAIM rather than the enforcement: with no group, the endpoint
    ## becomes ``0700``/``0600``, owner-only, and the daemon says so. The
    ## host-wide daemon visibly becomes a per-user one -- which is a
    ## boundary the kernel really enforces and this code really verifies --
    ## rather than invisibly becoming no boundary at all.
    ##
    ## NOTE HOW THIS DIFFERS FROM THE ``host_id`` RULING. There the thing
    ## that failed was observation, which is advisory, so capture went off
    ## and admission carried on. Here the thing that fails IS the
    ## boundary, so "carry on without it" is not available; what is
    ## available is a smaller boundary, stated out loud.
    rendezvousShared
      ## The ``runquota`` group resolved. Directory ``0750``, socket
      ## ``0660``, group-gated, group equality verified.
    rendezvousSingleUser
      ## The group could not be resolved. Directory ``0700``, socket
      ## ``0600``, owner-only. Reported by ``rendezvousDegradationReport``.
    rendezvousPrivate
      ## Explicit invocation-owned POSIX endpoint, independent of host NSS
      ## configuration. Never used for the canonical host rendezvous.

  RendezvousPolicy* = object
    ## WHO the rendezvous must belong to, and HOW it must be moded. Carried
    ## as a value rather than read from constants at each call site so the
    ## daemon and the client verify the same thing against the same
    ## configuration, and so a test can state the configuration instead of
    ## having to be the account it names.
    ownerUid*: int64
      ## The uid ``runquotad`` runs as. THE CLIENT CHECK IS NOW ABOUT THIS
      ## AND NOT ABOUT ``getuid()``: a shared rendezvous is owned by the
      ## daemon, so a client asserting "owned by me" would refuse every
      ## correctly-deployed host and accept nothing else.
    groupGid*: int64
      ## The gid of ``groupName``, or -1 for private policy or when the
      ## host has no such group.
      ## -1 means the group EQUALITY check cannot be made; the
      ## never-group-writable invariant still is, because it lives in the
      ## mode.
    groupName*: string
    directoryMode*: int
    socketMode*: int
    scope*: RendezvousScope
      ## Private and missing-group scopes are distinct even though both
      ## are owner-only. Carried as
      ## its own field rather than recomputed at each site so a caller
      ## cannot forget to ask, and so a test can assert which scope a
      ## host is in without inferring it from a mode.

const statsTableSegmentName* = "stats-table"
  ## The published aggregate table lives beside the socket, in the same
  ## host-wide, daemon-owned rendezvous directory — because it is
  ## discovered the same way and by the same population. It does NOT go in
  ## the state directory: that holds durable identity, and this is a
  ## working set that may be dropped, resized or zeroed at any moment.

# ---------------------------------------------------------------------------
# One socket per reservation class.
#
# Each `[reservation.<class>]` table of the host file gets its own daemon
# socket, and the socket's permissions (owner, group and mode on POSIX, the
# pipe's DACL on Windows) decide who may claim the class: the kernel's access
# check at `connect(2)` / `CreateFile` is the authorisation, not anything the
# client says. The socket is found by one rule, on every platform and for
# every endpoint the daemon can serve: REPLACE THE ENDPOINT'S LAST COMPONENT
# with `class-<class>.sock` (on Windows, with `class-<class>` beside the
# daemon's pipe). The daemon binds there and the client connects there, so
# both call `classEndpoint` and cannot disagree.
# ---------------------------------------------------------------------------

const
  classSocketPrefix* = "class-"
  classSocketSuffix* = ".sock"
  unixSocketPathLimit* =
    when defined(macosx) or defined(freebsd) or defined(openbsd) or
        defined(netbsd): 104
    else: 108
    ## `sizeof(sockaddr_un.sun_path)`: 104 bytes on the BSD family (macOS),
    ## 108 on Linux. A path must be shorter than this by its NUL.
  windowsPipeNameLimit* = 256
    ## The longest pipe name `CreateNamedPipeW` accepts, in UTF-16 code
    ## units (`pipeNameLength`), its `\\.\pipe\` or `\\?\pipe\` prefix
    ## included: "the entire pipe name string can be up to 256 characters
    ## long", and the W API's characters are WCHARs.
    ## https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createnamedpipea
  pipeNamePrefixes = "the \\\\.\\pipe\\ or \\\\?\\pipe\\ prefix included"
    ## How the refusals say what the bound counts.

proc pipeNameLength*(name: string): int =
  ## The length of `name` (UTF-8, as every Nim string here) in UTF-16 code
  ## units, the unit `windowsPipeNameLimit` counts: one per character in
  ## the Basic Multilingual Plane, two (a surrogate pair) per character
  ## beyond it. `name.len` counts UTF-8 bytes, which refused a name of 200
  ## Cyrillic letters (409 bytes, 209 code units) that Windows accepts.
  ##
  ## It is counted on the output of `newWideCString` (std/widestrs), the
  ## conversion that hands the name to `CreateNamedPipeW` and `CreateFileW`,
  ## up to that output's terminating NUL -- the string the W API reads. So
  ## malformed UTF-8 counts exactly as that conversion decodes it, whatever
  ## its rules are: in Nim 2.2 an `F8`-`FF` lead byte and each stray
  ## continuation byte become one U+FFFD each (a five-byte `F8` sequence is
  ## 5 units), an `F5`-`F7` lead is read as a four-byte sequence past
  ## U+10FFFF and becomes one U+FFFD, and a lead byte too close to the end
  ## becomes one U+FFFD; so does an `F4` lead followed by `90`-`BF`, a
  ## four-byte sequence past U+10FFFF. `std/unicode.runes` decodes these
  ## differently (the `F8` sequence is one rune there, counted as 2 units),
  ## so counting its runes let names through that Windows then refused.
  ##
  ## A NUL code unit ends the count, as it ends the name the W API reads.
  ## The conversion writes one for a NUL byte, and also for an overlong
  ## encoding of NUL: `C0 80`, `E0 80 80` and `F0 80 80 80` decode to
  ## U+0000, and since std/widestrs does not check continuation bytes, so
  ## does a `C0`, `E0` or `F0` lead followed by any bytes whose low six bits
  ## are zero. Such a name is not one the W API can be given at all, so
  ## both checks refuse it (`pipeNameHoldsNul`) rather than measure it.
  let wide = newWideCString(name)
  while int16(wide[result]) != 0'i16:
    inc result

proc wideUnitsWritten(name: string): int =
  ## The number of UTF-16 code units `newWideCString(name)` WRITES before
  ## its terminating NUL, a NUL unit it decoded from the name included.
  ## Its output cannot tell us this: the buffer is NUL-terminated, so a
  ## reader of it stops at the first NUL, wherever it came from.
  ##
  ## This walks the name by the rules of std/widestrs' `fastRuneAt` and
  ## `newWideCString(source, L)` (Nim 2.2.4, lib/std/widestrs.nim), which
  ## decode one character per step:
  ##
  ## * a byte up to `7F` is one character;
  ## * a lead whose top bits are `110`, `1110` or `11110` takes 1, 2 or 3
  ##   more bytes, whatever they are (continuation bytes are not checked),
  ##   when that many remain, and is one U+FFFD of one byte otherwise;
  ## * any other byte (a stray continuation byte, `F8`-`FF`) is one U+FFFD.
  ##
  ## A character past U+FFFF and up to U+10FFFF is written as two units (a
  ## surrogate pair), every other character as one (a surrogate code point
  ## or a value past U+10FFFF as one U+FFFD). Only the count is needed,
  ## not the values, so it does not decode them.
  ##
  ## Kept equal to the conversion by `t_pipe_name_length`, whose sweep over
  ## short byte sequences compares the refusal this drives with what the
  ## conversion actually wrote into its buffer.
  var index = 0
  while index < name.len:
    let lead = ord(name[index])
    var size = 1
    var value = 0
    if lead <= 0x7F:
      value = lead
    elif lead shr 5 == 0b110 and index + 2 <= name.len:
      size = 2
      value = (lead and 0x1F) shl 6 or (ord(name[index + 1]) and 0x3F)
    elif lead shr 4 == 0b1110 and index + 3 <= name.len:
      size = 3
      value = (lead and 0x0F) shl 12 or
        (ord(name[index + 1]) and 0x3F) shl 6 or
        (ord(name[index + 2]) and 0x3F)
    elif lead shr 3 == 0b11110 and index + 4 <= name.len:
      size = 4
      value = (lead and 0x07) shl 18 or
        (ord(name[index + 1]) and 0x3F) shl 12 or
        (ord(name[index + 2]) and 0x3F) shl 6 or
        (ord(name[index + 3]) and 0x3F)
    else:
      value = 0xFFFD
    index += size
    result += (if value > 0xFFFF and value <= 0x10FFFF: 2 else: 1)

proc pipeNameHoldsNul*(name: string): bool =
  ## Whether the wide conversion of `name` holds a NUL code unit before its
  ## end: the units it wrote (`wideUnitsWritten`) are more than the units
  ## before its first NUL (`pipeNameLength`). The W API reads such a name
  ## only up to that NUL, so it would create or open a different, shorter
  ## pipe than the one every message names, and two endpoints that share a
  ## prefix before the NUL would meet on one pipe. A NUL byte and an
  ## overlong encoding of NUL (`pipeNameLength`) both do this.
  pipeNameLength(name) != wideUnitsWritten(name)

proc printablePipeName(name: string): string =
  ## `name` for a refusal that is about its bytes: every byte that is not
  ## printable ASCII spelled `\xNN`, so a NUL, or an overlong encoding of
  ## one, shows where it is. Backslashes are kept as they are, so the
  ## `\\.\pipe\` prefix reads as written.
  for ch in name:
    if ch in {' ' .. '~'}: result.add ch
    else: result.add "\\x" & toHex(ord(ch), 2)

proc pipeNameNulProblem(name: string; what: string): string =
  ## The refusal of a pipe name that holds a NUL (`pipeNameHoldsNul`), or
  ## "". `what` names the name ("the class pipe name", "pipe name").
  if pipeNameHoldsNul(name):
    what & " " & printablePipeName(name) & " contains a NUL character " &
      "(a NUL byte, or an overlong UTF-8 encoding of one); Windows would " &
      "read the name only up to it, " & printablePipeName(
        $newWideCString(name)) & ", and open that pipe instead"
  else:
    ""

type
  ClassEndpointError* = object of EndpointTrustError
    ## A class's socket path cannot be used: it does not fit the platform's
    ## limit. Raised by `classEndpoint` for the daemon at bind and for the
    ## client at connect, naming the path and its length.

proc classSocketName*(className: string): string =
  ## `class-<class>.sock`, the file name of a class's socket.
  classSocketPrefix & className & classSocketSuffix

proc replaceLastComponent(path: string; separators: set[char];
                          name: string): string =
  ## `path` with everything after its last separator replaced by `name`.
  ## Only the final component goes: the spelling of the directory is kept
  ## exactly (an ancestor symbolic link followed by `..` still names the
  ## directory the kernel bound the endpoint in), as for the stats table.
  var cut = -1
  for i in countdown(path.high, 0):
    if path[i] in separators:
      cut = i
      break
  if cut < 0: name
  else: path[0 .. cut] & name

proc classSocketPathFor*(endpointPath: string; className: string;
                         kind: EndpointKind;
                         rendezvousPath = ""): string =
  ## The path (Unix socket) or pipe name (Windows) of `className`'s socket
  ## beside the endpoint `endpointPath`. Pure, and the same on every host,
  ## so a test on one platform can check the derivation for another:
  ##
  ## * a Unix socket: `class-<class>.sock` in the endpoint's directory;
  ## * a pipe named outright (`\\.\pipe\runquota\runquotad`): the pipe
  ##   `class-<class>` beside it;
  ## * a pipe mapped from a filesystem path (`rendezvousPath`, a `--socket`
  ##   given as a `.sock` path on Windows): the pipe `endpointForPath` maps
  ##   `class-<class>.sock` in that path's directory onto, so two daemons
  ##   with different `--socket` directories never share a class pipe.
  ##
  ## The class name is not checked here (`classNameProblem` is); the length
  ## is (`classEndpointProblem`).
  case kind
  of endpointNamedPipe:
    if rendezvousPath.len > 0:
      replaceLastComponent(rendezvousPath, {'/', '\\'},
        classSocketName(className))
    else:
      replaceLastComponent(endpointPath, {'\\'}, classSocketPrefix & className)
  of endpointUnixSocket, endpointUnsupported:
    replaceLastComponent(endpointPath, {'/'}, classSocketName(className))

proc classEndpointProblem*(path: string; kind: EndpointKind;
                           limit = -1): string =
  ## Why `path` cannot be a class socket on this platform (it does not fit,
  ## or it is a pipe name holding a NUL, `pipeNameHoldsNul`), or "".
  ## `limit` overrides the platform's bound, for tests of another
  ## platform's rule.
  ##
  ## A NUL is refused before the length is measured: the length up to the
  ## NUL is not the name's, and the name past it is not the one Windows
  ## would open. Both make the name one the platform cannot represent, and
  ## no daemon or retry changes that, so `connectForClass` reports either as
  ## `crcPathTooLong`.
  case kind
  of endpointNamedPipe:
    let nulProblem = pipeNameNulProblem(path, "the class pipe name")
    if nulProblem.len > 0:
      return nulProblem
    let bound = if limit > 0: limit else: windowsPipeNameLimit
    let length = pipeNameLength(path)
    if length > bound:
      return "the class pipe name " & path & " is " & $length &
        " UTF-16 characters long, longer than the " & $bound &
        " a pipe name may be (" & pipeNamePrefixes & ")"
  of endpointUnixSocket, endpointUnsupported:
    let bound = if limit > 0: limit else: unixSocketPathLimit
    if path.len >= bound:
      return "the class socket path " & path & " is " & $path.len &
        " bytes long; a Unix socket path must be shorter than " & $bound &
        " bytes on this platform (shorten the endpoint's directory, for " &
        "example RUNQUOTA_USER_ENDPOINT_DIR or --socket)"
  ""

proc classEndpoint*(endpoint: Endpoint; className: string): Endpoint =
  ## The endpoint of `className`'s socket beside `endpoint`. Raises
  ## `ClassEndpointError` when the derived path does not fit the platform.
  case endpoint.kind
  of endpointNamedPipe:
    let derived = classSocketPathFor(endpoint.path, className,
      endpointNamedPipe, endpoint.rendezvousPath)
    result =
      if endpoint.rendezvousPath.len > 0: endpointForPath(derived)
      else: Endpoint(kind: endpointNamedPipe, path: derived)
  of endpointUnixSocket:
    let derived = classSocketPathFor(endpoint.path, className,
      endpointUnixSocket)
    result = Endpoint(kind: endpointUnixSocket, path: derived,
      rendezvousPath: derived)
  of endpointUnsupported:
    raise newException(ClassEndpointError,
      "an unsupported endpoint has no class sockets")
  let problem = classEndpointProblem(result.path, result.kind)
  if problem.len > 0:
    raise newException(ClassEndpointError, problem)

when defined(posix):
  proc socketDirectorySpelling(path: string): string =
    # `parentDir` and `/` normalize `..` before looking at symlinks, so
    # `alias/../ep/d.sock` would lose the alias the kernel follows. Remove
    # only the socket's final component, leaving filesystem traversal intact.
    let separator = path.rfind('/')
    if separator < 0: ""
    elif separator == 0: "/"
    else: path[0 ..< separator]

  proc besideSocket(path, name: string): string =
    let directory = socketDirectorySpelling(path)
    if directory.len == 0: name
    elif directory.endsWith('/'): directory & name
    else: directory & "/" & name

proc defaultStatsTablePath*(endpoint: Endpoint): string =
  ## Where the published aggregate table is, derived from the endpoint so
  ## the two cannot end up in different directories — a table published
  ## somewhere the clients of THIS daemon do not look is an unpublished
  ## table with extra moving parts, and it fails silently as a permanently
  ## cold cache.
  ##
  ## POSIX: beside the socket in the directory the kernel binds it in. The
  ## socket's spelling is kept up to its last separator, so an ancestor
  ## symlink followed by ``..`` names the symlink target's parent exactly as
  ## it does for the socket, and the derived path resolves to the same
  ## verified directory the socket lives in.
  ##
  ## WINDOWS: beside the path the pipe was derived from, and nowhere for a
  ## pipe named outright. A named pipe has no directory, so the table goes
  ## where the caller's own path puts it -- the same directory a Unix socket
  ## of that path would have been bound in -- and a pipe given as
  ## ``\\.\pipe\...``, the host-wide default among them, has no
  ## published table at all: clients fall back to the socket, which answers
  ## everything the table can. Inventing a directory for it would put a
  ## daemon-owned segment on a path nobody provisioned and nobody verifies,
  ## which is the squatting hazard the rendezvous rules exist to exclude.
  case endpoint.kind
  of endpointUnixSocket:
    when defined(posix): besideSocket(endpoint.path, statsTableSegmentName)
    else: parentDir(endpoint.path) / statsTableSegmentName
  of endpointNamedPipe:
    if endpoint.rendezvousPath.len == 0: ""
    else: parentDir(endpoint.rendezvousPath) / statsTableSegmentName
  of endpointUnsupported: ""

const leaseFileSuffix* = ".leases"
  ## The daemon's lease file: every running lease, kept in shared memory so
  ## that the next daemon on this endpoint charges the children that outlive
  ## this one (the user book's "Running leases across a restart"). Beside the
  ## socket, in the verified rendezvous directory, which the boot clears on
  ## Linux and macOS -- when every lease ends anyway.
  ##
  ## NAMED AFTER THE ENDPOINT, as the lifetime lock is (`<socket>.lock`), and
  ## not one fixed name per directory: two daemons can share a rendezvous
  ## directory (the per-user directory holds `runquotad-<digest>.sock` beside
  ## `runquotad.sock` when a running daemon refuses a client), and one file
  ## for both would give one endpoint's leases two writers, each replacing
  ## the other's file at start.

proc defaultLeaseFilePath*(endpoint: Endpoint; stateDirectory: string): string =
  ## Where the daemon serving `endpoint` keeps its lease file.
  ##
  ## POSIX: `<socket path>.leases`, beside the socket. WINDOWS: beside the
  ## path the pipe was derived from (`<that path>.leases`); a pipe named
  ## outright has no directory of its own, so its daemon keeps the file in
  ## its own state directory (`stateDirectory`, the directory of the host
  ## identity file, verified on start), named after the pipe. Unlike the
  ## published table, a lease file cannot be skipped -- without it a restart
  ## over-admits -- so the pipe named outright gets a place rather than none.
  ## The one exception is a host whose state directory was never created
  ## (unprovisioned): the daemon does not create it, and runs without a file
  ## (`startLeaseFile`).
  ## "" only for an endpoint kind with no file system at all.
  case endpoint.kind
  of endpointUnixSocket:
    endpoint.path & leaseFileSuffix
  of endpointNamedPipe:
    if endpoint.rendezvousPath.len > 0:
      endpoint.rendezvousPath & leaseFileSuffix
    elif stateDirectory.len > 0:
      var name = ""
      let at = endpoint.path.rfind('\\')
      for ch in (if at >= 0: endpoint.path[at + 1 .. ^1] else: endpoint.path):
        name.add(if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}: ch
                 else: '_')
      if name.len == 0: name = "runquotad"
      stateDirectory / (name & leaseFileSuffix)
    else: ""
  of endpointUnsupported: ""

proc requiredSegmentMode*(scope: SegmentScope): int =
  ## The mode a segment of ``scope`` must be created with and verified at.
  ## Segment files themselves arrive with the shared-memory transport; this
  ## is the rule they adopt, kept beside the directory rule because the two
  ## are the same requirement applied to different objects.
  case scope
  of segmentPerUser: perUserSegmentMode
  of segmentHostWide: hostWideSegmentMode

proc segmentIsGroupReadable*(scope: SegmentScope): bool =
  (requiredSegmentMode(scope) and 0o040) != 0

proc modeText*(mode: int): string =
  if mode < 0: "unknown" else: toOct(mode, 4)

proc groupText*(policy: RendezvousPolicy): string =
  if policy.groupGid >= 0:
    policy.groupName & " (gid " & $policy.groupGid & ")"
  else:
    policy.groupName & " (no such group on this host)"

when defined(posix):
  proc lookupUserUid(name: string): int64 =
    if name.len == 0:
      return -1
    let entry = getpwnam(name.cstring)
    if entry == nil: -1 else: int64(entry.pw_uid)

  proc lookupGroupGid(name: string): int64 =
    ## By name, or by NUMERIC GID. The numeric form exists because a group
    ## can be real and unnamed to this process -- a host that has not
    ## created `runquota` yet, a directory-service lookup that is
    ## unavailable -- and "the group could not be resolved" must not be a
    ## quiet way to switch the group check off.
    if name.len == 0:
      return -1
    try:
      return int64(parseBiggestInt(name))
    except ValueError:
      discard
    let entry = getgrnam(name.cstring)
    if entry == nil: -1 else: int64(entry.gr_gid)

proc privateRendezvousPolicy*(): RendezvousPolicy =
  ## Explicit owner-only policy for an invocation's unique POSIX endpoint.
  ## Host account/group overrides do not define this endpoint's principal.
  when defined(posix):
    RendezvousPolicy(ownerUid: int64(geteuid()), groupGid: -1,
      directoryMode: singleUserEndpointDirectoryMode,
      socketMode: singleUserEndpointSocketMode, scope: rendezvousPrivate)
  else:
    raise newException(EndpointTrustError,
      "private RunQuota endpoints require POSIX")

proc rendezvousPolicy*(): RendezvousPolicy =
  ## The configuration both halves verify against.
  ## ``RUNQUOTA_ENDPOINT_SCOPE=private`` explicitly selects the invoking
  ## effective uid and owner-only modes; absent selection or ``host`` keeps
  ## the host resolution below. Unknown values fail at the trust boundary.
  ##
  ## ``ownerUid`` resolves, in order: an explicit
  ## ``RUNQUOTA_ENDPOINT_OWNER_UID``; the ``runquota`` account, when the
  ## host has one; this process's own uid. The last is the single-account
  ## development case, where the daemon and the client ARE the same person
  ## and "the daemon's uid" and "my uid" coincide -- which is why the
  ## fallback is not a hole: it never widens what is accepted beyond one
  ## uid.
  ##
  ## ``groupGid`` resolves ``RUNQUOTA_ENDPOINT_GROUP`` (default
  ## ``runquota``) by name or by numeric gid. A host without that group
  ## yields -1, AND THAT CHANGES THE SCOPE rather than merely skipping a
  ## check: the policy becomes ``rendezvousSingleUser``, ``0700``/``0600``,
  ## owner-only, and ``rendezvousDegradationReport`` says so. See
  ## ``RendezvousScope`` for why silently dropping the group comparison is
  ## the one answer that is not available.
  let scope = getEnv("RUNQUOTA_ENDPOINT_SCOPE", "host")
  if scope == "private":
    return privateRendezvousPolicy()
  if scope != "host":
    raise newException(EndpointTrustError,
      "RUNQUOTA_ENDPOINT_SCOPE must be host or private, got: " & scope)
  when defined(posix):
    let groupName = getEnv("RUNQUOTA_ENDPOINT_GROUP", defaultRendezvousGroup)
    var owner = -1'i64
    let ownerOverride = getEnv("RUNQUOTA_ENDPOINT_OWNER_UID")
    if ownerOverride.len > 0:
      try:
        owner = int64(parseBiggestInt(ownerOverride))
      except ValueError:
        owner = -1
    if owner < 0:
      owner = lookupUserUid(defaultRendezvousUser)
    if owner < 0:
      owner = int64(getuid())
    let gid = lookupGroupGid(groupName)
    if gid >= 0:
      RendezvousPolicy(
        ownerUid: owner,
        groupGid: gid,
        groupName: groupName,
        directoryMode: endpointDirectoryMode,
        socketMode: endpointSocketMode,
        scope: rendezvousShared
      )
    else:
      RendezvousPolicy(
        ownerUid: owner,
        groupGid: -1,
        groupName: groupName,
        directoryMode: singleUserEndpointDirectoryMode,
        socketMode: singleUserEndpointSocketMode,
        scope: rendezvousSingleUser
      )
  else:
    # Windows: named pipes, no directory and no mode. Reported as shared
    # because nothing has been degraded -- the kernel object namespace
    # carries its own ACL.
    RendezvousPolicy(
      ownerUid: -1, groupGid: -1, groupName: defaultRendezvousGroup,
      directoryMode: endpointDirectoryMode, socketMode: endpointSocketMode,
      scope: rendezvousShared
    )

proc rendezvousDegradationReport*(policy = rendezvousPolicy()): string =
  ## Empty EXACTLY when the endpoint is the shared, group-gated one.
  ##
  ## Non-empty is the whole point: the difference between "host-wide, and
  ## the group is what admits you" and "per-user, because this host has no
  ## such group" must be visible to whoever reads the daemon's output, not
  ## merely present in a comment. `runquotad` appends this to its listening
  ## line.
  case policy.scope
  of rendezvousShared: ""
  of rendezvousPrivate:
    " (private invocation endpoint: owner-only -- directory 0700, socket 0600)"
  of rendezvousSingleUser:
    " (single-user mode: no group \"" & policy.groupName &
      "\" on this host, so the endpoint is owner-only -- directory " &
      modeText(policy.directoryMode) & ", socket " &
      modeText(policy.socketMode) &
      "; create the group and restart to serve every member of it)"

proc endpointDirectoryPermissions*(policy = rendezvousPolicy()):
    set[FilePermission] =
  ## The rendezvous directory's mode as a permission set, for callers that
  ## have to CREATE such a directory (fixtures, mostly). Derived from the
  ## shipped policy rather than written as a literal: the mode is ``0750``
  ## where a ``runquota`` group exists and ``0700`` where it does not, and
  ## anything hardcoding either one is green on one kind of host and red on
  ## the other.
  result = {}
  let mode = policy.directoryMode
  if (mode and 0o400) != 0: result.incl fpUserRead
  if (mode and 0o200) != 0: result.incl fpUserWrite
  if (mode and 0o100) != 0: result.incl fpUserExec
  if (mode and 0o040) != 0: result.incl fpGroupRead
  if (mode and 0o020) != 0: result.incl fpGroupWrite
  if (mode and 0o010) != 0: result.incl fpGroupExec
  if (mode and 0o004) != 0: result.incl fpOthersRead
  if (mode and 0o002) != 0: result.incl fpOthersWrite
  if (mode and 0o001) != 0: result.incl fpOthersExec

when defined(posix):
  proc judgePathStat*(path: string; info: Stat; wantDirectory: bool;
                      requiredMode: int; expectedOwnerUid: int64;
                      label: string; expectedGroupGid = -1'i64;
                      wantSocket = false): PathTrust =
    ## The judgement of ``inspectPath`` over a ``Stat`` already read: by
    ## ``lstat`` there, and by ``fstat`` / ``fstatat`` through a directory
    ## descriptor in ``attestEndpoint``, so both apply one rule.
    result = PathTrust(reason: trustOk, path: path, mode: -1, ownerUid: -1,
                       groupGid: -1, message: "")
    result.mode = int(info.st_mode) and 0o7777
    result.ownerUid = int64(info.st_uid)
    result.groupGid = int64(info.st_gid)
    let isDirectory = S_ISDIR(info.st_mode)
    let isRegular = S_ISREG(info.st_mode)
    if (wantDirectory and not isDirectory) or
        (wantSocket and not S_ISSOCK(info.st_mode)) or
        ((not wantDirectory) and not wantSocket and not isRegular):
      result.reason = trustWrongType
      result.message = "runquota " & label & " " & path & ": mode " &
        modeText(result.mode) & " is not a " &
        (if wantDirectory: "directory" elif wantSocket: "socket"
          else: "regular file") &
        "; refusing to use it as a rendezvous path"
      return
    if result.ownerUid != expectedOwnerUid:
      result.reason = trustForeignOwner
      result.message = "runquota " & label & " " & path &
        ": refusing a path owned by uid " & $result.ownerUid &
        " with mode " & modeText(result.mode) &
        "; configured daemon owner uid " & $expectedOwnerUid &
        ", and a rendezvous point another user owns is a rendezvous point " &
        "another user controls"
      return
    if expectedGroupGid >= 0 and result.groupGid != expectedGroupGid:
      # THE GROUP IS THE ADMISSION BOUNDARY, so a wrong one is not
      # cosmetic. Too narrow and the daemon is unreachable by the users it
      # exists to bound; too wide and the wrong population may participate.
      # Either way the kernel is enforcing a different rule from the one
      # that was configured, which is precisely what must not be assumed.
      result.reason = trustForeignGroup
      result.message = "runquota " & label & " " & path &
        ": refusing a path in group gid " & $result.groupGid &
        " with mode " & modeText(result.mode) &
        "; the configured group is gid " & $expectedGroupGid &
        ", and group membership is what the kernel admits callers by"
      return
    let writable = (result.mode and 0o022) != 0
    if requiredMode < 0:
      # No exact mode demanded, but the invariant is not negotiable.
      if writable:
        result.reason = trustBadMode
        result.message = "runquota " & label & " " & path &
          ": refusing mode " & modeText(result.mode) &
          "; it is group- or world-writable, so another user can replace " &
          "what lives there"
        return
    elif result.mode != requiredMode:
      result.reason = trustBadMode
      result.message = "runquota " & label & " " & path &
        ": refusing mode " & modeText(result.mode) & ", required " &
        modeText(requiredMode) &
        (if writable:
          "; it is group- or world-writable, so another user can replace " &
            "what lives there"
        else:
          "; the mode was not verified as created and MUST NOT be assumed")
      return

  proc inspectPath*(path: string; wantDirectory: bool; requiredMode: int;
                    expectedOwnerUid: int64; label: string;
                    expectedGroupGid = -1'i64; wantSocket = false): PathTrust =
    ## The single implementation of "is this path trustworthy", shared by
    ## the rendezvous directory and by segment files.
    ##
    ## CHECK ORDER IS LOAD-BEARING. Ownership is checked before mode, so a
    ## directory owned by another user is reported as an ownership problem
    ## even when its mode is also wrong. Were the mode checked first, a
    ## build with the ownership check removed would still refuse most
    ## foreign directories -- for the wrong reason -- and the ownership
    ## check would be untestable. Every real foreign-owned directory on
    ## Unix is ``0755``, which is what makes mode-first fatal here. The
    ## group check sits BETWEEN the two, with ownership and group -- the
    ## two identity facts -- ahead of the mode.
    ##
    ## ``requiredMode < 0`` means "no exact mode is specified": the path
    ## must still not be group- or other-writable, which is the invariant,
    ## but the caller has not committed to a single legal mode. Used for
    ## a state directory an operator named explicitly, where the exact mode
    ## is their decision and "somebody else can replace what lives there"
    ## is still not.
    result = PathTrust(reason: trustOk, path: path, mode: -1, ownerUid: -1,
                       groupGid: -1, message: "")
    if path.len == 0:
      result.reason = trustMissing
      result.message = "runquota " & label & ": no path was given"
      return
    var info: Stat
    # `lstat`, not `stat`: following a symlink would check the mode of
    # whatever it points at while the daemon binds through the link.
    if lstat(path.cstring, info) != 0:
      let code = errno
      if code == ENOENT or code == ENOTDIR:
        result.reason = trustMissing
        result.message = "runquota " & label & " " & path & ": does not exist"
      else:
        result.reason = trustUnreadable
        result.message = "runquota " & label & " " & path &
          ": cannot be inspected (errno " & $code & ")"
      return
    result = judgePathStat(path, info, wantDirectory, requiredMode,
      expectedOwnerUid, label, expectedGroupGid, wantSocket)

when defined(windows):
  const
    windowsSystemSid* = "S-1-5-18"
      ## ``NT AUTHORITY\SYSTEM``: the account the shipped MSI registers
      ## ``runquotad`` to run as (``Account="LocalSystem"``).
    windowsAdministratorsSid* = "S-1-5-32-544"
      ## ``BUILTIN\Administrators``. The owner Windows gives an object an
      ## ELEVATED administrator creates, which is how an install step that
      ## runs elevated leaves the directory.
    windowsUsersSid* = "S-1-5-32-545"
      ## ``BUILTIN\Users``: every interactive local user.
    windowsCreatorOwnerSid* = "S-1-3-0"
      ## ``CREATOR OWNER``. A placeholder, not a principal: in an
      ## inheritable ACE it is replaced, on each new child, by that child's
      ## owner, and on the directory itself it matches nobody.
    windowsOwnerRightsSid* = "S-1-3-4"
      ## ``OWNER RIGHTS``: whoever currently owns the object.
    windowsWriteRights* = 0x500D0156'u32
      ## Every access right that lets a principal change what a directory
      ## holds, or who may: the specific bits of ``FILE_GENERIC_WRITE`` --
      ## ``FILE_ADD_FILE`` 0x2, ``FILE_ADD_SUBDIRECTORY`` 0x4,
      ## ``FILE_WRITE_EA`` 0x10, ``FILE_WRITE_ATTRIBUTES`` 0x100 -- plus
      ## ``FILE_DELETE_CHILD`` 0x40, ``DELETE`` 0x10000, ``WRITE_DAC``
      ## 0x40000, ``WRITE_OWNER`` 0x80000, and the generic
      ## ``GENERIC_WRITE`` 0x40000000 and ``GENERIC_ALL`` 0x10000000 that
      ## inheritable ACEs are commonly written with. Read and execute
      ## rights are not here: a directory everybody may READ is the
      ## ``0755`` the POSIX table asks for.

  proc windowsRightsText(mask: uint32): string =
    ## The write rights in ``mask``, in ``icacls``'s own abbreviations, so
    ## a refusal reads the way the tool an operator repairs it with does.
    const names = [
      (0x10000000'u32, "GA"), (0x40000000'u32, "GW"), (0x2'u32, "WD"),
      (0x4'u32, "AD"), (0x10'u32, "WEA"), (0x100'u32, "WA"),
      (0x40'u32, "DC"), (0x10000'u32, "D"), (0x40000'u32, "WDAC"),
      (0x80000'u32, "WO")]
    var parts: seq[string] = @[]
    for (bit, name) in names:
      if (mask and bit) != 0:
        parts.add(name)
    parts.join(",")

  proc windowsAceScopeText(flags: int): string =
    ## Where an ACE applies, in ``icacls``'s notation: ``(OI)(CI)(IO)``...
    var parts = ""
    if (flags and 0x01) != 0: parts.add("(OI)")
    if (flags and 0x02) != 0: parts.add("(CI)")
    if (flags and 0x08) != 0: parts.add("(IO)")
    if (flags and 0x04) != 0: parts.add("(NP)")
    if (flags and 0x10) != 0: parts.add("(I)")
    parts

  proc windowsPrincipalText*(sid: string): string =
    ## ``DOMAIN\name (S-1-...)``, or the bare SID when it does not resolve.
    let name = accountNameOfSid(sid)
    if name.len > 0: name & " (" & sid & ")" else: sid

  proc inspectDirectoryAcl*(path: string; expectedOwnerSid: string;
                            label: string): PathTrust =
    ## THE WINDOWS FORM OF ``inspectPath`` FOR A DIRECTORY: the same
    ## invariant, "nobody but this daemon -- and the principals that
    ## already control the whole machine -- can replace what lives here",
    ## stated on an owner SID and a DACL instead of a uid and a mode.
    ##
    ## ``docs/database.md`` §"Provisioning the host-wide state directory
    ## and the rendezvous" is the normative text. In short:
    ##
    ## 1. It must exist and be a DIRECTORY -- not a file, and not a
    ##    junction or symlink, which is refused rather than followed.
    ## 2. Its OWNER must be ``expectedOwnerSid`` (the account the daemon
    ##    runs as), SYSTEM, or Administrators. The owner of a Windows
    ##    object may always rewrite its DACL, so an owner is a principal
    ##    that can grant itself anything: a directory another account
    ##    owns is one another account controls. SYSTEM and Administrators
    ##    are accepted because they already control every file on the host
    ##    (``SeTakeOwnershipPrivilege``, ``SeRestorePrivilege``), so
    ##    trusting them adds no one who could not already replace
    ##    ``host-id`` -- which is also why the POSIX check does not guard
    ##    against root.
    ## 3. It must HAVE a DACL. A NULL DACL grants Everyone full control.
    ## 4. No ALLOW ACE may grant a write right (``windowsWriteRights``) to
    ##    anyone but the owner, ``expectedOwnerSid``, SYSTEM,
    ##    Administrators, ``OWNER RIGHTS``, or ``CREATOR OWNER``. INHERIT-
    ##    ONLY ACEs COUNT: an ACE that applies only to children is exactly
    ##    what would hand another user control of the ``host-id`` the
    ##    daemon is about to create. ``CREATOR OWNER`` is accepted because
    ##    it resolves, on each child, to that child's creator, and rule 4
    ##    is what restricts who can create one. ``CREATOR GROUP`` is NOT:
    ##    it resolves to the creator's primary GROUP, whose other members
    ##    are nobody this rule has vetted. A deny ACE only ever removes
    ##    access, and is not consulted.
    ## 5. An allow ACE this code cannot read the trustee of is REFUSED.
    ##    "Could not tell who it grants" is not "grants nobody".
    ##
    ## CHECK ORDER IS LOAD-BEARING, as in ``inspectPath``: ownership is
    ## judged before the DACL, and the owner is among the principals the
    ## DACL rule accepts -- as the POSIX rule ignores the owner's own mode
    ## bits -- so a directory owned by another account and writable only
    ## by it is refused FOR ITS OWNER. Were the ownership check removed,
    ## such a directory would be accepted, which is what makes the
    ## ownership check testable at all.
    ##
    ## There is no Windows form of the POSIX arm's EXACT mode. A DACL has
    ## no single canonical value -- the same access is expressed by many
    ## ACE lists -- so the invariant is what is enforced for every state
    ## directory, default or named.
    result = PathTrust(reason: trustOk, path: path, mode: -1, ownerUid: -1,
                       groupGid: -1, ownerSid: "", message: "")
    if path.len == 0:
      result.reason = trustMissing
      result.message = "runquota " & label & ": no path was given"
      return
    let facts = readDirectorySecurity(path)
    if facts.errorCode in [NoSuchFileError, NoSuchPathError]:
      result.reason = trustMissing
      result.message = "runquota " & label & " " & path & ": does not exist"
      return
    if facts.errorCode != 0:
      result.reason = trustUnreadable
      result.message = "runquota " & label & " " & path &
        ": cannot be inspected (Windows error " & $facts.errorCode & ")"
      return
    result.ownerSid = facts.ownerSid
    const
      fileAttributeDirectory = 0x10'u32
      fileAttributeReparsePoint = 0x400'u32
    if (facts.attributes and fileAttributeReparsePoint) != 0:
      result.reason = trustWrongType
      result.message = "runquota " & label & " " & path &
        ": is a reparse point (a junction or symbolic link), not a " &
        "directory; refusing to follow it, since its own ACL says nothing " &
        "about the directory it leads to"
      return
    if (facts.attributes and fileAttributeDirectory) == 0:
      result.reason = trustWrongType
      result.message = "runquota " & label & " " & path &
        ": is not a directory"
      return
    let owner = facts.ownerSid
    if owner.len == 0 or expectedOwnerSid.len == 0 or
        owner notin [expectedOwnerSid, windowsSystemSid,
                     windowsAdministratorsSid]:
      result.reason = trustForeignOwner
      result.message = "runquota " & label & " " & path &
        ": refusing a directory owned by " &
        (if owner.len > 0: windowsPrincipalText(
            owner) else: "an unreadable owner") &
        "; this process runs as " &
        (if expectedOwnerSid.len > 0: windowsPrincipalText(expectedOwnerSid)
          else: "an account whose SID could not be read") &
        ", and only that account, SYSTEM (" & windowsSystemSid &
        ") or Administrators (" & windowsAdministratorsSid &
        ") may own it -- the owner of a directory can rewrite its ACL, so " &
        "a directory another account owns is one another account controls"
      return
    if not facts.daclPresent:
      result.reason = trustBadAcl
      result.message = "runquota " & label & " " & path &
        ": refusing a directory with no DACL, which grants Everyone full " &
        "control, so another user can replace what lives there"
      return
    let trusted = [owner, expectedOwnerSid, windowsSystemSid,
                   windowsAdministratorsSid, windowsOwnerRightsSid,
                   windowsCreatorOwnerSid]
    for ace in facts.aces:
      # Deny ACEs, in every form, only ever take access away.
      if ace.aceType in [1, 6, 10, 12]:
        continue
      let grants = ace.aceType in [0, 5, 9, 11]
      if grants and ace.sidKnown and
          (ace.mask and windowsWriteRights) == 0:
        continue
      if grants and ace.sidKnown and ace.sid in trusted:
        continue
      result.reason = trustBadAcl
      if grants and ace.sidKnown:
        result.message = "runquota " & label & " " & path &
          ": refusing an ACL that grants " & windowsPrincipalText(ace.sid) &
          " " & windowsAceScopeText(ace.flags) & "(" &
          windowsRightsText(ace.mask) & "); it is writable by a principal " &
          "other than its owner, SYSTEM and Administrators, so another " &
          "user can replace what lives there"
      else:
        result.message = "runquota " & label & " " & path &
          ": refusing an ACL carrying an ACE of type " & $ace.aceType &
          " whose trustee or meaning could not be read; an entry that " &
          "cannot be vetted is not one that grants nothing"
      return

when defined(posix):
  type DirectoryUnreadableError* = object of OSError
    ## A component could not be inspected because the caller may not search
    ## the directory above it (EACCES). ``resolvedParent`` is the fully
    ## resolved directory that was readable up to that point; everything
    ## the path names lies below it, whatever the unreadable part holds.
    resolvedParent*: string

  proc resolveDirectoryPath*(path: string): string =
    ## Resolve existing symlinks in filesystem order, retaining an absent
    ## suffix. Unlike lexical normalization followed by realpath, this keeps
    ## `link/..` relative to the link's target. Missing components may be
    ## created later, so their names still participate in the exclusion.
    if not isAbsolute(path) or '\0' in path:
      raise newException(OSError, "directory path must be absolute and contain no NUL")
    result = "/"
    var pending = path.split('/')
    var index, links: int
    while index < pending.len:
      let component = pending[index]
      inc index
      if component.len == 0 or component == ".": continue
      if component == "..":
        if result != "/": result = parentDir(result)
        continue
      let candidate =
        if result == "/": result & component
        else: result & "/" & component
      var info: Stat
      if lstat(candidate.cstring, info) == 0:
        if S_ISLNK(info.st_mode):
          inc links
          if links > 40:
            raiseOSError(OSErrorCode(ELOOP), "resolving directory " & path)
          let target = expandSymlink(candidate)
          if isAbsolute(target): result = "/"
          let remaining =
            if index < pending.len: pending[index .. ^1]
            else: newSeq[string]()
          pending = target.split('/') & remaining
          index = 0
          continue
        if not S_ISDIR(info.st_mode):
          raiseOSError(OSErrorCode(ENOTDIR), "resolving directory " & candidate)
      elif errno == EACCES:
        var denied = newException(DirectoryUnreadableError,
          "resolving directory " & candidate & ": " &
          osErrorMsg(OSErrorCode(EACCES)))
        denied.resolvedParent = result
        raise denied
      elif errno != ENOENT:
        raiseOSError(osLastError(), "resolving directory " & candidate)
      result = candidate

  proc directoryResolvesWithin*(path, directory: string): bool =
    ## Compare directory identities including absent suffixes; separators
    ## distinguish a descendant from an unrelated name sharing its prefix.
    let boundary = resolveDirectoryPath(directory)
    proc within(candidate: string): bool =
      boundary == "/" or candidate == boundary or
        candidate.startsWith(boundary & "/")
    try:
      within(resolveDirectoryPath(path))
    except DirectoryUnreadableError as denied:
      # The answer must not depend on the host's permissions: a boundary
      # provisioned 0750 for a group the caller is not in is still the
      # boundary. Resolution reached `resolvedParent` through readable
      # directories only, so when that is inside the boundary the whole
      # path is, however the unreadable remainder (symlinks, `..`) goes;
      # nothing below it is inspected. Outside the boundary, an unreadable
      # ancestor leaves the question open, so the error propagates.
      if within(denied.resolvedParent): true
      else: raise

when defined(linux):
  proc ownUidIsUnmappedOverflow*(uid: int64): bool =
    ## Whether `uid` is the kernel's overflow uid and no inside range of
    ## `/proc/self/uid_map` covers it (false when `/proc` cannot be read).
    try:
      let overflow = int64(parseBiggestInt(
        readFile("/proc/sys/kernel/overflowuid").strip()))
      var map: seq[IdRange]
      if not parseIdMap(readFile("/proc/self/uid_map"), map):
        return false
      unmappedId(uid, overflow, map)
    except CatchableError:
      false

proc withoutUnmappedOwnerMatch(trust: PathTrust; policy: RendezvousPolicy;
                               label: string): PathTrust =
  ## Owner trust requires a mapped own uid: with an unmapped one
  ## (`ownUidIsUnmappedOverflow`) an owner match is refused unless attested.
  result = trust
  when defined(linux):
    if policy.scope == rendezvousPrivate and
        trust.reason notin {trustMissing, trustUnreadable, trustWrongType} and
        trust.ownerUid == policy.ownerUid and
        ownUidIsUnmappedOverflow(policy.ownerUid):
      result.reason = trustForeignOwner
      result.message = "runquota " & label & " " & trust.path &
        ": refusing a path owned by uid " & $trust.ownerUid & " with mode " &
        modeText(trust.mode) & "; this process's own uid " &
        $policy.ownerUid & " is the overflow uid of a user namespace that " &
        "does not map it, so an owner match names no account"
  else:
    discard (policy, label)

proc endpointDirectoryTrust*(endpoint: Endpoint;
                             policy = rendezvousPolicy()): PathTrust =
  ## Whether the directory the endpoint's socket lives in may be used.
  ## ``trustMissing`` is reported rather than refused: the daemon is about
  ## to create it with an explicit mode, and a client gets an ordinary
  ## connect failure.
  ##
  ## THE PREDICATE'S SHAPE CHANGED WITH THE ENDPOINT. It used to assert
  ## ``owner == getuid()`` and ``mode == 0700``, which was coherent while
  ## the rendezvous was per-user and is exactly backwards now: a shared
  ## rendezvous is owned by the DAEMON, and a client demanding it be owned
  ## by itself would refuse every correctly-deployed host. What is asserted
  ## instead is the daemon's configured uid, the configured group, and --
  ## the invariant that survives both -- never group- or other-writable.
  case endpoint.kind
  of endpointUnixSocket:
    when defined(posix):
      var directory = parentDir(endpoint.path)
      if policy.scope == rendezvousPrivate:
        # Policy values are public API. Revalidate the fixed private
        # contract here even when a caller changed a constructor's fields.
        if policy.ownerUid != int64(geteuid()):
          return PathTrust(reason: trustForeignOwner, path: endpoint.path,
            message: "private RunQuota policy requires the effective caller uid")
        if policy.groupGid != -1:
          return PathTrust(reason: trustForeignGroup, path: endpoint.path,
            message: "private RunQuota policy must be owner-only")
        if policy.directoryMode != 0o700 or policy.socketMode != 0o600:
          return PathTrust(reason: trustBadMode, path: endpoint.path,
            message: "private RunQuota policy requires directory 0700 and socket 0600")
        directory = socketDirectorySpelling(endpoint.path)
        if not isAbsolute(endpoint.path) or '\0' in endpoint.path:
          return PathTrust(reason: trustWrongType, path: endpoint.path,
            message: "private RunQuota policy requires an explicit absolute " &
              "socket outside the host rendezvous directory")
        try:
          if directoryResolvesWithin(directory, hostWideEndpointDir):
            return PathTrust(reason: trustWrongType, path: endpoint.path,
              message: "private RunQuota policy requires an explicit absolute " &
                "socket outside the host rendezvous directory")
        except OSError as error:
          return PathTrust(reason: trustUnreadable, path: endpoint.path,
            message: "runquota private endpoint directory cannot be resolved: " &
              error.msg)
      withoutUnmappedOwnerMatch(inspectPath(directory, wantDirectory = true,
        requiredMode = policy.directoryMode,
        expectedOwnerUid = policy.ownerUid,
        label = "endpoint directory",
        expectedGroupGid = policy.groupGid), policy, "endpoint directory")
    else:
      PathTrust(reason: trustOk, path: "", mode: -1, ownerUid: -1,
                groupGid: -1, message: "")
  of endpointNamedPipe, endpointUnsupported:
    # Windows: named pipes live in the kernel object namespace, so there is
    # no directory to own and no mode to widen.
    PathTrust(reason: trustOk, path: "", mode: -1, ownerUid: -1, groupGid: -1,
              message: "")

when defined(windows):
  proc windowsSegmentTrust(path: string; requiredMode: int): PathTrust =
    ## ``inspectPath`` for a segment FILE on Windows: the same checks in the
    ## same order -- existence, type, OWNERSHIP, then mode -- over the owner
    ## SID and the DACL's projected mode, with the same refusal wording so a
    ## message reads the same on every platform.
    result = PathTrust(reason: trustOk, path: path, mode: -1, ownerUid: -1,
                       groupGid: -1, ownerSid: "", message: "")
    let label = "segment"
    if path.len == 0:
      result.reason = trustMissing
      result.message = "runquota " & label & ": no path was given"
      return
    if not fileExists(path) and not dirExists(path) and
        not symlinkExists(path):
      result.reason = trustMissing
      result.message = "runquota " & label & " " & path & ": does not exist"
      return
    let security = readFileSecurity(path)
    if not security.readable or security.mode < 0:
      result.reason = trustUnreadable
      result.message = "runquota " & label & " " & path &
        ": cannot be inspected (its security descriptor is unreadable)"
      return
    result.mode = security.mode
    result.ownerSid = sidText(security.owner)
    # A symlink is refused as the wrong type, for the reason `lstat` is used
    # on POSIX: following it would verify whatever it points at.
    if symlinkExists(path) or not fileExists(path):
      result.reason = trustWrongType
      result.message = "runquota " & label & " " & path & ": mode " &
        modeText(result.mode) & " is not a regular file" &
        "; refusing to use it as a rendezvous path"
      return
    let own = processOwnerSids()
    if security.owner notin own:
      var mine: seq[string] = @[]
      for sid in own: mine.add(sidText(sid))
      result.reason = trustForeignOwner
      result.message = "runquota " & label & " " & path &
        ": refusing a path owned by SID " & result.ownerSid &
        " with mode " & modeText(result.mode) &
        "; this process runs as SID " & mine.join(" / ") &
        ", and a rendezvous point another user owns is a rendezvous point " &
        "another user controls"
      return
    let writable = (result.mode and 0o022) != 0
    if result.mode != requiredMode:
      result.reason = trustBadMode
      result.message = "runquota " & label & " " & path &
        ": refusing mode " & modeText(result.mode) & ", required " &
        modeText(requiredMode) &
        (if writable:
          "; it is group- or world-writable, so another user can replace " &
            "what lives there"
        else:
          "; the mode was not verified as created and MUST NOT be assumed")

proc segmentTrust*(path: string; scope: SegmentScope;
                   expectedOwnerUid = -1'i64): PathTrust =
  ## Whether a shared-memory segment file may be mapped. Exposed now, and
  ## deliberately not called from anywhere yet, so the segments the
  ## shared-memory transport introduces adopt this rule instead of growing
  ## a second one.
  ##
  ## PER-USER STATE DOES NOT FOLLOW THE RENDEZVOUS, and this proc is where
  ## that is enforced. The rendezvous directory became group-traversable
  ## and its socket group-writable; the budget segment and the observation
  ## ring did NOT. So no ``RendezvousPolicy`` reaches this code: the owner
  ## is the calling user, the group is not consulted at all, and the mode
  ## comes from ``requiredSegmentMode``.
  ##
  ## WINDOWS: the same rule over the DACL's projection (`segment_mode`),
  ## with the owner compared as a SID. ``expectedOwnerUid`` has no meaning
  ## there; "this process's own" is the token's default owner or its user.
  when defined(posix):
    let owner =
      if expectedOwnerUid >= 0: expectedOwnerUid else: int64(getuid())
    inspectPath(path, wantDirectory = false,
      requiredMode = requiredSegmentMode(scope),
      expectedOwnerUid = owner,
      label = "segment")
  elif defined(windows):
    windowsSegmentTrust(path, requiredSegmentMode(scope))
  else:
    PathTrust(reason: trustOk, path: path, mode: -1, ownerUid: -1, groupGid: -1,
              message: "")

proc endpointDirectoryRefusal*(endpoint: Endpoint;
                               policy = rendezvousPolicy()): string =
  ## The refusal message, or the empty string when the directory is
  ## trustworthy or simply not there yet.
  let trust = endpointDirectoryTrust(endpoint, policy)
  if trust.reason in {trustOk, trustMissing}: "" else: trust.message

proc requireTrustedEndpointDir*(endpoint: Endpoint;
                                policy = rendezvousPolicy()) =
  let refusal = endpointDirectoryRefusal(endpoint, policy)
  if refusal.len > 0:
    raise newException(EndpointTrustError, refusal)

proc defaultEndpoint*(): Endpoint =
  let overridePath = getEnv("RUNQUOTA_SOCKET")
  if overridePath.len > 0:
    return endpointForPath(overridePath)
  when defined(posix):
    # A FIXED SYSTEM PATH, AND NOTHING CALLER-DERIVED IN IT.
    #
    # This used to be `<XDG_RUNTIME_DIR or TMPDIR>/runquota-$UID`, and the
    # `$UID` is the whole defect: user B did not fail to reach user A's
    # daemon, B COMPUTED A DIFFERENT PATH, found nothing, and started a
    # second daemon. Two daemons then admitted against their own view of
    # one machine's budget, which is RunQuota's primary mission failing in
    # the case it was built for -- and it failed SILENTLY, because both
    # users saw a working system.
    #
    # `XDG_RUNTIME_DIR` was not merely a bad default, it is unusable here
    # by construction: it is per-user `0700` by definition, so no fixed
    # path inside it can be shared.
    unixEndpoint(hostWideEndpointDir / endpointSocketName)
  elif defined(windows):
    # Windows: named pipes don't need a parent directory and live in the
    # NPFS namespace, so just return the canonical HOST-WIDE path. (This
    # comment said "per-user" until the defect above was removed, and a
    # stale comment beside a fixed constant is how the next reader learns
    # the wrong rule -- see `windowsHostWideEndpointPath`.)
    namedPipeEndpoint(defaultWindowsPipePath())
  else:
    Endpoint(kind: endpointUnsupported, path: "")

# ---------------------------------------------------------------------------
# The per-user endpoint, and the two lock files beside it.
#
# WHY A PER-USER ENDPOINT EXISTS AT ALL, given everything the section above
# says against one. The section above is about the HOST endpoint, and it still
# holds: a provisioned host has one daemon, at a fixed path, for everybody.
# This is the UNPROVISIONED case. There, `repro` used to start a private
# daemon per invocation on a per-build socket, so two concurrent builds of one
# user each admitted against the whole budget. One daemon per USER, at a path
# every process of that user computes identically, is the most global view an
# unprovisioned host can have without an operator: two users still get two
# daemons, and provisioning the service is still what gives a host one
# authority.
#
# THE PATH IS COMPUTED FROM THE FILESYSTEM AND THE EFFECTIVE UID, never from a
# per-process environment variable such as ``XDG_RUNTIME_DIR``: two processes
# of one user that saw different environments would compute two paths -- the
# defect ``defaultEndpoint`` above records, one level down. The one variable
# that IS read, ``RUNQUOTA_USER_ENDPOINT_DIR``, is an isolation knob for tests
# and for an operator who wants a second, separate per-user daemon; it is not
# discovery.
#
# The launcher protocol that uses these -- adopt or start under the start
# lock, the lifetime lock as the liveness test -- lives in reprobuild. What
# lives here is every NAME and every CHECK, so the launcher and the daemon
# cannot disagree about either.
# ---------------------------------------------------------------------------

when defined(posix):
  const
    userEndpointDirEnvVar* = "RUNQUOTA_USER_ENDPOINT_DIR"
      ## Names the per-user endpoint directory outright. Absolute, no NUL;
      ## a malformed value is an error. Empty means unset.
    userEndpointDirectoryMode* = 0o700
    endpointLockFileMode* = 0o600
      ## Both lock files: the lifetime lock and the start lock.
    lifetimeLockSuffix* = ".lock"
    startLockSuffix* = ".start"
    userEndpointLogName* = "runquotad.log"
      ## Where the launcher appends a daemon's standard output and error, in
      ## the endpoint directory.

  var
    oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
      ## Neither is exported by ``std/posix``.

  const
    lockShared = cint(1)
    lockExclusive = cint(2)
    lockNonBlocking = cint(4)
    lockUnlock = cint(8)
      ## The ``flock(2)`` operations; the same values on Linux, macOS and
      ## the BSDs (``<sys/file.h>``).

  proc flockCall(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}

  proc requireUsableDirectoryName(directory, origin: string) =
    if directory.len == 0 or not isAbsolute(directory) or '\0' in directory:
      raise newException(EndpointTrustError,
        origin & " must be an absolute directory path without NUL bytes, got: " &
          directory.escape)

  proc resolveUserEndpointDir*(euid: int64; overrideDir: string;
                               runUserRoot, tmpRoot: string): string =
    ## The three-step rule, with every input explicit so it can be tested
    ## without root and without the environment:
    ##
    ## 1. ``overrideDir`` (``RUNQUOTA_USER_ENDPOINT_DIR``), when non-empty.
    ## 2. ``<runUserRoot>/<euid>/runquota`` when ``<runUserRoot>/<euid>`` is
    ##    a REAL directory (``lstat``: a symbolic link does not count) owned
    ##    by ``euid`` with no group or other write permission. Only root can
    ##    create ``/run/user/<uid>``, so no other local user can have
    ##    occupied the path first. ``runUserRoot`` is empty where the step
    ##    does not exist (everywhere but Linux).
    ## 3. ``<tmpRoot>/runquota-<euid>``. Squatting on it is possible, and is
    ##    refused rather than tolerated by ``ensureUserEndpointDir``.
    if overrideDir.len > 0:
      requireUsableDirectoryName(overrideDir, userEndpointDirEnvVar)
      return overrideDir
    if runUserRoot.len > 0:
      let runtime = runUserRoot & "/" & $euid
      var info: Stat
      if lstat(runtime.cstring, info) == 0 and S_ISDIR(info.st_mode) and
          int64(info.st_uid) == euid and (int(info.st_mode) and 0o022) == 0:
        return runtime & "/runquota"
    tmpRoot & "/runquota-" & $euid

  proc userEndpointDir*(): string =
    ## The directory of this user's per-user daemon. Raises
    ## ``EndpointTrustError`` for a malformed ``RUNQUOTA_USER_ENDPOINT_DIR``.
    ## Computes; creates nothing (``ensureUserEndpointDir`` does).
    let runUserRoot = when defined(linux): "/run/user" else: ""
    # macOS: `/tmp` is a link to `/private/tmp`. Spelled `/tmp` on purpose:
    # the kernel resolves it identically for every process, and the
    # directory itself, the one that is verified, is the link's target's
    # child.
    resolveUserEndpointDir(int64(geteuid()), getEnv(userEndpointDirEnvVar),
      runUserRoot, "/tmp")

  proc userEndpoint*(): Endpoint =
    ## ``<userEndpointDir()>/runquotad.sock``. Always used with the PRIVATE
    ## policy (``RUNQUOTA_ENDPOINT_SCOPE=private``): owner-only directory and
    ## socket, owned by the effective uid.
    unixEndpoint(userEndpointDir() / endpointSocketName)

  proc lifetimeLockPath*(socketPath: string): string =
    ## ``<socket>.lock``: held exclusively by a daemon that bound a private
    ## endpoint itself, for its whole life. A daemon killed by ``SIGKILL``
    ## leaves its socket behind and the kernel releases this lock, which is
    ## what makes it -- and not the socket -- the liveness test.
    socketPath & lifetimeLockSuffix

  proc startLockPath*(socketPath: string): string =
    ## ``<socket>.start``: held by a launcher while it adopts or starts, so
    ## that concurrent invocations never start two daemons. A private-scope
    ## daemon never takes it (its launcher holds it while starting it); a
    ## host-scope daemon holds it only for the duration of its bind
    ## (``bindEndpoint``).
    socketPath & startLockSuffix

  proc userEndpointDirRefusal(directory, problem: string): string =
    ## Names the directory and BOTH remedies, as the specification requires:
    ## a directory another user created first is a denial of service that
    ## must stay loud, and its victim needs to know the way out.
    "runquota per-user endpoint directory " & directory & ": " & problem &
      ". It must be a directory owned by this user (uid " & $geteuid() &
      ") with mode " & modeText(userEndpointDirectoryMode) &
      "; remove it (whoever owns it can), or set " & userEndpointDirEnvVar &
      " to a directory of your own"

  proc ensureUserEndpointDir*(directory: string) =
    ## Creates, repairs and VERIFIES a per-user endpoint directory under the
    ## private policy (owner = effective uid, exact ``0700``, not a symbolic
    ## link). Raises ``EndpointTrustError`` for a refusal and ``OSError`` for
    ## a directory that cannot be created at all.
    ##
    ## * missing: ``mkdir`` with ``0700`` (only the last component -- the
    ##   parents are ``/run/user/<uid>``, ``/tmp`` or the operator's own);
    ## * owned by this user with another mode: set to ``0700`` through a
    ##   descriptor opened with ``O_NOFOLLOW | O_DIRECTORY``, whose identity
    ##   is checked against the one ``lstat`` saw, so a directory swapped for
    ##   a link in between is not what gets changed;
    ## * a symbolic link, a non-directory, or owned by anyone else: REFUSED,
    ##   never silently replaced. A ``/tmp`` path another user can create
    ##   first must stay a loud denial of service, not become a trust hole.
    requireUsableDirectoryName(directory, "the per-user endpoint directory")
    if mkdir(directory.cstring, Mode(userEndpointDirectoryMode)) != 0:
      let code = errno
      if code != EEXIST:
        raise newException(OSError,
          "runquota per-user endpoint directory " & directory &
            ": cannot create it (" & $strerror(code) & ")")
    var seen: Stat
    if lstat(directory.cstring, seen) != 0:
      raise newException(OSError,
        "runquota per-user endpoint directory " & directory &
          ": cannot be inspected (" & $strerror(errno) & ")")
    if S_ISLNK(seen.st_mode):
      raise newException(EndpointTrustError, userEndpointDirRefusal(directory,
        "is a symbolic link; refusing to follow it"))
    if not S_ISDIR(seen.st_mode):
      raise newException(EndpointTrustError, userEndpointDirRefusal(directory,
        "is not a directory"))
    # OWNERSHIP BEFORE MODE, as in `inspectPath`: a foreign directory is
    # refused for its owner and its mode is never touched.
    if int64(seen.st_uid) != int64(geteuid()):
      raise newException(EndpointTrustError, userEndpointDirRefusal(directory,
        "is owned by uid " & $seen.st_uid & " with mode " &
          modeText(int(seen.st_mode) and 0o7777)))
    if (int(seen.st_mode) and 0o7777) != userEndpointDirectoryMode:
      let fd = posix.open(directory.cstring,
        O_RDONLY or O_CLOEXEC or oNoFollow or oDirectory)
      if fd < 0:
        raise newException(EndpointTrustError, userEndpointDirRefusal(directory,
          "cannot be opened to repair its mode (" & $strerror(errno) & ")"))
      try:
        var opened: Stat
        if fstat(fd, opened) != 0 or opened.st_dev != seen.st_dev or
            opened.st_ino != seen.st_ino or opened.st_uid != seen.st_uid:
          raise newException(EndpointTrustError, userEndpointDirRefusal(
            directory, "changed while it was being checked"))
        if fchmod(fd, Mode(userEndpointDirectoryMode)) != 0:
          raise newException(EndpointTrustError, userEndpointDirRefusal(
            directory, "mode " & modeText(int(seen.st_mode) and 0o7777) &
              " cannot be set to " & modeText(userEndpointDirectoryMode) &
              " (" & $strerror(errno) & ")"))
      finally:
        discard posix.close(fd)
    # VERIFIED, whatever happened above: creating or repairing it correctly
    # says nothing about what is there now.
    let trust = inspectPath(directory, wantDirectory = true,
      requiredMode = userEndpointDirectoryMode,
      expectedOwnerUid = int64(geteuid()),
      label = "per-user endpoint directory")
    if trust.reason != trustOk:
      raise newException(EndpointTrustError,
        userEndpointDirRefusal(directory, trust.message))

  proc openEndpointLockFile*(path: string; create: bool): cint =
    ## Opens a lock file beside an endpoint: ``O_CLOEXEC | O_NOFOLLOW``, mode
    ## ``0600`` when created, refused unless it is a regular file owned by
    ## the effective uid. A file of ours with a wider mode is narrowed to
    ## ``0600``. Returns -1 only when ``create`` is false and the file does
    ## not exist; every other failure raises (``EndpointTrustError`` for a
    ## refusal, ``OSError`` otherwise).
    ##
    ## CLOSE-ON-EXEC IS THE POINT, not hygiene: a lock descriptor inherited by
    ## a child keeps the lock held after this process is gone, which is
    ## exactly the false "a daemon is alive here" the lock exists to rule out.
    var flags = O_CLOEXEC or oNoFollow
    flags = flags or (if create: O_RDWR or O_CREAT else: O_RDONLY)
    result = posix.open(path.cstring, flags, Mode(endpointLockFileMode))
    if result < 0:
      let code = errno
      if code == ENOENT and not create:
        return -1
      if code == ELOOP:
        raise newException(EndpointTrustError, "runquota lock file " & path &
          ": is a symbolic link; refusing to follow it")
      raise newException(OSError, "runquota lock file " & path &
        ": cannot be opened (" & $strerror(code) & ")")
    var info: Stat
    var refusal = ""
    if fstat(result, info) != 0:
      refusal = "cannot be inspected (" & $strerror(errno) & ")"
    elif not S_ISREG(info.st_mode):
      refusal = "is not a regular file"
    elif int64(info.st_uid) != int64(geteuid()):
      refusal = "is owned by uid " & $info.st_uid & ", not by this user (uid " &
        $geteuid() & ")"
    elif (int(info.st_mode) and 0o7777) != endpointLockFileMode and
        fchmod(result, Mode(endpointLockFileMode)) != 0:
      refusal = "mode " & modeText(int(info.st_mode) and 0o7777) &
        " cannot be set to " & modeText(endpointLockFileMode)
    if refusal.len > 0:
      discard posix.close(result)
      raise newException(EndpointTrustError,
        "runquota lock file " & path & ": " & refusal)

  proc releaseEndpointLock*(fd: cint) =
    ## Releases a lock taken by ``acquireLifetimeLock`` or
    ## ``acquireStartLock`` by closing its descriptor. A negative value is
    ## ignored.
    if fd >= 0:
      discard posix.close(fd)

  proc lifetimeLockHeld*(socketPath: string): bool =
    ## Whether a daemon holds the lifetime lock of ``socketPath`` right now:
    ## a SHARED non-blocking lock is taken and released at once. It succeeds
    ## against nobody and fails against an exclusive holder. A missing lock
    ## file means no daemon ever took it, so nobody holds it.
    let path = lifetimeLockPath(socketPath)
    let fd = openEndpointLockFile(path, create = false)
    if fd < 0:
      return false
    defer: discard posix.close(fd)
    while true:
      if flockCall(fd, lockShared or lockNonBlocking) == 0:
        discard flockCall(fd, lockUnlock)
        return false
      let code = errno
      if code == EINTR:
        continue
      if code == EWOULDBLOCK or code == EAGAIN:
        return true
      raise newException(OSError, "runquota lock file " & path &
        ": cannot be probed (" & $strerror(code) & ")")

  proc acquireLifetimeLock*(socketPath: string): cint =
    ## Takes the lifetime lock of ``socketPath`` (``flock(LOCK_EX |
    ## LOCK_NB)``) and returns its descriptor, which the caller holds until
    ## it exits. Raises ``EndpointTrustError`` naming the lock when another
    ## process holds it: a daemon is alive on this endpoint.
    let path = lifetimeLockPath(socketPath)
    result = openEndpointLockFile(path, create = true)
    while true:
      if flockCall(result, lockExclusive or lockNonBlocking) == 0:
        return
      let code = errno
      if code == EINTR:
        continue
      discard posix.close(result)
      if code == EWOULDBLOCK or code == EAGAIN:
        raise newException(EndpointTrustError,
          "runquota endpoint " & socketPath & ": another runquotad holds its " &
            "lifetime lock " & path & "; refusing to start a second daemon " &
            "on it")
      raise newException(OSError, "runquota lock file " & path &
        ": cannot be locked (" & $strerror(code) & ")")

  proc acquireStartLock*(socketPath: string): cint =
    ## Takes the start lock of ``socketPath`` (``flock(LOCK_EX)``, BLOCKING:
    ## a launcher waits for another launcher to finish adopting or starting)
    ## and returns its descriptor. Release it with ``releaseEndpointLock``.
    let path = startLockPath(socketPath)
    result = openEndpointLockFile(path, create = true)
    while flockCall(result, lockExclusive) != 0:
      let code = errno
      if code == EINTR:
        continue
      discard posix.close(result)
      raise newException(OSError, "runquota lock file " & path &
        ": cannot be locked (" & $strerror(code) & ")")

proc provisionEndpointDirCommand*(directory: string;
                                  policy = rendezvousPolicy()): string =
  ## The exact command an operator runs on a host the install step has not
  ## reached. Named in the refusal itself, for the same reason the
  ## host-state refusal names its own: an operator left to guess creates
  ## the directory as whoever is logged in, which is the failure the rule
  ## exists to prevent.
  ##
  ## THE GROUP IS NAMED ONLY WHEN THE HOST HAS IT. A host without the
  ## rendezvous group is in the owner-only single-user scope, where the
  ## group is not checked at all (`RendezvousScope`), and it is exactly the
  ## host that gets this message: naming the missing group there made the
  ## operator's `chown` fail with "invalid group", so the directory was never
  ## made.
  when defined(posix):
    let owner =
      if policy.scope == rendezvousShared and policy.groupName.len > 0:
        $policy.ownerUid & ":" & policy.groupName
      else:
        $policy.ownerUid
    "sudo mkdir -p " & directory & " && sudo chown " & owner & " " &
      directory & " && sudo chmod " & modeText(policy.directoryMode) & " " &
      directory
  else:
    "mkdir " & directory

proc missingEndpointDirRefusal*(directory: string;
                                policy = rendezvousPolicy()): string =
  ## The refusal for a fixed host-wide endpoint directory that does not exist.
  ##
  ## IT NAMES THE PROVISIONING THAT LASTS, beside the one-off commands. The
  ## directory lives on a tmpfs (`/run`, `/var/run`) that every boot empties,
  ## so a directory made by hand from this message is gone after the next
  ## reboot and the daemon refuses again; the install step recreates it at
  ## every boot, with the account and the group it needs.
  result = "runquota endpoint directory " & directory &
    ": does not exist. It is created by the RunQuota install " &
    "step, never by the daemon; provision it with: " &
    provisionEndpointDirCommand(directory, policy)
  when defined(linux):
    result.add " -- but " & parentDir(directory) & " is emptied at every " &
      "reboot, so that lasts until the next one. To have it at every boot, " &
      "with the runquota user and group, enable the install step: on NixOS " &
      "services.runquotad.enable = true; elsewhere a systemd-tmpfiles rule " &
      "(\"d " & directory & " " & modeText(policy.directoryMode) & " " &
      $policy.ownerUid &
      (if policy.scope == rendezvousShared: " " & policy.groupName else: "") &
      " -\" in /etc/tmpfiles.d/runquota.conf)"
  elif defined(macosx):
    result.add " -- but " & parentDir(directory) & " is emptied at every " &
      "reboot, so that lasts until the next one. To have it at every boot, " &
      "with the runquota user and group, enable the install step: on " &
      "nix-darwin services.runquotad.enable = true"
  if policy.scope == rendezvousSingleUser:
    result.add ". This host has no group \"" & policy.groupName &
      "\", so the endpoint is owner-only; a host-wide one needs that group, " &
      "which the install step creates"

when defined(posix):
  proc createRendezvousDirTree(path: string; policy: RendezvousPolicy) =
    ## Creates every missing component with an EXPLICIT mode, and puts the
    ## configured group on the components it created.
    ##
    ## ``mkdir(2)``'s mode argument is still masked by the umask, so a
    ## component this call created is chmod'ed to exactly the policy mode
    ## afterwards. A component that already existed is left alone and left
    ## to the verification that follows: silently tightening a directory
    ## somebody else made would turn the refusal this whole section is
    ## about into a repair.
    if path.len == 0 or path == "/":
      return
    var missing: seq[string] = @[]
    var walk = path
    while walk.len > 0 and walk != "/" and not dirExists(walk):
      missing.add(walk)
      let parent = parentDir(walk)
      if parent == walk:
        break
      walk = parent
    for i in countdown(missing.high, 0):
      let component = missing[i]
      if mkdir(component.cstring, Mode(policy.directoryMode)) != 0:
        if errno != EEXIST:
          raise newException(OSError,
            "runquota endpoint directory " & component &
              ": cannot create (errno " & $errno & ")")
      else:
        if policy.groupGid >= 0:
          # -1 as the uid leaves the owner alone; only the group moves.
          discard chown(component.cstring, cast[Uid](-1'i32),
                        Gid(policy.groupGid))
        discard chmod(component.cstring, Mode(policy.directoryMode))

  proc applySocketMode*(path: string; policy: RendezvousPolicy) =
    ## ``0660``, group ``runquota``, applied to the bound socket.
    ##
    ## The socket's own mode is belt to the directory's braces: some
    ## kernels enforce it on ``connect(2)`` and some historically did not,
    ## so the directory's search bit is what the non-member refusal
    ## actually rests on. Setting both means the boundary does not depend
    ## on which kernel this is.
    if policy.groupGid >= 0:
      discard chown(path.cstring, cast[Uid](-1'i32), Gid(policy.groupGid))
    discard chmod(path.cstring, Mode(policy.socketMode))

proc ensureEndpointDir*(endpoint: Endpoint; policy = rendezvousPolicy()) =
  ## Creates the rendezvous directory with an explicit mode and then
  ## VERIFIES it. Both halves are required: creating it correctly says
  ## nothing about a directory that was already there when we arrived.
  ##
  ## THE FIXED HOST-WIDE PATH IS NOT CREATED HERE. It is provisioned by the
  ## install step, exactly like the host-wide state directory and for the
  ## same reason: a path any caller can create is a path any caller can
  ## create DIFFERENTLY, with whatever owner and group the first starter
  ## happened to have -- and a rendezvous whose group is whoever started
  ## the daemon is a rendezvous with the wrong admission list. A path an
  ## operator named explicitly (``--socket``) is their decision and is
  ## still created on demand.
  case endpoint.kind
  of endpointUnixSocket:
    when defined(posix):
      # Validate even an empty path: Linux can otherwise bind it as an
      # abstract socket, bypassing the explicit private-path contract.
      if policy.scope == rendezvousPrivate:
        requireTrustedEndpointDir(endpoint, policy)
    if endpoint.path.len > 0:
      let directory = parentDir(endpoint.path)
      when defined(posix):
        if policy.scope != rendezvousPrivate and
            directory == hostWideEndpointDir and not dirExists(directory):
          raise newException(EndpointTrustError,
            missingEndpointDirRefusal(directory, policy))
        let creationDirectory =
          if policy.scope == rendezvousPrivate:
            resolveDirectoryPath(socketDirectorySpelling(endpoint.path))
          else: directory
        createRendezvousDirTree(creationDirectory, policy)
      else:
        createDir(directory)
      requireTrustedEndpointDir(endpoint, policy)
  of endpointNamedPipe, endpointUnsupported:
    # Windows: named pipes live in the kernel object namespace; no fs dir.
    discard

when defined(windows):
  proc raiseLastWinError(prefix: string) =
    ## `newException(OSError, ...)` with the message built by hand used to
    ## leave `OSError.errorCode` at its default (0): every caller through
    ## this proc then raised an `OSError` that LOOKED like it carried
    ## `GetLastError()`'s code in its text ("Windows error 2") but did not
    ## carry it in the field anything downstream actually reads.
    ## `runquota_client.tryConnectDefault`'s classifier
    ## (`osErrorKind(error.errorCode)`) read 0, fell through to `cfkOther`
    ## for every failure on this transport -- including a plain ENOENT-
    ## shaped "no daemon here" (Windows error 2/3, which `osErrorKind`
    ## already maps to `cfkAbsent`) -- so a build or test run with no
    ## daemon printed a spurious "warning: cannot use the RunQuota
    ## daemon..." on Windows where the POSIX transport (`raiseOSError`,
    ## which does set the field) stays silent. `raiseOSError` builds the
    ## same information (the system's own message for the code, the call
    ## that failed as `additionalInfo`) and sets `errorCode` correctly.
    raiseOSError(osLastError(), prefix)

  var cachedPipeSecurity: PipeSecurity
  var pipeSecurityBuilt = false

  proc pipeSecurity(): ptr PipeSecurity =
    ## Built ONCE per daemon process and reused for every instance this
    ## accept loop creates -- group-SID lookup is a real syscall, and the
    ## descriptor is immutable once built, so there is nothing instance-
    ## specific to recompute. See `segment_mode.initPipeSecurity`'s doc
    ## comment for what this descriptor expresses and why a pipe needs an
    ## explicit owner that a plain mode-projecting `SegmentSecurity` does
    ## not.
    ##
    ## OPERATOR DECISION, so that the host-wide pipe is both shared and
    ## protected against squatting: "a runquota group, matching Linux and macOS... owner = the daemon
    ## account (LocalSystem or the configured service account); DACL =
    ## the daemon account and SYSTEM full control, the runquota group
    ## read/write, nobody else; the same for class pipes." The group name
    ## is `RUNQUOTA_ENDPOINT_GROUP` (default `runquota`), the SAME
    ## variable `rendezvousPolicy`'s POSIX branch already reads, so the
    ## two platforms agree on the one knob that names it.
    if not pipeSecurityBuilt:
      let ownerSid = processTokenUserSid()
      let groupName = getEnv("RUNQUOTA_ENDPOINT_GROUP", defaultRendezvousGroup)
      let groupSid = lookupLocalAccountSid(groupName)
      initPipeSecurity(cachedPipeSecurity, ownerSid, groupSid)
      pipeSecurityBuilt = true
    addr cachedPipeSecurity

  proc createServerPipe(name: string; first: bool): WinHandle =
    # Windows: per CreateNamedPipeW, FILE_FLAG_FIRST_PIPE_INSTANCE (0x80000) is
    # required on the first instance to detect path collisions. Subsequent
    # instances must omit it. We also reject remote clients for security.
    var openMode = PIPE_ACCESS_DUPLEX_W
    if first:
      openMode = openMode or 0x00080000'i32 # FILE_FLAG_FIRST_PIPE_INSTANCE
    let mode = PIPE_TYPE_BYTE_W or PIPE_READMODE_BYTE_W or PIPE_WAIT_W or
      PIPE_REJECT_REMOTE_CLIENTS_W
    let security = pipeSecurity()
    # A SECURITY DESCRIPTOR BUILT HERE, NOT APPLIED AFTERWARDS: the same
    # "created with its mode, not given it afterwards" rule
    # `segment_mode`'s own header explains for files, and the only way to
    # set an OWNER at all without hitting the `WRITE_OWNER`-access wall a
    # post-creation `SetSecurityInfo` runs into (confirmed empirically
    # while investigating this; see the issue's *Update 2026-11-30*).
    # `security.ok` false (the group did not resolve and `buildAcl`-style
    # construction failed for some other reason, or this process's own
    # `TokenUser` could not be read) falls through to `nil`: the pipe
    # still gets Windows's own default DACL rather than refusing to
    # serve at all -- the same "host without the group degrades, it does
    # not refuse" rule `rendezvousPolicy` already applies on POSIX.
    let attrs = if security.ok: addr security.attributes else: nil
    result = createNamedPipeW(
      newWideCString(name),
      openMode,
      mode,
      PIPE_UNLIMITED_INSTANCES,
      DefaultPipeBufferSize,
      DefaultPipeBufferSize,
      0'i32,
      attrs
    )
    if result == INVALID_HANDLE_VALUE:
      raiseLastWinError("CreateNamedPipeW failed for " & name)

  proc connectClient(handle: WinHandle): bool =
    # Windows: ConnectNamedPipe returns 0 with last-error ERROR_PIPE_CONNECTED
    # when the client raced ahead and is already on the pipe. Both outcomes
    # mean "ready to use".
    #
    # ERROR_NO_DATA IS A CONNECTION TOO. It is what ConnectNamedPipe reports
    # when a client opened this instance AND CLOSED IT before the call: the
    # instance is connected to a peer that has already gone. That is the
    # named-pipe form of the connect-and-vanish peer a Unix socket's backlog
    # hands to `accept`, and it is answered the same way -- as an accepted
    # connection whose first read finds nothing, which the daemon counts as
    # ended before Hello and closes, releasing the instance. It used to be
    # raised as an accept failure WITHOUT releasing the instance, so every
    # later accept failed on the same dead handle, and 64 of them in a row
    # ended the accept loop: any client that opened the host-wide pipe and
    # dropped it quickly enough could take the daemon down.
    let rc = connectNamedPipe(handle, nil)
    if rc != 0:
      return true
    let err = osLastError().int32
    if err == ERROR_PIPE_CONNECTED or err == ERROR_NO_DATA:
      return true
    false

when defined(windows):
  const
    TrustedDaemonSidEnvVar* = "RUNQUOTA_TRUSTED_DAEMON_SID"
      ## Names an additional account (its string SID) a client accepts as
      ## the pipe's owner, beside `LocalSystem` and this process's own
      ## account -- for a service account other than `LocalSystem`. Unset:
      ## only the two built-in anchors are accepted.

  proc trustedDaemonOwnerSids(): seq[string] =
    ## FIXED anchors, resolved from THIS process's own token and from
    ## configuration -- never from anything read off any pipe at connect
    ## time. A client that instead trusted whatever account the SHARED
    ## endpoint happened to be owned by would let a squatter of THAT pipe
    ## define what every class pipe trusts too, which is exactly the hole
    ## this check exists to close (ct-review, condition 1).
    result = @[LocalSystemSid]
    let own = windowsSecurity.processUserSid()
    if own.len > 0:
      result.add(own)
    let configured = getEnv(TrustedDaemonSidEnvVar).strip()
    if configured.len > 0:
      result.add(configured.toUpperAscii)

  proc requireTrustedPipeOwner(handle: WinHandle; path: string) =
    ## Refuses a pipe this process did not create, and whose owner is
    ## none of `trustedDaemonOwnerSids()` -- read from the CONNECTED
    ## HANDLE with `GetSecurityInfo`, never from
    ## `GetNamedPipeServerProcessId` (a spoofable connection attribute,
    ## `kernelObjectOwnerSid`'s own doc comment has the citation). Raises
    ## `EndpointTrustError` (an `OSError` whose `errorCode` stays 0, so a
    ## caller that maps `ERROR_FILE_NOT_FOUND`/`ERROR_PATH_NOT_FOUND` to a
    ## "no daemon there" fallback -- `runquota_client.connectForClass`'s
    ## class-pipe path -- never mistakes a mismatch for an absent pipe and
    ## never falls back past it (ct-review, condition 2): an owner
    ## mismatch is refused outright, the same as a host that denies the
    ## class, not retried anywhere else and never run unleased.
    let (ownerSid, errorCode) = windowsSecurity.kernelObjectOwnerSid(handle)
    if errorCode != 0:
      discard closeHandle(handle)
      raise newException(EndpointTrustError,
        "runquota pipe " & path & ": could not read its owner (Windows " &
        "error " & $errorCode & "); a peer whose identity cannot be " &
        "obtained is refused like a mismatched one")
    if ownerSid.toUpperAscii notin trustedDaemonOwnerSids():
      discard closeHandle(handle)
      raise newException(EndpointTrustError,
        "runquota pipe " & path & " is owned by " & ownerSid &
        ", not by LocalSystem (" & LocalSystemSid & ") or this account's " &
        "own SID; refusing it rather than trusting whoever created it")

proc requireFitsPipeName(path: string) =
  ## Raises `EndpointPathTooLongError` when `path` is longer than a pipe
  ## name may be (`windowsPipeNameLimit`, the rule `classEndpointProblem`
  ## applies to a class pipe). Checked before the open: `CreateFileW`
  ## answers such a name with an error of its own, which a caller read as
  ## "nobody answered" and retried. The bound is the name's, so it is
  ## checked on every host, which also lets a test on any host hold the
  ## rule. The length is in UTF-16 code units (`pipeNameLength`), not bytes.
  ##
  ## A name holding a NUL (`pipeNameHoldsNul`) is refused the same way,
  ## with Windows' `ERROR_INVALID_NAME` (123) as its code: `CreateFileW`
  ## would read it only up to the NUL and open another pipe, and nothing
  ## can ever listen at the name as given.
  let nulProblem = pipeNameNulProblem(path, "pipe name")
  if nulProblem.len > 0:
    var error = newException(EndpointPathTooLongError, nulProblem)
    error.errorCode = 123'i32 # Windows: ERROR_INVALID_NAME
    raise error
  let length = pipeNameLength(path)
  if length > windowsPipeNameLimit:
    var error = newException(EndpointPathTooLongError,
      "pipe name too long: " & path & " is " & $length &
      " UTF-16 characters; a pipe name may be at most " &
      $windowsPipeNameLimit & " (" & pipeNamePrefixes & ")")
    error.errorCode = 206'i32 # Windows: ERROR_FILENAME_EXCED_RANGE
    raise error

# ---------------------------------------------------------------------------
# An endpoint attested from outside a user namespace.
#
# A client in a Linux user namespace that maps neither the daemon's account
# nor its group reads the endpoint as owned by the kernel's overflow ids, so
# the ordinary check above refuses it. `attestEndpoint` is the half that runs
# OUTSIDE the namespace, where the ordinary check can be made: it checks the
# endpoint through a directory descriptor, and returns the attestation and,
# when asked, an inheritable `O_PATH` descriptor of the socket file. It never
# returns or leaks a descriptor of the directory: that one is opened
# close-on-exec and closed before it returns. `attestedTargetFor` is the half
# that runs INSIDE: when the ordinary check refused the owner or the group,
# it reads the namespace, the attestation and the socket descriptor, and the
# pure decision (`runquota_ipc/endpoint_attestation`) says whether the
# connect may go through that descriptor. The rules and their reasons are in
# that module.
# ---------------------------------------------------------------------------

type
  EndpointAttestResult* = object
    ## What `attestEndpoint` found.
    ok*: bool
    value*: string
      ## The value of `RUNQUOTA_ENDPOINT_ATTESTED` (`renderAttestation`).
    descriptor*: int
      ## The socket's `O_PATH` descriptor, NOT close-on-exec, so a command
      ## this process executes inherits it; -1 when none was asked for or on
      ## a refusal. The caller owns it.
    refusal*: string
      ## The ordinary check's refusal, when `ok` is false.

when defined(linux):
  type
    StatFsBuffer {.importc: "struct statfs", header: "<sys/vfs.h>", final,
        pure.} = object
      f_type {.importc: "f_type".}: clong

  proc statfsCall(path: cstring; buffer: var StatFsBuffer): cint {.
    importc: "statfs", header: "<sys/vfs.h>".}
  proc openatCall(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}
  proc fstatatCall(dirfd: cint; path: cstring; buffer: var Stat;
                   flags: cint): cint {.importc: "fstatat",
                   header: "<sys/stat.h>".}

  var
    oPath {.importc: "O_PATH", header: "<fcntl.h>".}: cint
    atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW",
      header: "<fcntl.h>".}: cint

  const procSuperMagic = 0x9fa0'i64
    ## `PROC_SUPER_MAGIC` (`<linux/magic.h>`; statfs(2)).

  proc readProcText(path: string; ok: var bool): string =
    try:
      result = readFile(path)
    except IOError, OSError:
      ok = false

  proc readNamespaceView*(): NamespaceView =
    ## This process's `uid_map`, `gid_map` and the kernel's overflow ids.
    ## `readable` is false when any of them cannot be read or parsed.
    var ok = true
    let uidText = readProcText("/proc/self/uid_map", ok)
    let gidText = readProcText("/proc/self/gid_map", ok)
    let overflowUid = readProcText("/proc/sys/kernel/overflowuid", ok)
    let overflowGid = readProcText("/proc/sys/kernel/overflowgid", ok)
    if not ok:
      return NamespaceView(readable: false)
    result.readable = parseIdMap(uidText, result.uidMap) and
      parseIdMap(gidText, result.gidMap)
    try:
      result.overflowUid = int64(parseBiggestInt(overflowUid.strip()))
      result.overflowGid = int64(parseBiggestInt(overflowGid.strip()))
    except ValueError:
      result.readable = false

  proc procFdIsProcfs(): bool =
    ## Rule 5: `/proc/self/fd` is procfs, so `/proc/self/fd/<n>` names this
    ## process's descriptor `n` and not a file somebody put there.
    var buffer: StatFsBuffer
    statfsCall("/proc/self/fd", buffer) == 0 and
      int64(buffer.f_type) == procSuperMagic

  proc endpointPathExists(path: string): bool =
    ## Whether anything is at `path` (`lstat`: a link counts as something).
    ## Only absence (`ENOENT`, `ENOTDIR`) answers false.
    var info: Stat
    if lstat(path.cstring, info) == 0:
      return true
    errno != ENOENT and errno != ENOTDIR

  proc observeDescriptor(fd: cint): ObservedSocket =
    var info: Stat
    if fd < 0 or fstat(fd, info) != 0:
      return ObservedSocket(open: false)
    ObservedSocket(open: true, isSocket: S_ISSOCK(info.st_mode),
      mode: int(info.st_mode) and 0o7777, ownerUid: int64(info.st_uid),
      groupGid: int64(info.st_gid), linkCount: uint64(info.st_nlink),
      device: uint64(info.st_dev), inode: uint64(info.st_ino))

  proc refusedForUnmappedIdentity(trust: PathTrust): bool =
    ## Whether `trust` refused the endpoint for an id this process's user
    ## namespace does not map (`unmappedId`; the initial namespace maps every
    ## id, so it never does). Read for the refusal's explanation only.
    if trust.reason notin {trustForeignOwner, trustForeignGroup}:
      return false
    let view = readNamespaceView()
    if not view.readable:
      return false
    if trust.reason == trustForeignOwner:
      unmappedId(trust.ownerUid, view.overflowUid, view.uidMap)
    else:
      unmappedId(trust.groupGid, view.overflowGid, view.gidMap)

  type AttestedTarget = object
    verdict: AttestationVerdict
    connectPath: string
      ## `/proc/self/fd/<n>` when accepted.
    ownedFd: cint
      ## A descriptor this client opened itself and closes after the
      ## connect; -1 for an inherited one, which is kept for later connects.
    connection: AttestedConnection
    message: string
      ## The refusal when not accepted.

  proc attestedTargetFor(endpoint: Endpoint; policy: RendezvousPolicy;
                         ordinary: PathTrust;
                         pathAbsent: bool): AttestedTarget =
    ## Whether the attestation lets this client connect to an endpoint the
    ## ordinary check refused, and through which descriptor. Reads only what
    ## each rule needs, in the rules' order: nothing under `/proc/self/fd` is
    ## used before `statfs` has shown it is procfs.
    result = AttestedTarget(ownedFd: -1, message: ordinary.message)
    var input = AttestationInput(linux: true,
      ordinaryRefusedIdentity: ordinary.reason in
        {trustForeignOwner, trustForeignGroup},
      pathAbsent: pathAbsent,
      configuredUid: policy.ownerUid, configuredGid: policy.groupGid,
      endpointPath: endpoint.path,
      attestation: parseAttestation(getEnv(AttestationEnvVar)),
      requiredSocketMode: policy.socketMode)
    if input.attestation.ok and (input.ordinaryRefusedIdentity or
        (pathAbsent and input.attestation.attestation.hasFd)):
      input.namespace = readNamespaceView()
    var fd = cint(-1)
    var owned = false
    if attestationGate(input) == avAccepted:
      input.procIsProcfs = procFdIsProcfs()
      if input.procIsProcfs:
        let attestation = input.attestation.attestation
        if attestation.hasFd:
          fd = cint(attestation.fd)
        else:
          # The path is opened as an object, never followed: a symbolic
          # link opens as the link, and `fstat` then says it is no socket.
          fd = posix.open(endpoint.path.cstring,
            oPath or oNoFollow or O_CLOEXEC)
          owned = fd >= 0
        input.socket = observeDescriptor(fd)
    result.verdict = decideAttestation(input)
    if result.verdict != avAccepted:
      if owned:
        discard posix.close(fd)
      if recreatedVerdict(result.verdict):
        result.message = recreatedRefusal(endpoint.path,
          input.attestation.attestation.inode, input.socket)
      return
    result.connectPath = "/proc/self/fd/" & $fd
    result.ownedFd = if owned: fd else: cint(-1)
    result.connection = AttestedConnection(used: true,
      socketPath: endpoint.path, device: input.socket.device,
      inode: input.socket.inode,
      descriptor: (if owned: -1 else: int(fd)))

proc attestEndpoint*(endpoint: Endpoint; policy: RendezvousPolicy;
                     keepDescriptor: bool): EndpointAttestResult =
  ## The attesting half, run OUTSIDE the namespace: the ordinary check of
  ## the endpoint's directory and socket, made through a directory
  ## descriptor opened `O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`
  ## (`fstat` of it, and `fstatat(dir, <name>, AT_SYMLINK_NOFOLLOW)` of the
  ## socket), against the policy's owner, group and modes. With
  ## `keepDescriptor`, the socket is then opened `openat(dir, <name>,
  ## O_PATH | O_NOFOLLOW)` WITHOUT close-on-exec, and kept only when its
  ## `fstat` is the inode the check saw. The directory descriptor is closed
  ## before this returns, on every path. Linux only: elsewhere no client
  ## reads an endpoint through overflow ids, and this refuses.
  result = EndpointAttestResult(descriptor: -1)
  when defined(linux):
    template refuse(why: string) =
      return EndpointAttestResult(descriptor: -1, refusal: why)
    if endpoint.kind != endpointUnixSocket:
      refuse("runquota endpoint " & endpoint.path &
        ": only a Unix-socket endpoint can be attested")
    let path = endpoint.path
    if not path.startsWith('/') or '\0' in path:
      refuse("runquota endpoint " & path.escape &
        ": an attested endpoint must be an absolute path")
    let slash = path.rfind('/')
    let name = path[slash + 1 .. ^1]
    if name.len == 0 or name == "." or name == "..":
      refuse("runquota endpoint " & path &
        ": the path does not end in a socket name")
    let directory = if slash == 0: "/" else: path[0 ..< slash]
    if policy.scope == rendezvousPrivate:
      # The private policy's own constraints (an explicit path outside the
      # host rendezvous, the fixed owner-only modes), checked as a client
      # checks them.
      let trust = endpointDirectoryTrust(endpoint, policy)
      if trust.reason != trustOk:
        refuse(trust.message)
    let dirFd = posix.open(directory.cstring,
      oPath or oDirectory or oNoFollow or O_CLOEXEC)
    if dirFd < 0:
      let code = errno
      if code == ENOENT or code == ENOTDIR:
        refuse("runquota endpoint directory " & directory &
          ": does not exist")
      if code == ELOOP:
        refuse("runquota endpoint directory " & directory &
          ": is a symbolic link; refusing to use it as a rendezvous path")
      refuse("runquota endpoint directory " & directory &
        ": cannot be inspected (errno " & $code & ")")
    var socketFd = cint(-1)
    try:
      var info: Stat
      if fstat(dirFd, info) != 0:
        refuse("runquota endpoint directory " & directory &
          ": cannot be inspected (errno " & $errno & ")")
      let dirTrust = judgePathStat(directory, info, wantDirectory = true,
        requiredMode = policy.directoryMode,
        expectedOwnerUid = policy.ownerUid, label = "endpoint directory",
        expectedGroupGid = policy.groupGid)
      if dirTrust.reason != trustOk:
        refuse(dirTrust.message)
      var socketInfo: Stat
      if fstatatCall(dirFd, name.cstring, socketInfo, atSymlinkNoFollow) != 0:
        let code = errno
        if code == ENOENT:
          refuse("runquota endpoint socket " & path & ": does not exist")
        refuse("runquota endpoint socket " & path &
          ": cannot be inspected (errno " & $code & ")")
      let socketTrust = judgePathStat(path, socketInfo, wantDirectory = false,
        requiredMode = policy.socketMode, expectedOwnerUid = policy.ownerUid,
        label = "endpoint socket", expectedGroupGid = policy.groupGid,
        wantSocket = true)
      if socketTrust.reason != trustOk:
        refuse(socketTrust.message)
      if keepDescriptor:
        # Inheritable on purpose: this is the descriptor the namespace's
        # first process is handed. It names the socket file alone.
        socketFd = openatCall(dirFd, name.cstring, oPath or oNoFollow)
        if socketFd < 0:
          refuse("runquota endpoint socket " & path &
            ": cannot be opened (errno " & $errno & ")")
        if socketFd <= STDERR_FILENO:
          # A caller that closed a standard stream gave the socket its
          # number. The descriptor handed on is always 3 or more, so a
          # client never reads a standard stream as the socket: move it
          # (`F_DUPFD` leaves close-on-exec clear on the copy) and close the
          # low one.
          let moved = fcntl(socketFd, F_DUPFD, cint(3))
          discard posix.close(socketFd)
          socketFd = moved
          if socketFd < 0:
            refuse("runquota endpoint socket " & path &
              ": cannot be moved above the standard streams (errno " &
              $errno & ")")
        var opened: Stat
        if fstat(socketFd, opened) != 0 or not S_ISSOCK(opened.st_mode) or
            opened.st_dev != socketInfo.st_dev or
            opened.st_ino != socketInfo.st_ino:
          discard posix.close(socketFd)
          socketFd = -1
          refuse("runquota endpoint socket " & path &
            ": changed while it was being attested")
      result = EndpointAttestResult(ok: true, descriptor: int(socketFd),
        value: renderAttestation(EndpointAttestation(hasFd: keepDescriptor,
          fd: int(socketFd), path: path, device: uint64(socketInfo.st_dev),
          inode: uint64(socketInfo.st_ino))))
    finally:
      discard posix.close(dirFd)
  else:
    discard (endpoint, policy, keepDescriptor)
    result.refusal = "runquota endpoint attest: attesting an endpoint is " &
      "Linux-only; only a Linux user namespace reads the endpoint's owner " &
      "as an overflow id"

when defined(posix):
  proc requireFitsSunPath(path: string) =
    ## Raises `EndpointPathTooLongError` when `path` cannot be put in a
    ## `sockaddr_un`. Checked before either connect below: `std/net`'s
    ## `connectUnix` raises a bare `ValueError` for it, and the bounded
    ## connect used to raise an `OSError` with no code, both of which a
    ## caller read as "nobody answered" and retried.
    var address: Sockaddr_un
    if path.len >= sizeof(address.sun_path):
      var error = newException(EndpointPathTooLongError,
        "socket path too long: " & path & " is " & $path.len &
        " bytes; a Unix socket path must be shorter than " &
        $sizeof(address.sun_path) & " bytes on this platform")
      error.errorCode = int32(ENAMETOOLONG)
      raise error

  proc connectUnixWithin(socket: Socket; path: string; budgetMillis: int64) =
    ## `connectUnix`, but giving up after `budgetMillis` with
    ## `EndpointBusyError` when the listener does not take the connection.
    ## A blocking `connect(2)` to a Unix socket whose listen backlog is full
    ## waits, on Linux, until the listener accepts, with no limit. So the
    ## socket is put in non-blocking mode for the connect: Linux then answers
    ## a full backlog with `EAGAIN` at once and the connect is retried until
    ## the budget runs out; a platform that answers `EINPROGRESS` is polled
    ## for completion. Every other failure (`ENOENT`, `ECONNREFUSED`, ...)
    ## raises as `connectUnix` would. The socket is blocking again on return.
    ## (macOS answers a full backlog with `ECONNREFUSED`, the same answer a
    ## dead daemon's socket gives, so there it raises as "refused".)
    requireFitsSunPath(path)
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    for i, c in path:
      address.sun_path[i] = c
    let fd = socket.getFd()
    socket.getFd().setBlocking(false)
    defer: socket.getFd().setBlocking(true)
    let deadline = getMonoTime() +
      initDuration(milliseconds = max(budgetMillis, 0'i64))
    while true:
      if posix.connect(SocketHandle(fd), cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) == 0:
        return
      let err = osLastError()
      let remaining = inMilliseconds(deadline - getMonoTime())
      if err.int32 == EAGAIN or err.int32 == EWOULDBLOCK:
        # Linux: the backlog is full. Nothing to wait on; ask again shortly.
        if remaining <= 0:
          raise newException(EndpointBusyError, "runquota socket " & path &
            " did not take the connection within " & $budgetMillis &
            " ms: its listen backlog stayed full")
        sleep(int(min(remaining, 10'i64)))
        continue
      if err.int32 == EINPROGRESS:
        var ready = [TPollfd(fd: cint(fd), events: POLLOUT)]
        var polled: cint
        while true:
          # A signal ends `poll` early with EINTR; that is no answer about
          # the listener, so wait again for what is left. The timeout is
          # clamped to what `poll` takes.
          let left = clamp(inMilliseconds(deadline - getMonoTime()), 0'i64,
            int64(high(cint)))
          polled = poll(addr ready[0], Tnfds(1), cint(left))
          if polled >= 0 or osLastError().int32 != EINTR:
            break
        if polled < 0:
          raiseOSError(osLastError(), "poll on " & path)
        if polled == 0:
          raise newException(EndpointBusyError, "runquota socket " & path &
            " did not take the connection within " & $budgetMillis & " ms")
        var soError: cint = 0
        var soLen = SockLen(sizeof(soError))
        if getsockopt(SocketHandle(fd), SOL_SOCKET, SO_ERROR,
            addr soError, addr soLen) != 0:
          raiseOSError(osLastError(), "getsockopt on " & path)
        if soError != 0:
          raiseOSError(OSErrorCode(soError), "connect to " & path)
        return
      raiseOSError(err, "connect to " & path)

proc connectEndpoint*(endpoint: Endpoint;
                      policy: RendezvousPolicy;
                      busyBudgetMillis: int64): LocalConnection =
  ## Connect, waiting at most `busyBudgetMillis` for a daemon that is there
  ## but busy to take the connection, when it is not negative; then raise
  ## `EndpointBusyError`. Negative keeps each transport's own wait: an
  ## unbounded blocking connect on POSIX, `pipeBusyBudgetMillis` on Windows.
  case endpoint.kind
  of endpointUnixSocket:
    when defined(windows):
      raise newException(OSError, "Unix-socket endpoints are not supported on Windows")
    else:
      # EVERY CLIENT ATTACH, not only every daemon start. `getpeereid` below
      # validates who CONNECTS; this validates the path they connect
      # through, and a client that skipped it would happily hand its
      # requests to a socket another user planted.
      #
      # A REFUSAL FOR THE OWNER OR THE GROUP MAY BE ANSWERED BY AN
      # ATTESTATION (`attestedTargetFor`, Linux only): inside a user
      # namespace that cannot name the daemon's account, the connect then
      # goes through the descriptor of the very socket object the
      # attestation names, and nothing at the path is checked or connected
      # to. Any other outcome refuses exactly as without an attestation.
      let directoryTrust = endpointDirectoryTrust(endpoint, policy)
      var connectPath = endpoint.path
      var attested = AttestedConnection(descriptor: -1)
      var ownedFd = cint(-1)
      # AN ABSENT PATH, WITH A DESCRIPTOR ATTESTED, is served through the
      # descriptor too: in that form the path is never resolved, so a
      # sandbox that exposes no socket path still reaches the daemon.
      # Without one, an absent path stays what it is today: no daemon.
      when defined(linux):
        let pathAbsent = directoryTrust.reason == trustMissing or
          (directoryTrust.reason == trustOk and
            getEnv(AttestationEnvVar).len > 0 and
            not endpointPathExists(endpoint.path))
      else:
        let pathAbsent = false
      if directoryTrust.reason notin {trustOk, trustMissing} or pathAbsent:
        when defined(linux):
          let target = attestedTargetFor(endpoint, policy, directoryTrust,
            pathAbsent)
          if target.verdict == avAccepted:
            connectPath = target.connectPath
            attested = target.connection
            ownedFd = target.ownedFd
          elif directoryTrust.reason in {trustOk, trustMissing} and
              not recreatedVerdict(target.verdict):
            # Absent and not attested by descriptor: connect as today, and
            # let the connect say there is nothing there.
            discard
          else:
            var error = newException(EndpointTrustError, target.message)
            error.attestation = target.verdict
            error.recreated = recreatedVerdict(target.verdict)
            error.unmappedIdentity =
              refusedForUnmappedIdentity(directoryTrust)
            raise error
        else:
          raise newException(EndpointTrustError, directoryTrust.message)
      defer:
        when defined(posix):
          if ownedFd >= 0:
            discard posix.close(ownedFd)
      when defined(posix):
        if policy.scope == rendezvousPrivate and not attested.used:
          let trust = withoutUnmappedOwnerMatch(inspectPath(endpoint.path,
            wantDirectory = false, wantSocket = true,
            requiredMode = policy.socketMode,
            expectedOwnerUid = policy.ownerUid, label = "private socket"),
            policy, "private socket")
          if trust.reason notin {trustOk, trustMissing}:
            raise newException(EndpointTrustError, trust.message)
      var socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
      # A session holds this socket open across `runWithLease`, i.e. across the
      # fork+exec of the leased command. Close-on-exec keeps the daemon
      # connection out of the child, where a reproducibility monitor would read
      # it as opaque external input. `std/net` offers no way to pass
      # SOCK_CLOEXEC to `socket(2)`, so this is the earliest point available.
      setCloseOnExec(cint(socket.getFd()))
      when defined(posix):
        try:
          requireFitsSunPath(connectPath)
        except EndpointPathTooLongError:
          socket.close()
          raise
        if busyBudgetMillis >= 0:
          try:
            socket.connectUnixWithin(connectPath, busyBudgetMillis)
          except CatchableError:
            socket.close()
            raise
        else:
          socket.connectUnix(connectPath)
      else:
        socket.connectUnix(connectPath)
      return LocalConnection(kind: endpointUnixSocket, socket: socket,
          endpoint: endpoint, attested: attested)
  of endpointNamedPipe:
    requireFitsPipeName(endpoint.path)
    when defined(windows):
      # Windows: open the pipe with read+write access. ERROR_PIPE_BUSY means
      # the daemon IS there and another client took the one instance it had
      # waiting; the next appears once the accept loop has handed that one
      # off. Wait for it, up to `pipeBusyBudgetMillis`.
      #
      # A BUSY PIPE IS NOT AN ABSENT DAEMON. This loop used to give up after
      # five tries of the pipe's default wait (50 ms), so a client arriving
      # while others were connecting -- a build's actions starting together,
      # or a test polling the daemon -- failed to connect to a daemon that
      # was serving, and `runquota acquire` then ran its command standalone,
      # with no lease and no word said: reproduced on Windows CI, where the
      # killed-owner e2e saw the CLI's child running and no session.
      #
      # SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION: without it a named
      # pipe server gets SECURITY_IMPERSONATION by default and can act as
      # this client; with it, a server this client goes on to refuse (the
      # owner check below) can only ever learn who connected, never
      # impersonate it.
      let wide = newWideCString(endpoint.path)
      var handle: WinHandle = INVALID_HANDLE_VALUE
      let budget =
        if busyBudgetMillis >= 0: busyBudgetMillis
        else: pipeBusyBudgetMillis
      let deadline = getMonoTime() + initDuration(milliseconds = budget)
      while true:
        handle = createFileW(
          wide,
          GENERIC_READ_W or GENERIC_WRITE_W,
          0'i32,
          nil,
          OPEN_EXISTING_W,
          SECURITY_SQOS_PRESENT_W or SECURITY_IDENTIFICATION_W,
          0
        )
        if handle != INVALID_HANDLE_VALUE:
          break
        let err = osLastError().int32
        if err != 231'i32: # Windows: ERROR_PIPE_BUSY
          raiseLastWinError("CreateFileW failed for " & endpoint.path)
        let remaining = inMilliseconds(deadline - getMonoTime())
        if remaining <= 0:
          # The pipe exists, so a daemon is serving it: busy, not absent.
          raise newException(EndpointBusyError, "could not open named pipe " &
            endpoint.path & ": every instance stayed busy for " &
            $budget & " ms")
        # Returns as soon as an instance is free (or at once if the pipe
        # has gone, which the next CreateFileW then reports).
        discard waitNamedPipeW(wide, int32(min(remaining, 250'i64)))
      requireTrustedPipeOwner(handle, endpoint.path)
      LocalConnection(kind: endpointNamedPipe, pipeHandle: int(handle),
          endpoint: endpoint)
    else:
      raise newException(OSError, "named-pipe endpoints are only supported on Windows")
  else:
    raise newException(OSError, "unsupported RunQuota endpoint")

proc connectEndpoint*(endpoint: Endpoint;
                      policy: RendezvousPolicy): LocalConnection =
  connectEndpoint(endpoint, policy, busyBudgetMillis = -1)

proc connectEndpoint*(endpoint: Endpoint): LocalConnection =
  ## Preserve the one-argument procedure type for callback consumers.
  connectEndpoint(endpoint, rendezvousPolicy())

proc connectDefault*(): LocalConnection =
  connectEndpoint(defaultEndpoint())

when defined(posix):
  const
    staleProbeAttempts =
      when defined(linux): 1
      else: 5
      ## How many refused connects make a socket STALE. One on Linux, where
      ## a non-blocking `connect(2)` to a live listener whose backlog is full
      ## answers `EAGAIN`, so `ECONNREFUSED` means nobody is listening. More
      ## elsewhere: on macOS a full backlog answers `ECONNREFUSED` too, so a
      ## single refusal could be a busy live daemon. Repeated
      ## refusals across `staleProbeIntervalMillis` narrow that to a daemon
      ## whose backlog stayed full the whole time; they cannot close it.
    staleProbeIntervalMillis = 100

  proc fileKindText(mode: Mode): string =
    if S_ISREG(mode): "a regular file"
    elif S_ISLNK(mode): "a symbolic link"
    elif S_ISDIR(mode): "a directory"
    elif S_ISFIFO(mode): "a FIFO"
    else: "a file of another type"

  proc probeUnixListener(path: string): cint =
    ## One NON-BLOCKING `connect(2)` to the socket at `path`; 0 when it was
    ## accepted (or queued), the errno otherwise. Non-blocking because a
    ## blocking connect to a live listener with a full backlog waits on
    ## Linux, and a daemon start must not hang on another daemon's load.
    ## The connection is closed at once, before any frame: the daemon that
    ## owns it sees a client that left without a `Hello`.
    var address: Sockaddr_un
    if path.len >= sizeof(address.sun_path):
      return ENAMETOOLONG
    address.sun_family = TSa_Family(AF_UNIX)
    for i, ch in path: address.sun_path[i] = ch
    let fd = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    if fd == SocketHandle(-1):
      return errno
    defer: discard posix.close(fd)
    setCloseOnExec(cint(fd))
    let flags = fcntl(cint(fd), F_GETFL)
    if flags < 0 or fcntl(cint(fd), F_SETFL, flags or O_NONBLOCK) < 0:
      return errno
    if connect(fd, cast[ptr SockAddr](addr address),
        SockLen(sizeof(address))) == 0:
      return 0
    errno

  proc clearStaleSharedEndpoint(path: string; declaredOwner = -1'i64) =
    ## THE HOST (non-private) ENDPOINT IS CLEARED ONLY OF A STALE SOCKET.
    ## A daemon killed with `SIGKILL` -- systemd does that to one that
    ## overruns its stop timeout -- never unlinks its socket, and until this
    ## existed every restart then died in `bind(2)` with `EADDRINUSE`: the
    ## old code cleared the path with `fileExists`, which is false for a
    ## socket, so the one leftover that really occurs was never removed.
    ##
    ## WHY A CONNECT AND NOT A LOCK. The private scope takes a lifetime lock
    ## (`runquota_daemon.takeLifetimeLock`); the host endpoint deliberately
    ## has none -- a service manager decides who serves it -- so the socket
    ## itself is asked. Accepted: a daemon is serving, and this one is
    ## REFUSED rather than allowed to unlink a live daemon's endpoint out
    ## from under it. Refused: nobody listens, and the socket is debris.
    ##
    ## ANYTHING ELSE AT THE PATH IS REFUSED AND NEVER REMOVED -- a regular
    ## file, a symbolic link, a directory, a socket another uid owns, or one
    ## the probe could not reach for any other reason (its errno is named).
    ## The same rule the per-user launcher follows for its stale socket when
    ## it decides whether to adopt a daemon or start one: what the daemon did
    ## not create is evidence, not debris.
    ##
    ## THE CALLER HOLDS THE START LOCK (`bindEndpoint`), and the probe is
    ## only sound under it. A daemon that has bound but not yet listened
    ## answers `ECONNREFUSED` exactly as a stale socket does; without the
    ## lock a second daemon probing in that window would unlink the first
    ## one's socket and bind its own, leaving the first listening on an
    ## inode no client can reach. Under the lock every socket probed here
    ## either belongs to a daemon that finished `listen` before releasing
    ## it (accepted: refused as live) or to one that is gone (stale).
    ##
    ## Raises `EndpointTrustError` for every refusal, which `serve` turns
    ## into `endpointRefusedExitCode` with the message on stdout.
    var found: Stat
    if lstat(path.cstring, found) != 0:
      let code = errno
      if code == ENOENT:
        return
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " cannot be inspected (" & $strerror(code) & "); refusing to bind it")
    if not S_ISSOCK(found.st_mode):
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " exists and is not a socket (it is " & fileKindText(found.st_mode) &
        "); refusing to bind over it, and leaving it in place")
    # `declaredOwner`: a CLASS socket the host file gives to another owner
    # (`socket-owner`, which only a root daemon can apply) is this daemon's
    # own leftover when it is owned by that uid, and is probed like one.
    if found.st_uid != geteuid() and
        (declaredOwner < 0 or int64(found.st_uid) != declaredOwner):
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " is a socket owned by uid " & $found.st_uid & ", not by this " &
        "daemon's uid " & $geteuid() &
        (if declaredOwner >= 0: " or the declared owner uid " &
          $declaredOwner else: "") & "; refusing to remove it")
    var attempt = 0
    while true:
      let code = probeUnixListener(path)
      if code == ENOENT:
        # Gone between the `lstat` and the probe: nothing left to clear.
        return
      if code == ECONNREFUSED:
        inc attempt
        if attempt >= staleProbeAttempts:
          break
        sleep(staleProbeIntervalMillis)
        continue
      if code == 0 or code == EAGAIN or code == EWOULDBLOCK or
          code == EINPROGRESS:
        raise newException(EndpointTrustError, "RunQuota endpoint " & path &
          " is live: another runquotad is serving it (a connect to it was " &
          "accepted); refusing to start a second daemon on it")
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " exists and could not be probed (" & $strerror(code) &
        "); refusing to remove it")
    # STALE. Unlinked only while the path still names the inode that was
    # probed. Another DAEMON cannot have bound there meanwhile -- the
    # caller holds the endpoint's start lock (`bindEndpoint`), and every
    # host-scope bind takes it -- so this guards against anything else that
    # writes the directory, such as an operator replacing the file by hand.
    var again: Stat
    if lstat(path.cstring, again) != 0:
      if errno == ENOENT:
        return
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " cannot be inspected (" & $strerror(errno) & "); refusing to bind it")
    if again.st_dev != found.st_dev or again.st_ino != found.st_ino:
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " was replaced while its stale socket was being probed; refusing " &
        "to remove the replacement")
    if posix.unlink(path.cstring) != 0 and errno != ENOENT:
      raise newException(EndpointTrustError, "RunQuota endpoint " & path &
        " is a stale socket that could not be removed (" &
        $strerror(errno) & ")")

proc bindEndpoint*(endpoint: Endpoint;
                   policy: RendezvousPolicy): LocalListener =
  case endpoint.kind
  of endpointUnixSocket:
    when defined(windows):
      raise newException(OSError, "Unix-socket endpoints are not supported on Windows")
    else:
      ensureEndpointDir(endpoint, policy)
      # THE HOST ENDPOINT'S START LOCK (`<socket>.start`), held from the
      # stale-socket probe until the listener is listening and its inode is
      # recorded, and released on every path out, refusals included. It is
      # what makes the probe sound: see `clearStaleSharedEndpoint`. Blocking,
      # because the holder is another daemon that releases it within one
      # bind. Never for the private scope: there the LAUNCHER holds this
      # same lock while it starts the daemon, so a private daemon that took it would wait for its own
      # launcher forever; its lifetime lock and its refusal of any existing
      # endpoint already serialise it.
      var startLock = cint(-1)
      when defined(posix):
        if policy.scope != rendezvousPrivate:
          try:
            startLock = acquireStartLock(endpoint.path)
          except EndpointTrustError:
            raise
          except OSError as error:
            # A lock that cannot be opened or taken is a refusal to start,
            # not an unhandled exception: `serve` reports only
            # `EndpointTrustError` as one.
            raise newException(EndpointTrustError, "RunQuota endpoint " &
              endpoint.path & ": " & error.msg & "; refusing to bind it")
      try:
        when defined(posix):
          if policy.scope == rendezvousPrivate:
            var existing: Stat
            if lstat(endpoint.path.cstring, existing) == 0:
              raise newException(EndpointTrustError,
                "private RunQuota endpoint already exists: " & endpoint.path)
            if errno != ENOENT:
              raiseOSError(osLastError())
          else:
            clearStaleSharedEndpoint(endpoint.path)
        var socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
        setCloseOnExec(cint(socket.getFd()))
        var listening = false
        try:
          try:
            socket.bindUnix(endpoint.path)
          except OSError as error:
            when defined(posix):
              # Under the start lock no other host-scope daemon can have
              # bound the path since the probe; a private one, or a daemon
              # of a build that predates the lock, still can. Either way it
              # is a refusal, not an unhandled exception.
              if error.errorCode == EADDRINUSE:
                raise newException(EndpointTrustError, "RunQuota endpoint " &
                  endpoint.path & " was bound by another daemon while this " &
                  "one was starting; refusing to start a second daemon on it")
            raise
          # 0660, group `runquota`: a member may connect, a non-member is
          # refused by the filesystem rather than by anything this process
          # runs.
          applySocketMode(endpoint.path, policy)
          socket.listen()
          listening = true
        finally:
          if not listening:
            socket.close()
        # THE INODE THIS LISTENER CREATED, which `close` compares before it
        # unlinks. By `lstat` of the path and not `fstat` of the descriptor:
        # `fstat` on a socket describes the socket object, not the
        # filesystem entry `bind` created, so its dev/inode never match what
        # `lstat` reports at the path. The path is read while the start lock
        # is still held, so (for the host scope) no other daemon can have
        # replaced it since this one bound it; a private endpoint's path is
        # guarded by its lifetime lock the same way.
        var bound: Stat
        var device, inode: uint64
        if lstat(endpoint.path.cstring, bound) == 0 and S_ISSOCK(bound.st_mode):
          device = uint64(bound.st_dev)
          inode = uint64(bound.st_ino)
        result = LocalListener(kind: endpointUnixSocket, socket: socket,
          endpoint: endpoint, boundDevice: device, boundInode: inode)
      finally:
        when defined(posix):
          releaseEndpointLock(startLock)
  of endpointNamedPipe:
    when defined(windows):
      # Windows: pre-create the first pipe instance so the listener has an
      # instance ready for the very first accept call.
      let handle = createServerPipe(endpoint.path, first = true)
      result = LocalListener(
        kind: endpointNamedPipe,
        pendingPipeHandle: int(handle),
        endpoint: endpoint
      )
    else:
      raise newException(OSError, "named-pipe endpoints are only supported on Windows")
  else:
    raise newException(OSError, "unsupported RunQuota endpoint")

proc bindEndpoint*(endpoint: Endpoint): LocalListener =
  ## Preserve the one-argument procedure type for callback consumers.
  bindEndpoint(endpoint, rendezvousPolicy())

when defined(posix):
  proc adoptListeningSocket*(fd: cint; endpoint: Endpoint): LocalListener =
    ## A listener over a socket SOMEBODY ELSE BOUND -- systemd socket
    ## activation hands one over on descriptor 3
    ## ([`sd_listen_fds(3)`](https://www.freedesktop.org/software/systemd/man/latest/sd_listen_fds.html)).
    ## Raises ``EndpointTrustError`` unless ``fd`` is a LISTENING ``AF_UNIX``
    ## STREAM socket bound at exactly ``endpoint.path``: a daemon serving a
    ## socket its clients do not look for is serving nobody, silently.
    ##
    ## The descriptor is marked close-on-exec, so nothing the daemon starts
    ## inherits the listener. ``boundInode`` is left 0, so ``close`` never
    ## unlinks the path: the socket belongs to whoever bound it (systemd),
    ## and removing it would leave the unit listening on a name nobody can
    ## reach.
    if endpoint.kind != endpointUnixSocket or endpoint.path.len == 0:
      raise newException(EndpointTrustError,
        "a handed-over listening socket needs a Unix-socket endpoint to " &
          "compare it with")
    let label = "the listening socket handed over on descriptor " & $fd
    var info: Stat
    if fstat(fd, info) != 0:
      raise newException(EndpointTrustError, label & " cannot be inspected (" &
        $strerror(errno) & ")")
    if not S_ISSOCK(info.st_mode):
      raise newException(EndpointTrustError, label & " is not a socket")
    var value: cint = 0
    var size = SockLen(sizeof(value))
    if getsockopt(SocketHandle(fd), SOL_SOCKET, SO_TYPE, addr value,
        addr size) != 0 or value != SOCK_STREAM:
      raise newException(EndpointTrustError, label & " is not a stream socket")
    value = 0
    size = SockLen(sizeof(value))
    if getsockopt(SocketHandle(fd), SOL_SOCKET, SO_ACCEPTCONN, addr value,
        addr size) != 0:
      # Darwin has the SO_ACCEPTCONN flag but does not implement it as a
      # readable option: getsockopt answers ENOPROTOOPT ("Protocol not
      # available") for every AF_UNIX socket, listening or not (measured
      # on Darwin 25.5.0, a macOS workstation). Without a way to ask that leaves the state
      # unchanged, listen(2) is the test, and it is deliberately more
      # lenient than the Linux path:
      #   * already listening: listen(2) succeeds and only resets the
      #     backlog to SOMAXCONN (the kernel clamps a larger value the
      #     manager configured to kern.ipc.somaxconn anyway);
      #   * bound but NOT yet listening: listen(2) succeeds, so the
      #     daemon starts listening where Linux would refuse the
      #     descriptor. sd_listen_fds(3) only ever hands over listening
      #     sockets, so this arises from a misconfigured manager, not
      #     from a conforming one;
      #   * unbound, connected or datagram: listen(2) fails (EINVAL or
      #     EOPNOTSUPP) and the descriptor is refused as before.
      # The address check below still rejects an unbound or misplaced one.
      if errno != ENOPROTOOPT or
          posix.listen(SocketHandle(fd), cint(SOMAXCONN)) != 0:
        raise newException(EndpointTrustError, label & " is not listening")
    elif value == 0:
      raise newException(EndpointTrustError, label & " is not listening")
    var address: Sockaddr_un
    var addressSize = SockLen(sizeof(address))
    zeroMem(addr address, sizeof(address))
    if getsockname(SocketHandle(fd), cast[ptr SockAddr](addr address),
        addr addressSize) != 0:
      raise newException(EndpointTrustError, label &
        " has no readable address (" & $strerror(errno) & ")")
    if cint(address.sun_family) != AF_UNIX:
      raise newException(EndpointTrustError, label & " is not an AF_UNIX socket")
    # `sun_path` is NUL-terminated for a pathname socket, and an abstract
    # socket (Linux) starts with a NUL byte and so reads as "", which never
    # equals a configured path.
    var bound = ""
    for ch in address.sun_path:
      if ch == '\0': break
      bound.add(ch)
    if bound != endpoint.path:
      raise newException(EndpointTrustError, label & " is bound at " &
        (if bound.len > 0: bound else: "no filesystem path") &
        ", not at the configured endpoint " & endpoint.path &
        "; its clients would be looking somewhere else")
    setCloseOnExec(fd)
    LocalListener(kind: endpointUnixSocket,
      socket: newSocket(SocketHandle(fd), AF_UNIX, SOCK_STREAM, IPPROTO_NONE),
      endpoint: endpoint, boundDevice: 0, boundInode: 0)

when defined(posix):
  proc renameCall(oldPath, newPath: cstring): cint {.importc: "rename",
    header: "<stdio.h>".}
    ## `rename(2)`; `std/posix` does not export it.

  type
    ClassSocketAccess* = object
      ## The owner, group and mode a class socket is given (the host file's
      ## `socket-owner`, `socket-group`, `socket-mode`, resolved).
      ownerUid*: int64
        ## -1: whoever created it (the daemon's effective uid).
      groupGid*: int64
        ## -1: whatever group it was created with (the daemon's).
      mode*: int
        ## `0o600`, `0o660` or `0o666`.

    ClassSocketState* = object
      ## What a class socket is, read with `lstat` at its path.
      found*: bool
      isSocket*: bool
      ownerUid*: int64
      groupGid*: int64
      mode*: int

  proc inspectClassSocket*(path: string): ClassSocketState =
    ## `lstat` of `path`: whether it exists, is a socket (not a symbolic
    ## link), and its owner, group and permission bits.
    var info: Stat
    if lstat(path.cstring, info) != 0:
      return ClassSocketState(found: false, ownerUid: -1, groupGid: -1,
        mode: -1)
    ClassSocketState(found: true, isSocket: S_ISSOCK(info.st_mode),
      ownerUid: int64(info.st_uid), groupGid: int64(info.st_gid),
      mode: int(info.st_mode) and 0o7777)

  proc classSocketAccessProblem*(access: ClassSocketAccess): string =
    ## Why THIS PROCESS cannot give a socket `access`, or "". A process that
    ## is not root may not give a file away (`chown(2)` of the owner), and
    ## may change its group only to a group it is in -- its effective gid or
    ## one of its supplementary groups (`getgroups(2)`), which is the
    ## kernel's own test.
    const maxId = 4294967294'i64
      ## `(uid_t)-1` (4294967295) means "leave unchanged" to `chown(2)`.
    for (id, what) in [(access.ownerUid, "owner uid"), (access.groupGid,
        "group gid")]:
      if id > maxId:
        return "the " & what & " " & $id & " is out of range (at most " &
          $maxId & ")"
    let euid = int64(geteuid())
    if euid == 0:
      return ""
    if access.ownerUid >= 0 and access.ownerUid != euid:
      return "the daemon's account (uid " & $euid & ") cannot make uid " &
        $access.ownerUid & " the socket's owner; only root can give a " &
        "file away"
    if access.groupGid >= 0 and access.groupGid != int64(getegid()):
      var groups: array[0 .. 255, Gid]
      let count = getgroups(cint(groups.len), addr groups)
      var member = false
      for i in 0 ..< max(count, 0):
        if int64(groups[i]) == access.groupGid:
          member = true
      if not member:
        var name = ""
        let entry = getgrgid(Gid(access.groupGid))
        if entry != nil: name = $entry.gr_name
        return "the daemon's account (uid " & $euid & ") is not in group " &
          (if name.len > 0: "`" & name & "` (gid " & $access.groupGid & ")"
            else: "gid " & $access.groupGid) &
          ", so it cannot give the socket that group"
    ""

  proc applyAccessAt(path: string; access: ClassSocketAccess): string =
    ## chown and chmod `path` to `access`; the error, or "".
    if access.ownerUid >= 0 or access.groupGid >= 0:
      if posix.chown(path.cstring,
          (if access.ownerUid >= 0: Uid(access.ownerUid) else: cast[Uid](
              -1'i32)),
          (if access.groupGid >= 0: Gid(access.groupGid) else: cast[Gid](
              -1'i32))) != 0:
        return "chown " & path & ": " & $strerror(errno)
    if posix.chmod(path.cstring, Mode(access.mode)) != 0:
      return "chmod " & path & ": " & $strerror(errno)
    ""

  var classSocketStagingCounter = 0
    ## Distinguishes this process's staging directories; touched only by
    ## the thread that binds class sockets, which holds the class-socket
    ## registry's lock.

  proc bindClassSocket*(endpoint: Endpoint; access: ClassSocketAccess;
                        policy: RendezvousPolicy): LocalListener =
    ## A listening class socket at `endpoint.path` with exactly `access`,
    ## NEVER WIDER THAN `access` AT ANY MOMENT ANOTHER PROCESS COULD SEE IT.
    ##
    ## WHY NOT BIND IN PLACE. `bind(2)` creates the socket with the
    ## process's umask applied to 0777, and its group is the creator's; a
    ## `chown` and `chmod` afterwards leave a window in which a polling
    ## reader sees a wider mode, or the default group, at the class's path.
    ## The umask cannot be narrowed instead: it is per process, and the
    ## daemon's other threads create files (the published table, the
    ## observation store) while a reload runs. So the socket is BOUND IN A
    ## PRIVATE `0700` STAGING DIRECTORY inside the rendezvous directory,
    ## given its owner, group and mode there, put in the listening state,
    ## and only then `rename(2)`d onto the class's path: the path names
    ## nothing until it names the finished socket. Nothing else can create
    ## files in the rendezvous directory (it is the daemon's, or the user's
    ## own), so nothing can intervene at the rename.
    ##
    ## A PATH ALREADY OCCUPIED is treated as the shared endpoint's is: a
    ## stale socket of this daemon's uid nobody accepts on is replaced, and
    ## anything else -- a live daemon's socket, a regular file, a symbolic
    ## link, another uid's socket -- refuses (`EndpointTrustError`). A host
    ## scope bind holds the path's start lock (`<path>.start`) meanwhile, as
    ## `bindEndpoint` does; the private scope's lifetime lock already
    ## serialises its daemons.
    ##
    ## Raises `EndpointTrustError` for every refusal.
    if endpoint.kind != endpointUnixSocket or endpoint.path.len == 0:
      raise newException(EndpointTrustError,
        "a class socket needs a Unix-socket path")
    let lengthProblem = classEndpointProblem(endpoint.path, endpointUnixSocket)
    if lengthProblem.len > 0:
      raise newException(ClassEndpointError, lengthProblem)
    let accessProblem = classSocketAccessProblem(access)
    if accessProblem.len > 0:
      raise newException(EndpointTrustError, accessProblem)
    let directory = socketDirectorySpelling(endpoint.path)
    var startLock = cint(-1)
    if policy.scope != rendezvousPrivate:
      try:
        startLock = acquireStartLock(endpoint.path)
      except EndpointTrustError:
        raise
      except OSError as error:
        raise newException(EndpointTrustError, "RunQuota class socket " &
          endpoint.path & ": " & error.msg & "; refusing to bind it")
    var staging = ""
    var staged = ""
    var socket: Socket = nil
    var done = false
    try:
      clearStaleSharedEndpoint(endpoint.path, access.ownerUid)
      # THE STAGING DIRECTORY: short, so the staged path is no longer than
      # the class path itself for any class name of two bytes or more.
      while true:
        inc classSocketStagingCounter
        staging = besideSocket(endpoint.path, ".rq" &
          toHex(classSocketStagingCounter and 0xffff, 4))
        if posix.mkdir(staging.cstring, Mode(0o700)) == 0:
          break
        if errno != EEXIST or classSocketStagingCounter > 0x10000:
          let code = errno
          staging = ""
          raise newException(EndpointTrustError, "RunQuota class socket " &
            endpoint.path & ": cannot create a staging directory in " &
            directory & " (" & $strerror(code) & ")")
      staged = staging & "/s"
      if staged.len >= unixSocketPathLimit:
        raise newException(ClassEndpointError, classEndpointProblem(staged,
          endpointUnixSocket))
      socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
      setCloseOnExec(cint(socket.getFd()))
      socket.bindUnix(staged)
      let applied = applyAccessAt(staged, access)
      if applied.len > 0:
        raise newException(EndpointTrustError, "RunQuota class socket " &
          endpoint.path & ": " & applied)
      socket.listen()
      if renameCall(staged.cstring, endpoint.path.cstring) != 0:
        raise newException(EndpointTrustError, "RunQuota class socket " &
          endpoint.path & ": cannot move it into place (" &
          $strerror(errno) & ")")
      staged = ""
      var bound: Stat
      var device, inode: uint64
      if lstat(endpoint.path.cstring, bound) == 0 and S_ISSOCK(bound.st_mode):
        device = uint64(bound.st_dev)
        inode = uint64(bound.st_ino)
      result = LocalListener(kind: endpointUnixSocket, socket: socket,
        endpoint: endpoint, boundDevice: device, boundInode: inode)
      done = true
    finally:
      if staged.len > 0:
        discard posix.unlink(staged.cstring)
      if staging.len > 0:
        discard posix.rmdir(staging.cstring)
      if not done and socket != nil:
        socket.close()
      releaseEndpointLock(startLock)

  type
    RawListener* = object
      ## A listening Unix socket held by its descriptor alone, for a daemon
      ## that waits on several listeners from one thread and changes the set
      ## from another (the class sockets, which a reload adds and drops).
      ## Plain data, so it can sit in a registry shared between threads
      ## without a reference type in it.
      fd*: cint
      path*: string
      boundDevice*: uint64
      boundInode*: uint64
        ## The inode this process created at `path`, 0 for a socket it did
        ## not create (systemd's) or one already unlinked: only that inode
        ## is ever unlinked.

  proc rawListener*(listener: LocalListener): RawListener =
    ## The descriptor and identity of a bound or adopted Unix listener. The
    ## caller takes over the descriptor and must not also `close` the
    ## `LocalListener` (its `Socket` holds no destructor that closes it).
    RawListener(fd: cint(listener.socket.getFd()),
      path: listener.endpoint.path, boundDevice: listener.boundDevice,
      boundInode: listener.boundInode)

  proc acceptRaw*(listener: RawListener): AcceptedConnection =
    ## `acceptNativeConnection` for a `RawListener`.
    let accepted = nativesockets.accept(SocketHandle(listener.fd))
    if accepted[0] == osInvalidSocket:
      raiseOSError(osLastError())
    setCloseOnExec(cint(accepted[0]))
    AcceptedConnection(kind: endpointUnixSocket, handle: accepted[0])

  proc unlinkRawListener*(listener: var RawListener) =
    ## Remove the socket's name, if it still names the inode this process
    ## created, and keep listening: a client can no longer connect, and the
    ## descriptor stays valid for whoever waits on it until `closeRawListener`.
    if listener.path.len > 0 and listener.boundInode != 0:
      var current: Stat
      if lstat(listener.path.cstring, current) == 0 and
          S_ISSOCK(current.st_mode) and
          uint64(current.st_dev) == listener.boundDevice and
          uint64(current.st_ino) == listener.boundInode:
        discard posix.unlink(listener.path.cstring)
    listener.boundInode = 0

  proc closeRawListener*(listener: var RawListener) =
    ## `close` for a `RawListener`: unlinked first (only its own inode), then
    ## closed, in that order for the reason `close` gives.
    listener.unlinkRawListener()
    if listener.fd >= 0:
      discard posix.close(listener.fd)
      listener.fd = -1

  proc reapplyClassSocket*(path: string; before, after: ClassSocketAccess):
      string =
    ## Change a live class socket from `before` to `after` without it ever
    ## being wider than either: first the mode both allow (less the group
    ## bits when the group changes, less the owner bits when the owner
    ## does), then the owner and group, then `after`'s mode. The error, or
    ## "". A connection already accepted is not touched: permissions are
    ## checked at `connect(2)` only.
    let problem = classSocketAccessProblem(after)
    if problem.len > 0:
      return problem
    var narrow = before.mode and after.mode
    if before.groupGid != after.groupGid: narrow = narrow and not 0o070
    if before.ownerUid != after.ownerUid: narrow = narrow and not 0o700
    if posix.chmod(path.cstring, Mode(narrow)) != 0:
      return "chmod " & path & ": " & $strerror(errno)
    applyAccessAt(path, after)

proc acceptWaitHandle*(listener: LocalListener): int =
  ## THE DESCRIPTOR A CALLER MAY WAIT ON for "there is a connection to
  ## accept", or -1 when this endpoint kind has none to offer.
  ##
  ## `acceptNativeConnection` PARKS THE CALLING THREAD, and a caller that
  ## must also notice something which is not a connection -- a stop request,
  ## say -- cannot afford to be inside it when that something happens. This
  ## hands out the thing to wait on, so such a caller can wait on it
  ## ALONGSIDE its own wake channel and call `accept` only once the wait has
  ## said a connection is really there.
  ##
  ## WHY THE LISTENER AND NOT THE PATH. A wake that travels through the
  ## filesystem -- open the endpoint by name and let `accept` return the
  ## connection -- stops working the moment the endpoint file is unlinked,
  ## while the listening socket itself goes on working perfectly. The
  ## descriptor is the part of the endpoint that cannot be deleted from
  ## underneath a running daemon, which is why it is what gets waited on.
  ##
  ## -1 IS AN ANSWER AND NOT AN ERROR. A named-pipe listener has no
  ## descriptor whose readability means "a client is waiting":
  ## `ConnectNamedPipe` is itself the wait there. A caller that gets -1 is
  ## expected to fall back to blocking in `accept`, which is what it did
  ## before it asked.
  case listener.kind
  of endpointUnixSocket:
    when defined(windows):
      -1
    else:
      if listener.socket == nil: -1 else: int(cint(listener.socket.getFd()))
  else:
    -1

proc acceptConnection*(listener: var LocalListener): LocalConnection =
  case listener.kind
  of endpointUnixSocket:
    when defined(windows):
      raise newException(OSError, "Unix-socket endpoints are not supported on Windows")
    else:
      var client: owned(Socket)
      listener.socket.accept(client)
      # `accept(2)` never inherits the listener's CLOEXEC flag, so the accepted
      # descriptor has to be marked separately.
      setCloseOnExec(cint(client.getFd()))
      LocalConnection(kind: endpointUnixSocket, socket: client,
          endpoint: listener.endpoint)
  of endpointNamedPipe:
    when defined(windows):
      # Windows: ConnectNamedPipe on the pre-created instance, then pre-create
      # the next instance so the next accept call is ready to go.
      let activeHandle = WinHandle(listener.pendingPipeHandle)
      if not connectClient(activeHandle):
        raiseLastWinError("ConnectNamedPipe failed")
      let nextHandle = createServerPipe(listener.endpoint.path, first = false)
      listener.pendingPipeHandle = int(nextHandle)
      LocalConnection(
        kind: endpointNamedPipe,
        pipeHandle: int(activeHandle),
        endpoint: listener.endpoint
      )
    else:
      raise newException(OSError, "named-pipe endpoints are only supported on Windows")
  else:
    raise newException(OSError, "unsupported RunQuota endpoint")

proc acceptNativeConnection*(listener: var LocalListener): AcceptedConnection =
  case listener.kind
  of endpointUnixSocket:
    when defined(windows):
      raise newException(OSError, "Unix-socket endpoints are not supported on Windows")
    else:
      let accepted = nativesockets.accept(listener.socket.getFd())
      if accepted[0] == osInvalidSocket:
        raiseOSError(osLastError())
      setCloseOnExec(cint(accepted[0]))
      AcceptedConnection(kind: endpointUnixSocket, handle: accepted[0])
  of endpointNamedPipe:
    when defined(windows):
      # Windows: accept by completing ConnectNamedPipe on the parked instance,
      # then pre-create the replacement.
      let activeHandle = WinHandle(listener.pendingPipeHandle)
      if not connectClient(activeHandle):
        raiseLastWinError("ConnectNamedPipe failed")
      let nextHandle = createServerPipe(listener.endpoint.path, first = false)
      listener.pendingPipeHandle = int(nextHandle)
      AcceptedConnection(kind: endpointNamedPipe, pipeHandle: int(activeHandle))
    else:
      raise newException(OSError, "named-pipe endpoints are only supported on Windows")
  else:
    raise newException(OSError, "unsupported RunQuota endpoint")

proc localConnection*(accepted: AcceptedConnection): LocalConnection =
  case accepted.kind
  of endpointUnixSocket:
    LocalConnection(
      kind: endpointUnixSocket,
      socket: newSocket(accepted.handle, AF_UNIX, SOCK_STREAM, IPPROTO_NONE),
      endpoint: Endpoint(kind: endpointUnixSocket, path: "")
    )
  of endpointNamedPipe:
    when defined(windows):
      LocalConnection(
        kind: endpointNamedPipe,
        pipeHandle: accepted.pipeHandle,
        endpoint: Endpoint(kind: endpointNamedPipe, path: "")
      )
    else:
      raise newException(OSError, "named-pipe endpoints are only supported on Windows")
  else:
    raise newException(OSError, "unsupported accepted connection")

proc close*(accepted: AcceptedConnection) =
  ## Release a just-accepted handle that never became a `LocalConnection`.
  ##
  ## `localConnection` can fail -- `newSocket` sets socket options, and a peer
  ## that has already gone away makes that fail with EINVAL -- which leaves
  ## the accepted descriptor owned by nobody. On a HOST-WIDE daemon that is
  ## not a leak in the ordinary sense: descriptors are the resource an accept
  ## loop needs most, so losing one per aborted connection converts a client
  ## that connects and vanishes into a way to take the machine's lease
  ## authority offline. Never raises, because the only caller is an error
  ## path.
  case accepted.kind
  of endpointUnixSocket:
    if accepted.handle != osInvalidSocket:
      # Close portably. `nativesockets.close` (already imported) issues
      # `closesocket` on Windows and `close(2)` on POSIX. The previous
      # `posix.close` named the `std/posix` module, which is imported only
      # `when defined(posix)`, so on Windows this compiled to
      # "undeclared identifier: 'posix'" -- even though the unix-socket arm is
      # reachable there (AF_UNIX is supported on Windows 10+ and `newSocket(...
      # AF_UNIX ...)` above is unguarded).
      nativesockets.close(accepted.handle)
  of endpointNamedPipe:
    when defined(windows):
      discard closeHandleW(WinHandle(accepted.pipeHandle))
    else:
      discard
  else:
    discard

when defined(windows):
  proc readPeerSidFromHandle(pipe: WinHandle; identity: var PeerIdentity) =
    # The named-pipe peer: the client's pid, that process's token, and the
    # token's user SID. The SID IS the credential, so the identity stays
    # `peerIdentityUnavailable` unless it was read -- a pid alone names a
    # process, not an owner, and an "available" identity with no owner is
    # what recorded every Windows client as uid 0 (root) until the owner id
    # below existed.
    #
    # `userId` is the SID's owner id (`runquota_core/owner_id`): a hash of
    # the SID string in a range no POSIX uid reaches, computed the same way
    # by the client for its Hello, so the Hello check compares two real
    # derivations rather than 0 with 0.
    var clientPid: int32 = 0
    if getNamedPipeClientProcessId(pipe, addr clientPid) == 0:
      return
    identity.processId = uint64(clientPid)
    let (sid, elevated) = processIdUserSidAndElevation(clientPid)
    if sid.len == 0:
      return
    let principal = sidPrincipal(sid)
    identity.kind = peerIdentityProcess
    identity.sid = principal.principal
    identity.userId = uint64(principal.ownerId)
    identity.elevatedAdministrator = elevated

proc peerIdentity*(connection: LocalConnection): PeerIdentity =
  case connection.kind
  of endpointUnixSocket:
    when defined(macosx) or defined(freebsd) or defined(openbsd):
      var uid: Uid
      var gid: Gid
      if getpeereid(connection.socket.getFd(), addr uid, addr gid) == 0:
        return PeerIdentity(
          kind: peerIdentityUser,
          processId: 0'u64,
          userId: uint64(uid),
          groupId: uint64(gid),
          sid: ""
        )
    elif defined(linux):
      var credentials: LinuxPeerCred
      var credentialsLen = SockLen(sizeof(credentials))
      if getsockopt(
        connection.socket.getFd(),
        SOL_SOCKET,
        SoPeerCred,
        addr credentials,
        addr credentialsLen
      ) == 0:
        return PeerIdentity(
          kind: peerIdentityProcess,
          processId: uint64(credentials.pid),
          userId: uint64(credentials.uid),
          groupId: uint64(credentials.gid),
          sid: ""
        )
    PeerIdentity(
      kind: peerIdentityUnavailable,
      processId: 0'u64,
      userId: 0'u64,
      groupId: 0'u64,
      sid: ""
    )
  of endpointNamedPipe:
    when defined(windows):
      result = PeerIdentity(
        kind: peerIdentityUnavailable,
        processId: 0'u64,
        userId: 0'u64,
        groupId: 0'u64,
        sid: ""
      )
      readPeerSidFromHandle(WinHandle(connection.pipeHandle), result)
      return result
    else:
      PeerIdentity(
        kind: peerIdentityUnavailable,
        processId: 0'u64,
        userId: 0'u64,
        groupId: 0'u64,
        sid: ""
      )
  else:
    PeerIdentity(
      kind: peerIdentityUnavailable,
      processId: 0'u64,
      userId: 0'u64,
      groupId: 0'u64,
      sid: ""
    )

proc close*(connection: var LocalConnection) =
  case connection.kind
  of endpointUnixSocket:
    if connection.socket != nil:
      connection.socket.close()
      connection.socket = nil
  of endpointNamedPipe:
    when defined(windows):
      if connection.pipeHandle != 0:
        # Windows: FlushFileBuffers would wait for the client to drain; we
        # only need DisconnectNamedPipe semantics on the server side, but
        # this proc is also called on the client side, where CloseHandle
        # alone is correct. Calling CloseHandle on a disconnected pipe is
        # always safe.
        discard closeHandleW(WinHandle(connection.pipeHandle))
        connection.pipeHandle = 0
    else:
      discard
  else:
    discard

proc close*(listener: var LocalListener) =
  case listener.kind
  of endpointUnixSocket:
    # THE SOCKET INODE IS UNLINKED, which `fileExists` never did: it answers
    # false for a socket, so the path used to outlive every daemon that
    # bound it, and a client dialling it got ECONNREFUSED instead of "no
    # daemon here". (A daemon that never reaches this -- one killed with
    # SIGKILL -- still leaves its socket; the next host-scope `bindEndpoint`
    # probes it and replaces it when nothing accepts, and a private-scope
    # one leaves that to its launcher.) Only while the path still names the
    # inode this listener created: a socket another daemon has bound there
    # since is not ours to remove.
    #
    # UNLINKED WHILE STILL LISTENING, and only then closed. A host-scope
    # `bindEndpoint` takes a socket that refuses a connect for stale and
    # replaces it; this shutdown does not hold the start lock. Were the
    # descriptor closed first, a daemon starting in the gap between the
    # `lstat` below and the `unlink` could probe this socket (refused),
    # replace it and listen, and this `unlink` would then remove that live
    # daemon's socket. While this one still listens, a probe is accepted and
    # the starter refuses, so the path cannot change under the comparison.
    when defined(posix):
      if listener.endpoint.path.len > 0 and listener.boundInode != 0:
        var current: Stat
        if lstat(listener.endpoint.path.cstring, current) == 0 and
            S_ISSOCK(current.st_mode) and
            uint64(current.st_dev) == listener.boundDevice and
            uint64(current.st_ino) == listener.boundInode:
          discard posix.unlink(listener.endpoint.path.cstring)
      listener.boundInode = 0
    if listener.socket != nil:
      listener.socket.close()
      listener.socket = nil
  of endpointNamedPipe:
    when defined(windows):
      if listener.pendingPipeHandle != 0:
        discard closeHandleW(WinHandle(listener.pendingPipeHandle))
        listener.pendingPipeHandle = 0
    else:
      discard
  else:
    discard

proc ioDeadline(timeoutMs: int): MonoTime =
  ## Monotonic deadline for a bounded transport operation. Wall-clock steps
  ## (NTP, manual changes) must neither expire nor extend a handshake, and an
  ## oversized operator timeout such as ``RUNQUOTA_HANDSHAKE_TIMEOUT_MS`` must
  ## saturate (about 146 years) rather than overflow the nanosecond clock.
  const MaxTimeoutMs = high(int64) div 2_000_000
  getMonoTime() + initDuration(milliseconds = min(int64(timeoutMs), MaxTimeoutMs))

proc remainingMs(deadline: MonoTime): int =
  ## Milliseconds left before ``deadline``, rounded up and clamped to what
  ## ``poll`` accepts. Rounded up, so that 0 means the deadline has passed: a
  ## wait that ended up to a millisecond early would leave the caller's own
  ## clock saying that there was still time.
  let left = (deadline - getMonoTime()).inNanoseconds
  if left <= 0: 0
  else: int(min((left - 1) div 1_000_000 + 1, int64(high(cint))))

when defined(windows):
  proc winReadExact(handle: WinHandle; size: int; data: var string;
                    timeoutMs = 0): bool =
    ## ``timeoutMs > 0`` bounds the read by an absolute deadline, as
    ## ``readExactSocket`` does on POSIX -- see there for why the control
    ## handshakes need one. It was accepted and IGNORED here, so on Windows a
    ## daemon that took the connection and then said nothing blocked its
    ## client forever, and a caller asking "is anything left on the wire?"
    ## with a bound never got an answer. The pipe is opened for synchronous
    ## I/O, so the wait is a ``PeekNamedPipe`` poll, and each ``ReadFile`` is
    ## sized to what the peek reported so that it cannot block past the
    ## deadline either.
    data.setLen(size)
    var offset = 0
    let deadline = ioDeadline(timeoutMs)
    while offset < size:
      var got: int32 = 0
      var want = int32(size - offset)
      if timeoutMs > 0:
        var available = 0'i32
        while true:
          if not peekNamedPipe(handle, lpTotalBytesAvail = addr available):
            # Broken or closed: no bytes will ever arrive.
            data.setLen(0)
            return false
          if available > 0:
            break
          if deadline.remainingMs <= 0:
            data.setLen(0)
            return false
          sleep(1)
        want = min(want, available)
      let rc = readFile(handle, addr data[offset], want, addr got, nil)
      if rc == 0:
        let err = osLastError().int32
        if err == ERROR_BROKEN_PIPE:
          data.setLen(0)
          return false
        # Windows: any other I/O error is fatal for this connection.
        data.setLen(0)
        return false
      if got <= 0:
        data.setLen(0)
        return false
      offset += int(got)
    true

  proc winWriteAll(handle: WinHandle; data: string): bool =
    if data.len == 0:
      return true
    var offset = 0
    while offset < data.len:
      var wrote: int32 = 0
      let want = int32(data.len - offset)
      let rc = writeFile(handle, unsafeAddr data[offset], want, addr wrote, nil)
      if rc == 0 or wrote <= 0:
        return false
      offset += int(wrote)
    true

proc readExactSocket(socket: Socket; size: int; data: var string;
                     timeoutMs = 0): bool =
  ## Read exactly ``size`` bytes from ``socket``. When ``timeoutMs > 0`` the
  ## read is bounded by an absolute deadline: a blocking ``recv`` that would
  ## have to hit the kernel is first gated behind a ``poll(POLLIN)`` for the
  ## remaining budget, and the read fails (returns false) if the peer goes
  ## quiet. This is used ONLY for the client connection handshakes (Hello /
  ## RegisterSession / CloseSession): a runquota daemon that accepts the
  ## connection but never returns a complete frame — a wedged, stale, or
  ## protocol-incompatible daemon — would otherwise block the client forever
  ## in ``recv``. (Observed on macOS in the reprobuild dev-env exec suite,
  ## where a healthy-but-silent runquotad left ``repro exec`` wedged for hours
  ## because the handshake had no timeout, so the engine's documented
  ## ``fallbackToRunQuotaBypass`` degradation never engaged.) Long-running
  ## reads — the session grant stream, which may legitimately block waiting
  ## for capacity — pass ``timeoutMs == 0`` and keep the unbounded behaviour.
  ##
  ## CRITICAL: ``Socket`` is buffered (``newSocket`` defaults to
  ## ``buffered = true``). A single kernel ``recv`` for the frame header pulls
  ## the frame BODY into the socket's userspace buffer too, so the body read
  ## must NOT poll the raw fd — ``poll`` reports the kernel socket as having no
  ## data even though the bytes are already buffered in userspace, and the read
  ## would spuriously time out. Gate the poll on ``hasDataBuffered`` so we only
  ## wait on the kernel fd when Nim's userspace buffer is actually empty.
  data.setLen(0)
  var remaining = size
  let deadline = ioDeadline(timeoutMs)
  while remaining > 0:
    when defined(posix):
      if timeoutMs > 0 and not socket.hasDataBuffered():
        let remainingMs = deadline.remainingMs
        if remainingMs <= 0:
          return false
        let fd = socket.getFd()
        var fds = TPollfd(fd: cast[cint](fd), events: POLLIN, revents: 0)
        let rc = poll(addr(fds), Tnfds(1), cint(remainingMs))
        if rc < 0:
          # A poll() error: the handshake cannot make progress, so fail
          # rather than block. EINTR too, on purpose: a stop signal must not
          # wait for the answer or for the rest of the limit.
          return false
        if rc == 0:
          # The deadline check above decides whether the time is up.
          continue
    let part = socket.recv(remaining)
    if part.len == 0:
      return false
    data.add(part)
    remaining -= part.len
  true

when defined(posix):
  proc poisonAfterPartialWrite(socket: Socket) =
    ## A timed-out write that already sent part of a frame leaves the stream
    ## unframeable. Shut both directions down so a reused connection fails
    ## instead of splicing a new frame into the truncated one, and so the peer
    ## reads end of input instead of waiting forever for the missing tail.
    discard posix.shutdown(socket.getFd(), SHUT_RDWR)

type
  FrameWriteOutcome* = enum
    ## How a ``writeFrame`` ended. The cases differ in what is left of the
    ## connection, which is what a caller needs to decide whether it may go
    ## on using it.
    frameWritten
      ## The whole frame was handed to the kernel.
    frameWriteTimedOutUnsent
      ## The bound ran out before ANY byte of the frame was sent: the peer
      ## was not draining the socket. The stream is still at a frame
      ## boundary and the connection is intact; the frame was simply not
      ## sent, and the caller may send it (or another) later. Only a
      ## caller that has nothing to lose by asking again should treat this
      ## as anything but a failure: a peer that stays this slow is silent,
      ## and silence needs a bound of its own.
    frameWriteTimedOutPartial
      ## The bound ran out after part of the frame was sent. The stream can
      ## no longer be framed, so the socket has been shut down in both
      ## directions; discard the connection.
    frameWritePeerClosed
      ## The peer closed the connection during the write.

proc frameWriteTimeoutDiagnostic(outcome: FrameWriteOutcome;
                                 timeoutMs: int): Diagnostic =
  ## Both timeouts keep the historical "RQSP frame write timed out" prefix
  ## (callers and logs match it), name the bound that ran out, and say in
  ## the detail what was left of the connection.
  let message = "RQSP frame write timed out after " & $timeoutMs & " ms"
  case outcome
  of frameWriteTimedOutUnsent:
    diagnostic(diagProtocol, message,
      "nothing was sent; the connection is intact")
  else:
    diagnostic(diagProtocol, message,
      "part of the frame was sent; the connection was shut down")

proc writeFrame*(connection: var LocalConnection; frame: string;
                 frameDiagnostic: var Diagnostic;
                 timeoutMs = 0): FrameWriteOutcome =
  ## Writes one whole frame. Positive timeouts bound the entire POSIX socket
  ## write. Zero retains blocking writes. Windows named-pipe writes remain
  ## synchronous/unbounded. OS failures raise.
  ##
  ## The outcome says what is left of the connection (``FrameWriteOutcome``):
  ## after ``frameWriteTimedOutUnsent`` it may be reused, after any other
  ## failure it must be discarded. A POSIX timeout after a partial frame shuts
  ## the socket down so neither end can reuse the broken stream.
  frameDiagnostic = okDiagnostic()
  case connection.kind
  of endpointUnixSocket:
    # A frame must be delivered or fail. SafeDisconn suppresses EPIPE and can
    # leave std/net.send retrying a closed peer without making progress.
    when defined(posix):
      if timeoutMs > 0:
        when defined(macosx):
          # Writers on a framed stream must be serialized; concurrent reads
          # remain supported. Darwin POLLOUT promises at least SO_SNDLOWAT
          # bytes in both the sender and its connected UNIX peer buffers.
          var sendLowWater: cint
          var optionSize = SockLen(sizeof(sendLowWater))
          if getsockopt(connection.socket.getFd(), SOL_SOCKET, SO_SNDLOWAT,
              addr sendLowWater, addr optionSize) < 0:
            raiseOSError(osLastError())
          if optionSize != SockLen(sizeof(sendLowWater)) or sendLowWater <= 0:
            raise newException(OSError, "Invalid socket send low-water mark")
        let deadline = ioDeadline(timeoutMs)
        var offset = 0
        while offset < frame.len:
          let remainingMs = deadline.remainingMs
          if remainingMs <= 0:
            result =
              if offset > 0: frameWriteTimedOutPartial
              else: frameWriteTimedOutUnsent
            if offset > 0:
              connection.socket.poisonAfterPartialWrite()
            frameDiagnostic = frameWriteTimeoutDiagnostic(result, timeoutMs)
            return
          var fds = TPollfd(fd: cint(connection.socket.getFd()),
              events: POLLOUT)
          let ready = poll(addr fds, Tnfds(1), cint(remainingMs))
          if ready == 0:
            result =
              if offset > 0: frameWriteTimedOutPartial
              else: frameWriteTimedOutUnsent
            if offset > 0:
              connection.socket.poisonAfterPartialWrite()
            frameDiagnostic = frameWriteTimeoutDiagnostic(result, timeoutMs)
            return
          if ready < 0:
            let error = osLastError()
            if error == OSErrorCode(EINTR):
              continue
            raiseOSError(error)
          # Writability promises room for some bytes, not the whole frame.
          # Per-call nonblocking sends avoid changing the socket's read mode.
          # Nim buffers reads only; there is no userspace write buffer to flush.
          var flags = msgDontWait
          when declared(MSG_NOSIGNAL):
            flags = flags or MSG_NOSIGNAL
          var sendSize = frame.len - offset
          when defined(macosx):
            # Avoid Darwin's blocking send-space loop: this non-atomic stream
            # chunk fits the space established by POLLOUT, even for a slowly
            # draining peer. Recheck the absolute deadline before each chunk.
            sendSize = min(sendSize, int(sendLowWater))
          let sent = posix.send(connection.socket.getFd(),
            unsafeAddr frame[offset], sendSize, flags)
          if sent < 0:
            let error = osLastError()
            if error in [OSErrorCode(EINTR), OSErrorCode(EAGAIN),
                         OSErrorCode(EWOULDBLOCK)]:
              continue
            raiseOSError(error)
          if sent == 0:
            frameDiagnostic = diagnostic(diagProtocol, "RQSP connection closed during write")
            return frameWritePeerClosed
          offset += sent
        return frameWritten
    connection.socket.send(frame, flags = {})
  of endpointNamedPipe:
    when defined(windows):
      if not winWriteAll(WinHandle(connection.pipeHandle), frame):
        raiseLastWinError("WriteFile on named pipe failed")
    else:
      raise newException(OSError, "named-pipe send is only supported on Windows")
  else:
    raise newException(OSError, "unsupported RunQuota connection")
  frameWritten

proc sendFrame*(connection: var LocalConnection; frame: string;
                frameDiagnostic: var Diagnostic; timeoutMs = 0): bool =
  ## ``writeFrame`` for callers that only need to know whether the frame was
  ## written: false on any failure, after which the connection should be
  ## discarded. A caller that can go on after a write that timed out with
  ## nothing sent uses ``writeFrame`` instead.
  connection.writeFrame(frame, frameDiagnostic, timeoutMs) == frameWritten

proc sendFrame*(connection: var LocalConnection; frame: string; timeoutMs = 0) =
  ## Convenience form for callers that use exceptions for transport failures.
  var frameDiagnostic: Diagnostic
  if not connection.sendFrame(frame, frameDiagnostic, timeoutMs):
    raise newException(OSError, frameDiagnostic.message)

proc readExact(connection: var LocalConnection; size: int; data: var string;
               timeoutMs = 0): bool =
  case connection.kind
  of endpointUnixSocket:
    readExactSocket(connection.socket, size, data, timeoutMs)
  of endpointNamedPipe:
    when defined(windows):
      winReadExact(WinHandle(connection.pipeHandle), size, data, timeoutMs)
    else:
      false
  else:
    false

proc receiveFrameOfAnyKind*(connection: var LocalConnection;
    frame: var RqspFrame; frameDiagnostic: var Diagnostic;
    kindKnown: var bool; kindRaw: var uint16; timeoutMs = 0): bool =
  ## Read one whole RQSP frame, WHATEVER ITS `msg_type`. Returns true with
  ## ``kindKnown = false`` and the wire value in ``kindRaw`` for a kind this
  ## build does not know: its payload has been read, so the stream is still
  ## at a frame boundary and the caller can answer the frame's `request_id`
  ## and go on reading (RQSP `UnsupportedMessage`). ``frame.header`` then
  ## carries the request id, flags and payload length; its ``messageKind``
  ## is a placeholder (``low(RqspMessageKind)``, a real kind), so a caller
  ## MUST check ``kindKnown`` before dispatching on it.
  ##
  ## ``frame`` IS RESET FIRST. A header that fails to decode used to leave
  ## the PREVIOUS frame's header in place, and the daemon answered that
  ## failure under the previous, already answered `request_id`.
  ##
  ## ``timeoutMs > 0`` bounds each underlying read with an absolute deadline
  ## (see ``readExactSocket``); used for the quick control handshakes.
  ## ``timeoutMs == 0`` keeps the unbounded blocking behaviour for
  ## long-running reads such as the grant stream.
  frameDiagnostic = okDiagnostic()
  frame = RqspFrame()
  kindKnown = false
  kindRaw = 0'u16
  var headerBytes: string
  if not connection.readExact(int(RqspHeaderLen), headerBytes, timeoutMs):
    return false
  var header: FrameHeader
  if not decodeFrameHeaderRaw(headerBytes, header, kindRaw, kindKnown):
    frameDiagnostic = diagnostic(diagProtocol, "invalid RQSP frame header")
    return false
  if header.payloadLen > DefaultMaxFrameBytes:
    frame = RqspFrame(header: header, payload: "")
    frameDiagnostic = diagnostic(
      diagProtocol,
      "RQSP frame exceeds negotiated flow-control limit",
      "max_frame_bytes=" & $DefaultMaxFrameBytes
    )
    return false
  var payload: string
  if not connection.readExact(int(header.payloadLen), payload, timeoutMs):
    return false
  frame = RqspFrame(header: header, payload: payload)
  true

proc receiveFrame*(connection: var LocalConnection; frame: var RqspFrame;
                   frameDiagnostic: var Diagnostic; timeoutMs = 0): bool =
  ## Read one RQSP frame of a kind this build knows. A frame of an unknown
  ## kind is read whole and then refused as an invalid header, as it always
  ## was: a CLIENT has no request of its own to answer it with. The daemon
  ## reads through ``receiveFrameOfAnyKind`` instead.
  var kindKnown: bool
  var kindRaw: uint16
  if not connection.receiveFrameOfAnyKind(frame, frameDiagnostic, kindKnown,
      kindRaw, timeoutMs):
    return false
  if not kindKnown:
    # Cleared, so no caller can read the placeholder `messageKind` of an
    # unknown frame as a real kind.
    frame = RqspFrame()
    frameDiagnostic = diagnostic(diagProtocol, "invalid RQSP frame header",
      "unknown msg_type=" & $kindRaw)
    return false
  true

proc receiveFrame*(connection: var LocalConnection; frame: var RqspFrame;
                   timeoutMs = 0): bool =
  var frameDiagnostic = okDiagnostic()
  connection.receiveFrame(frame, frameDiagnostic, timeoutMs)
