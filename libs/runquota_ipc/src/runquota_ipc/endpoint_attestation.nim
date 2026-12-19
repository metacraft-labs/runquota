## AN ENDPOINT ATTESTED FROM OUTSIDE A USER NAMESPACE.
##
## A process in a Linux user namespace sees every account and group its
## namespace does not map as the kernel's overflow ids
## (`/proc/sys/kernel/overflowuid` and `overflowgid`, 65534 unless
## reconfigured; https://man7.org/linux/man-pages/man7/user_namespaces.7.html).
## A sandbox that maps only its own user therefore reads the host endpoint
## directory as `65534 65534 0750`, and the client's ordinary owner and group
## check refuses it: the owner cannot be verified as the daemon's account from
## inside, and every other account reads as the same id.
##
## What the namespace cannot change is the object itself. Device and inode
## numbers are not translated, and a descriptor opened outside the namespace
## keeps naming the object it was opened on. So whatever creates the
## namespace runs its namespace-creating command under
## `runquota endpoint attest [--fd] -- <command>` outside it, where the
## ordinary check can be made, and the verb hands the command one
## environment variable:
##
##   RUNQUOTA_ENDPOINT_ATTESTED=fd=<n>;path=<socket path>;sockid=<dev>:<ino>
##
## `fd` is an inherited `O_PATH` descriptor of the socket file itself (the
## descriptor form) and is absent in the path form. The client is never given
## a descriptor of a directory: a descriptor of a socket file names that one
## object, and `openat` relative to it or `/proc/self/fd/<n>/..` fail with
## `ENOTDIR`.
##
## Inside the namespace the client accepts a socket whose owner or group fails
## the ordinary check only when every rule holds (`decideAttestation`):
##
## 1. it runs on Linux, in a user namespace other than the initial one;
## 2. the configured daemon owner is not mapped by `uid_map`, nor the
##    configured group by `gid_map` (their OUTSIDE ranges: these are host
##    ids);
## 3. the socket's owner and group are UNMAPPED: each is the overflow id, and
##    no line of the map has an INSIDE range covering the overflow id. A
##    namespace that maps 65534 to a real account shows that account's files
##    as 65534 too, and such a reading names an account;
## 4. the attestation is well formed and its `path` is byte for byte this
##    client's endpoint;
## 5. `/proc/self/fd` is procfs (`statfs` reports `PROC_SUPER_MAGIC`) before
##    anything under it is used;
## 6. the socket descriptor (the inherited one, or the path opened with
##    `O_PATH | O_NOFOLLOW | O_CLOEXEC`) is open, is a socket, has the
##    policy's socket mode, has the attested `st_dev:st_ino`, and has not been
##    unlinked (`st_nlink` is not 0). The connect then goes through
##    `/proc/self/fd/<n>`, so the object checked is the object connected to.
##
## Anywhere else the attestation is ignored, and the ordinary check decides:
## an attested endpoint never widens what an ordinary check accepts.
##
## This module holds the grammar and the decision as pure functions over
## values the Linux readers observed, so both are tested on every platform
## (`tests/unit/t_endpoint_attestation_decision.nim`). The readers, the
## attesting verb and the connect are in `runquota_ipc`.

import std/strutils

const
  AttestationEnvVar* = "RUNQUOTA_ENDPOINT_ATTESTED"
    ## Set by `runquota endpoint attest` in the environment of the command
    ## it executes (the one that creates the namespace), and inherited by
    ## everything inside. Empty means unset.

type
  EndpointAttestation* = object
    ## A parsed attestation.
    hasFd*: bool
      ## The descriptor form: `fd` names an inherited descriptor, always 3 or
      ## more (a value naming a standard stream is malformed).
    fd*: int
    path*: string
      ## The socket's absolute path, decoded. Used only to match the
      ## client's own endpoint; in the descriptor form it is never resolved.
    device*: uint64
    inode*: uint64

  AttestationParse* = object
    ok*: bool
    attestation*: EndpointAttestation
    problem*: string
      ## Why the value was refused, when `ok` is false and a value was given.
    present*: bool
      ## A non-empty value was given at all.

  IdRange* = object
    ## One line of `/proc/<pid>/uid_map` or `gid_map`: `inside outside count`.
    inside*: int64
    outside*: int64
    count*: int64

  NamespaceView* = object
    ## What this process's `/proc` says about its user namespace.
    readable*: bool
      ## Both maps parsed and both overflow ids read. When false, the
      ## attestation is ignored: the stricter rule applies.
    uidMap*: seq[IdRange]
    gidMap*: seq[IdRange]
    overflowUid*: int64
    overflowGid*: int64

  ObservedSocket* = object
    ## `fstat(2)` of the socket descriptor.
    open*: bool
      ## The descriptor named an object (`fstat` succeeded).
    isSocket*: bool
    mode*: int
      ## Permission bits (`st_mode and 0o7777`).
    ownerUid*: int64
    groupGid*: int64
    linkCount*: uint64
    device*: uint64
    inode*: uint64

  AttestationVerdict* = enum
    ## What the attestation decides. `avAccepted` is the only acceptance;
    ## every other verdict leaves the ordinary refusal standing, and only
    ## `avSocketRecreated` and `avSocketUnlinked` replace its message
    ## (`recreatedVerdict`).
    avNotConsulted
      ## The attestation was not looked at (the ordinary check passed, or
      ## nothing has been decided yet). First, so a zeroed value never
      ## reads as an acceptance.
    avAccepted
    # Ignored: the attestation does not apply here.
    avNotLinux
    avOrdinaryNotIdentity
      ## The ordinary check refused for something other than the owner or
      ## the group (a type, a mode, an unreadable path), or passed; or the
      ## path is absent and the attestation has no descriptor.
    avNoAttestation
    avMalformed
    avOtherEndpoint
    avNamespaceUnreadable
    avInitialNamespace
    avConfiguredOwnerMapped
    avConfiguredGroupMapped
    # Refused: it applies, and the socket is not the attested one.
    avProcNotProcfs
    avDescriptorClosed
    avNotSocket
    avSocketOwnerMapped
    avSocketGroupMapped
    avSocketMode
    avSocketRecreated
      ## Another inode at the path (or behind the descriptor), everything
      ## else as attested: the daemon was restarted after the attestation.
    avSocketUnlinked
      ## The attested socket, unlinked: an inherited descriptor after a
      ## restart.

  AttestationInput* = object
    ## Everything the decision reads.
    linux*: bool
    ordinaryRefusedIdentity*: bool
      ## The ordinary check refused for the owner or the group.
    pathAbsent*: bool
      ## Nothing is at the endpoint's path here (its directory, or the
      ## socket in it). In the descriptor form the path is never resolved,
      ## so a sandbox that exposes no socket path is served through the
      ## descriptor alone.
    configuredUid*: int64
    configuredGid*: int64
      ## -1 when the policy has no group.
    endpointPath*: string
      ## This client's endpoint, resolved as without an attestation.
    attestation*: AttestationParse
    namespace*: NamespaceView
    procIsProcfs*: bool
    requiredSocketMode*: int
    socket*: ObservedSocket

const
  initialMapCount = 4294967295'i64
    ## The initial namespace maps every id to itself in one line,
    ## `0 0 4294967295` (user_namespaces(7)).
  maxDescriptor = int64(high(int32))

proc rawPathByte(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-', '/'}

proc encodeAttestationPath*(path: string): string =
  ## Every byte outside `A-Z a-z 0-9 . _ - /` as `%` and two upper-case hex
  ## digits, so `;`, `=` and `%` never appear raw.
  for c in path:
    if rawPathByte(c): result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc decodeAttestationPath(text: string; decoded: var string): bool =
  ## The inverse of `encodeAttestationPath`, refusing anything it would not
  ## have written: a raw byte outside the raw set, a lower-case or truncated
  ## escape, and a NUL.
  decoded = ""
  var i = 0
  while i < text.len:
    let c = text[i]
    if c == '%':
      if i + 2 >= text.len: return false
      let hex = text[i + 1 .. i + 2]
      for h in hex:
        if h notin {'0'..'9', 'A'..'F'}: return false
      let value = char(parseHexInt(hex))
      if value == '\0': return false
      decoded.add value
      i += 3
    elif rawPathByte(c):
      decoded.add c
      inc i
    else:
      return false
  true

proc parseDecimal(text: string; limit: int64; value: var int64): bool =
  ## Digits only (no sign), at most `limit`.
  if text.len == 0 or text.len > 20: return false
  var acc = 0'u64
  for c in text:
    if c notin {'0'..'9'}: return false
    let digit = uint64(ord(c) - ord('0'))
    if acc > (high(uint64) - digit) div 10'u64: return false
    acc = acc * 10'u64 + digit
  if limit >= 0 and acc > uint64(limit): return false
  value = cast[int64](acc)
  true

proc parseUnsigned(text: string; value: var uint64): bool =
  if text.len == 0 or text.len > 20: return false
  var acc = 0'u64
  for c in text:
    if c notin {'0'..'9'}: return false
    let digit = uint64(ord(c) - ord('0'))
    if acc > (high(uint64) - digit) div 10'u64: return false
    acc = acc * 10'u64 + digit
  value = acc
  true

proc parseAttestation*(value: string): AttestationParse =
  ## The value of `RUNQUOTA_ENDPOINT_ATTESTED`: `key=value` fields separated
  ## by `;`, each of `fd`, `path` and `sockid` at most once, `path` and
  ## `sockid` required. Anything else refuses the value as a whole. An empty
  ## value is no attestation (`present` false).
  if value.len == 0:
    return AttestationParse(present: false, problem: "no attestation")
  result.present = true
  var seenFd, seenPath, seenSockid = false
  var attestation: EndpointAttestation
  template refuse(why: string) =
    return AttestationParse(present: true, problem: why)
  for field in value.split(';'):
    let eq = field.find('=')
    if eq <= 0:
      refuse("field " & field.escape & " is not key=value")
    let key = field[0 ..< eq]
    let text = field[eq + 1 .. ^1]
    if '=' in text:
      refuse("field " & key & " holds a raw '='")
    case key
    of "fd":
      if seenFd: refuse("key fd is repeated")
      seenFd = true
      var number: int64
      if not parseDecimal(text, maxDescriptor, number):
        refuse("fd " & text.escape & " is not a descriptor number")
      # The attesting verb always hands on a descriptor above the standard
      # streams, so 0, 1 or 2 here is not one it wrote.
      if number <= 2:
        refuse("fd " & text & " names a standard stream")
      attestation.hasFd = true
      attestation.fd = int(number)
    of "path":
      if seenPath: refuse("key path is repeated")
      seenPath = true
      var decoded: string
      if not decodeAttestationPath(text, decoded):
        refuse("path " & text.escape & " is not percent-encoded")
      if not decoded.startsWith('/'):
        refuse("path " & decoded.escape & " is not absolute")
      let name = decoded[decoded.rfind('/') + 1 .. ^1]
      if name.len == 0 or name == "." or name == "..":
        refuse("path " & decoded.escape & " does not end in a socket name")
      attestation.path = decoded
    of "sockid":
      if seenSockid: refuse("key sockid is repeated")
      seenSockid = true
      let parts = text.split(':')
      if parts.len != 2 or not parseUnsigned(parts[0], attestation.device) or
          not parseUnsigned(parts[1], attestation.inode):
        refuse("sockid " & text.escape & " is not <st_dev>:<st_ino>")
    else:
      refuse("unknown key " & key.escape)
  if not seenPath: refuse("no path")
  if not seenSockid: refuse("no sockid")
  AttestationParse(ok: true, present: true, attestation: attestation)

proc renderAttestation*(attestation: EndpointAttestation): string =
  ## The value the attesting verb prints (after `RUNQUOTA_ENDPOINT_ATTESTED=`).
  if attestation.hasFd:
    result = "fd=" & $attestation.fd & ";"
  result.add "path=" & encodeAttestationPath(attestation.path) &
    ";sockid=" & $attestation.device & ":" & $attestation.inode

proc parseIdMap*(text: string; ranges: var seq[IdRange]): bool =
  ## `/proc/<pid>/uid_map` or `gid_map`. False for any line that is not three
  ## non-negative numbers with a positive count: a map this code cannot read
  ## is not one it may widen trust on. An empty map (none written) is empty.
  ranges = @[]
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0: continue
    let parts = line.splitWhitespace()
    if parts.len != 3: return false
    var inside, outside, count: int64
    if not parseDecimal(parts[0], -1, inside) or
        not parseDecimal(parts[1], -1, outside) or
        not parseDecimal(parts[2], -1, count) or
        inside < 0 or outside < 0 or count <= 0:
      return false
    ranges.add IdRange(inside: inside, outside: outside, count: count)
  true

proc isInitialUserNamespace*(uidMap: openArray[IdRange]): bool =
  ## The initial namespace's map is the one identity line of every id. Any
  ## other map, an empty one (no map written) included, is a namespace's.
  uidMap.len == 1 and uidMap[0].inside == 0 and uidMap[0].outside == 0 and
    uidMap[0].count >= initialMapCount

proc mapsInside*(map: openArray[IdRange]; id: int64): bool =
  ## Some line's inside range covers `id`: an id this namespace names.
  for r in map:
    if id >= r.inside and id < r.inside + r.count: return true

proc mapsOutside*(map: openArray[IdRange]; id: int64): bool =
  ## Some line's outside range covers `id`: a parent-namespace id this
  ## namespace maps.
  for r in map:
    if id >= r.outside and id < r.outside + r.count: return true

proc unmappedId*(id, overflow: int64; map: openArray[IdRange]): bool =
  ## Rule 3: `id` is the overflow id, and no inside range covers it.
  overflow >= 0 and id == overflow and not mapsInside(map, overflow)

proc attestationGate*(input: AttestationInput): AttestationVerdict =
  ## Rules 1, 2 and 4: whether the attestation applies at all. `avAccepted`
  ## means it does, and the socket must now be judged
  ## (`judgeAttestedSocket`); any other verdict means it is ignored and the
  ## ordinary check's refusal stands.
  if not input.linux: return avNotLinux
  if not input.attestation.present: return avNoAttestation
  if not input.attestation.ok: return avMalformed
  # The descriptor form also serves a path that is absent here: it never
  # resolves the path. The path form needs something at the path.
  if not input.ordinaryRefusedIdentity and
      not (input.pathAbsent and input.attestation.attestation.hasFd):
    return avOrdinaryNotIdentity
  if input.attestation.attestation.path != input.endpointPath:
    return avOtherEndpoint
  let ns = input.namespace
  if not ns.readable: return avNamespaceUnreadable
  if isInitialUserNamespace(ns.uidMap): return avInitialNamespace
  if mapsOutside(ns.uidMap, input.configuredUid):
    return avConfiguredOwnerMapped
  if input.configuredGid >= 0 and mapsOutside(ns.gidMap, input.configuredGid):
    return avConfiguredGroupMapped
  avAccepted

proc judgeAttestedSocket*(input: AttestationInput): AttestationVerdict =
  ## Rules 5, 6 and 3 on the socket descriptor. The identity checks come
  ## last, so a recreated verdict means every other property matched.
  if not input.procIsProcfs: return avProcNotProcfs
  let s = input.socket
  if not s.open: return avDescriptorClosed
  if not s.isSocket: return avNotSocket
  let ns = input.namespace
  if not unmappedId(s.ownerUid, ns.overflowUid, ns.uidMap):
    return avSocketOwnerMapped
  if not unmappedId(s.groupGid, ns.overflowGid, ns.gidMap):
    return avSocketGroupMapped
  if s.mode != input.requiredSocketMode: return avSocketMode
  let a = input.attestation.attestation
  if s.device != a.device or s.inode != a.inode: return avSocketRecreated
  if s.linkCount == 0: return avSocketUnlinked
  avAccepted

proc decideAttestation*(input: AttestationInput): AttestationVerdict =
  ## The whole decision: the gate, then the socket.
  result = attestationGate(input)
  if result == avAccepted:
    result = judgeAttestedSocket(input)

proc recreatedVerdict*(verdict: AttestationVerdict): bool =
  ## The verdicts whose refusal names the restart (`recreatedRefusal`)
  ## rather than repeating the ordinary refusal.
  verdict in {avSocketRecreated, avSocketUnlinked}

proc recreatedRefusal*(path: string; attestedInode: uint64;
                       observed: ObservedSocket): string =
  ## The refusal for a socket recreated after the attestation, without the
  ## launcher's prefix.
  let now =
    if observed.inode != attestedInode: "now " & $observed.inode
    else: "now unlinked"
  "the RunQuota socket " & path & " was recreated after this sandbox was " &
    "attested (attested inode " & $attestedInode & ", " & now &
    "); relaunch the sandbox so its launcher attests the new socket."

proc trustingNotice*(launcher, path: string; device, inode: uint64;
                     descriptor: int): string =
  ## The line a launcher writes (under `--verbose` or `RUNQUOTA_STRICT`) when
  ## its connection relied on an attestation. `descriptor` is -1 for the
  ## path form.
  launcher & ": trusting " & path & " by the attestation from outside " &
    "this user namespace (socket " & $device & ":" & $inode & ", via " &
    (if descriptor >= 0: "inherited descriptor " & $descriptor else: "path") &
    ")"
