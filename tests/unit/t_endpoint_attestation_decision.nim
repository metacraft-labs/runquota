## THE ENDPOINT ATTESTATION, AS A PURE DECISION.
##
## A client in a user namespace that maps neither the daemon's account nor
## its group sees the host endpoint as owned by the kernel's overflow ids
## (65534), so the ordinary owner and group check refuses it. Whatever
## creates such a namespace can run `runquota endpoint attest` outside it and
## hand the client `RUNQUOTA_ENDPOINT_ATTESTED`: the socket's path and its
## `st_dev:st_ino`, and, in the descriptor form, the number of an inherited
## `O_PATH` descriptor of the socket file itself. The client then accepts the
## endpoint only when every rule below holds, and otherwise refuses exactly as
## it does without an attestation.
##
## This file holds the decision (`runquota_ipc/endpoint_attestation`) as a
## table: each row changes one input of an accepted case and names the
## verdict that must follow. It also holds the attestation's grammar: the
## percent-encoded path, the three keys, and every malformed form, each of
## which refuses the value as a whole.
##
## The decision takes what the Linux readers observed (the maps, the
## overflow ids, `statfs` of `/proc/self/fd`, the descriptor's `fstat`) as
## plain values, so it runs on every platform. The readers themselves, and
## the end-to-end behaviour in a real user namespace, are
## `tests/integration/t_endpoint_attestation_user_namespace.nim`.
##
## No mocks: plain values in, a verdict out.

import std/[strutils, unittest]

import runquota_ipc/endpoint_attestation

const
  DaemonUid = 977'i64
  DaemonGid = 964'i64
  SandboxUid = 1012'i64
  Overflow = 65534'i64
  SocketPath = "/run/runquota/runquotad.sock"
  SocketDev = 26'u64
  SocketIno = 2131'u64

proc ranges(text: string): seq[IdRange] =
  doAssert parseIdMap(text, result), "unparsable map in the test: " & text

proc acceptedInput(): AttestationInput =
  ## A sandbox whose namespace maps only the user's own id, so the host
  ## endpoint reads `65534 65534`; its launcher attested the socket with a
  ## descriptor.
  result = AttestationInput(
    linux: true,
    ordinaryRefusedIdentity: true,
    configuredUid: DaemonUid,
    configuredGid: DaemonGid,
    endpointPath: SocketPath,
    attestation: parseAttestation("fd=3;path=" & SocketPath & ";sockid=" &
      $SocketDev & ":" & $SocketIno),
    namespace: NamespaceView(readable: true,
      uidMap: ranges("      1012       1012          1\n"),
      gidMap: ranges("      1012       1012          1\n"),
      overflowUid: Overflow, overflowGid: Overflow),
    procIsProcfs: true,
    requiredSocketMode: 0o660,
    socket: ObservedSocket(open: true, isSocket: true, mode: 0o660,
      ownerUid: Overflow, groupGid: Overflow, linkCount: 1,
      device: SocketDev, inode: SocketIno))
  doAssert result.attestation.ok, result.attestation.problem

suite "endpoint attestation grammar":
  test "the descriptor form parses into its three fields":
    let parsed = parseAttestation("fd=7;path=/run/runquota/runquotad.sock;" &
      "sockid=26:2131")
    check parsed.ok
    check parsed.attestation.hasFd
    check parsed.attestation.fd == 7
    check parsed.attestation.path == "/run/runquota/runquotad.sock"
    check parsed.attestation.device == 26'u64
    check parsed.attestation.inode == 2131'u64

  test "the path form has no descriptor":
    let parsed = parseAttestation("path=/run/runquota/runquotad.sock;" &
      "sockid=26:2131")
    check parsed.ok
    check not parsed.attestation.hasFd

  test "the keys may come in any order":
    let parsed = parseAttestation("sockid=1:2;path=/a/b.sock;fd=3")
    check parsed.ok
    check parsed.attestation.fd == 3
    check parsed.attestation.path == "/a/b.sock"

  test "a path is percent-encoded outside A-Z a-z 0-9 . _ - / and decodes back":
    let raw = "/tmp/a b;c=d%e\xff/x_y-z.sock"
    let encoded = encodeAttestationPath(raw)
    check encoded == "/tmp/a%20b%3Bc%3Dd%25e%FF/x_y-z.sock"
    check ';' notin encoded and '=' notin encoded
    let parsed = parseAttestation("path=" & encoded & ";sockid=1:2")
    check parsed.ok
    check parsed.attestation.path == raw

  test "rendering an attestation gives the value the verb prints":
    let attestation = EndpointAttestation(hasFd: true, fd: 3,
      path: "/run/run quota/d.sock", device: 26, inode: 2131)
    check renderAttestation(attestation) ==
      "fd=3;path=/run/run%20quota/d.sock;sockid=26:2131"
    check renderAttestation(EndpointAttestation(path: "/a/d.sock",
      device: 1, inode: 2)) == "path=/a/d.sock;sockid=1:2"
    let back = parseAttestation(renderAttestation(attestation))
    check back.ok
    check back.attestation == attestation

  test "malformed values are refused as a whole":
    const malformed = [
      "",                                                   # nothing at all
      "fd=3;path=/a/d.sock;sockid=1:2;x=1",                 # an unknown key
      "path=/a/d.sock;path=/a/d.sock;sockid=1:2",           # a repeated key
      "fd=3;fd=3;path=/a/d.sock;sockid=1:2",
      "fd=3;path=/a/d.sock",                                # no sockid
      "fd=3;sockid=1:2",                                    # no path
      "path=/a/d;b.sock;sockid=1:2",                        # a raw ';' in the path
      "path=/a/d=b.sock;sockid=1:2",                        # a raw '=' in the path
      "path=/a/..;sockid=1:2",                              # a socket name of '..'
      "path=/a/.;sockid=1:2",                               # a socket name of '.'
      "path=/a/;sockid=1:2",                                # an empty socket name
      "path=/;sockid=1:2",
      "path=a/d.sock;sockid=1:2",                           # not absolute
      "path=;sockid=1:2",
      "path=/a/d%3bsock;sockid=1:2",                        # lower-case hex
      "path=/a/d%3;sockid=1:2",                             # a truncated escape
      "path=/a/d%GGsock;sockid=1:2",
      "path=/a/d%00.sock;sockid=1:2",                       # a NUL byte
      "path=/a/d sock;sockid=1:2",                          # a raw byte that must be escaped
      "path=/a/d.sock;sockid=1",                            # sockid without ':'
      "path=/a/d.sock;sockid=1:",
      "path=/a/d.sock;sockid=:2",
      "path=/a/d.sock;sockid=1:2:3",
      "path=/a/d.sock;sockid=a:2",
      "path=/a/d.sock;sockid=-1:2",
      "path=/a/d.sock;sockid=+1:2",
      "path=/a/d.sock;sockid=1:99999999999999999999999",
      "fd=;path=/a/d.sock;sockid=1:2",                      # an empty descriptor
      "fd=-1;path=/a/d.sock;sockid=1:2",
      "fd=0;path=/a/d.sock;sockid=1:2",                     # a standard stream
      "fd=1;path=/a/d.sock;sockid=1:2",
      "fd=2;path=/a/d.sock;sockid=1:2",
      "fd=x;path=/a/d.sock;sockid=1:2",
      "fd=99999999999;path=/a/d.sock;sockid=1:2",
      "path=/a/d.sock;;sockid=1:2",                         # an empty field
      "path=/a/d.sock;sockid=1:2;",
      "path;sockid=1:2",                                    # a field without '='
    ]
    for value in malformed:
      let parsed = parseAttestation(value)
      checkpoint "value: " & value.escape
      check not parsed.ok
      check parsed.problem.len > 0

suite "user namespace maps":
  test "a map is parsed into its inside, outside and count ranges":
    var map: seq[IdRange]
    check parseIdMap("         0       1000          1\n" &
      "         1     100000      65536\n", map)
    check map == @[IdRange(inside: 0, outside: 1000, count: 1),
      IdRange(inside: 1, outside: 100000, count: 65536)]
    check parseIdMap("", map)
    check map.len == 0

  test "an unparsable map is not read":
    var map: seq[IdRange]
    check not parseIdMap("0 0\n", map)
    check not parseIdMap("a b c\n", map)
    check not parseIdMap("0 0 0\n", map)
    check not parseIdMap("-1 0 1\n", map)

  test "the initial namespace is the identity map of every id":
    check isInitialUserNamespace(ranges("0 0 4294967295\n"))
    check not isInitialUserNamespace(ranges("1012 1012 1\n"))
    check not isInitialUserNamespace(ranges(""))
    check not isInitialUserNamespace(ranges("0 0 4294967294\n"))

  test "an id is unmapped when it is the overflow id and no inside range covers it":
    check unmappedId(Overflow, Overflow, ranges("1012 1012 1\n"))
    check unmappedId(Overflow, Overflow, ranges(""))
    check not unmappedId(Overflow, Overflow, ranges("65534 1000 1\n"))
    check not unmappedId(Overflow, Overflow, ranges("0 100000 65536\n"))
    check not unmappedId(1012, Overflow, ranges("1012 1012 1\n"))
    check not unmappedId(Overflow, -1, ranges(""))

  test "mapsOutside reads the outside range, mapsInside the inside one":
    let map = ranges("65534 1000 1\n")
    check mapsOutside(map, 1000)
    check not mapsOutside(map, 65534)
    check mapsInside(map, 65534)
    check not mapsInside(map, 1000)

suite "endpoint attestation decision":
  test "the sandbox case is accepted":
    check decideAttestation(acceptedInput()) == avAccepted

  test "the path form is accepted the same way":
    var input = acceptedInput()
    input.attestation = parseAttestation("path=" & SocketPath &
      ";sockid=26:2131")
    check decideAttestation(input) == avAccepted

  test "a namespace with no map written at all is accepted":
    var input = acceptedInput()
    input.namespace.uidMap = @[]
    input.namespace.gidMap = @[]
    check decideAttestation(input) == avAccepted

  test "off Linux the attestation is always ignored":
    var input = acceptedInput()
    input.linux = false
    check decideAttestation(input) == avNotLinux

  test "an ordinary refusal for something other than the owner or group stands":
    var input = acceptedInput()
    input.ordinaryRefusedIdentity = false
    check decideAttestation(input) == avOrdinaryNotIdentity

  test "an absent path is served through an attested descriptor":
    # A sandbox that exposes no socket path at all: the ordinary check found
    # nothing to refuse, and the descriptor form never resolves the path.
    var input = acceptedInput()
    input.ordinaryRefusedIdentity = false
    input.pathAbsent = true
    check decideAttestation(input) == avAccepted

  test "an absent path is not served in the path form":
    var input = acceptedInput()
    input.ordinaryRefusedIdentity = false
    input.pathAbsent = true
    input.attestation = parseAttestation("path=" & SocketPath &
      ";sockid=26:2131")
    check decideAttestation(input) == avOrdinaryNotIdentity

  test "an absent path in the initial namespace is not served":
    var input = acceptedInput()
    input.ordinaryRefusedIdentity = false
    input.pathAbsent = true
    input.namespace.uidMap = ranges("0 0 4294967295\n")
    check decideAttestation(input) == avInitialNamespace

  test "rule 4: no attestation, or a malformed one, is ignored":
    var input = acceptedInput()
    input.attestation = AttestationParse()
    check decideAttestation(input) == avNoAttestation
    input.attestation = parseAttestation("fd=3;path=" & SocketPath)
    check decideAttestation(input) == avMalformed

  test "rule 4: an attestation of another endpoint is ignored":
    var input = acceptedInput()
    input.endpointPath = "/run/runquota/class-ci.sock"
    check decideAttestation(input) == avOtherEndpoint
    # Byte for byte: a spelling that names the same file is still another
    # endpoint.
    input.endpointPath = "/run//runquota/runquotad.sock"
    check decideAttestation(input) == avOtherEndpoint

  test "rule 1: in the initial namespace the attestation is ignored":
    var input = acceptedInput()
    input.namespace.uidMap = ranges("0 0 4294967295\n")
    input.namespace.gidMap = ranges("0 0 4294967295\n")
    check decideAttestation(input) == avInitialNamespace

  test "rule 1: an unreadable /proc leaves the ordinary check":
    var input = acceptedInput()
    input.namespace.readable = false
    check decideAttestation(input) == avNamespaceUnreadable

  test "rule 2: a namespace that maps the configured owner ignores it":
    var input = acceptedInput()
    input.namespace.uidMap = ranges("1012 1012 1\n0 977 1\n")
    check decideAttestation(input) == avConfiguredOwnerMapped

  test "rule 2: a namespace that maps the configured group ignores it":
    var input = acceptedInput()
    input.namespace.gidMap = ranges("1012 1012 1\n5 964 1\n")
    check decideAttestation(input) == avConfiguredGroupMapped

  test "rule 2: without a configured group only the owner is asked":
    var input = acceptedInput()
    input.configuredGid = -1
    check decideAttestation(input) == avAccepted

  test "map-user=65534 with the configured owner mapped is ignored by rule 2":
    # `unshare --user --map-user=65534` run by the daemon's own account maps
    # that account to 65534: the configured owner is then mapped.
    var input = acceptedInput()
    input.configuredUid = SandboxUid
    input.namespace.uidMap = ranges("65534 1012 1\n")
    check decideAttestation(input) == avConfiguredOwnerMapped

  test "rule 3: a socket that reads 65534 through a map is refused":
    # The namespace maps 65534 to a real account, so a socket reading 65534
    # names that account and not an unmapped one.
    var input = acceptedInput()
    input.namespace.uidMap = ranges("65534 1012 1\n")
    check decideAttestation(input) == avSocketOwnerMapped
    input = acceptedInput()
    input.namespace.gidMap = ranges("65534 1012 1\n")
    check decideAttestation(input) == avSocketGroupMapped

  test "rule 3: a socket owned by a mapped id is refused":
    var input = acceptedInput()
    input.socket.ownerUid = SandboxUid
    check decideAttestation(input) == avSocketOwnerMapped
    input = acceptedInput()
    input.socket.groupGid = SandboxUid
    check decideAttestation(input) == avSocketGroupMapped

  test "rule 5: a /proc that is not procfs refuses":
    var input = acceptedInput()
    input.procIsProcfs = false
    check decideAttestation(input) == avProcNotProcfs

  test "rule 6: a closed descriptor is refused":
    var input = acceptedInput()
    input.socket = ObservedSocket(open: false)
    check decideAttestation(input) == avDescriptorClosed

  test "rule 6: a descriptor of something that is not a socket is refused":
    var input = acceptedInput()
    input.socket.isSocket = false
    check decideAttestation(input) == avNotSocket

  test "rule 6: a socket of another mode is refused":
    var input = acceptedInput()
    input.socket.mode = 0o666
    check decideAttestation(input) == avSocketMode

  test "rule 6: a socket of another inode is refused as recreated":
    var input = acceptedInput()
    input.socket.inode = SocketIno + 1
    check decideAttestation(input) == avSocketRecreated
    input = acceptedInput()
    input.socket.device = SocketDev + 1
    check decideAttestation(input) == avSocketRecreated

  test "rule 6: an unlinked socket is refused as unlinked":
    var input = acceptedInput()
    input.socket.linkCount = 0
    check decideAttestation(input) == avSocketUnlinked

  test "recreated only when the inode is the one failure":
    # A foreign socket whose mode differs is refused for its mode, so its
    # refusal is the ordinary one and not the recreated line.
    var input = acceptedInput()
    input.socket.inode = SocketIno + 1
    input.socket.mode = 0o666
    check decideAttestation(input) == avSocketMode

  test "the gate passes exactly the cases the socket judgement then decides":
    check attestationGate(acceptedInput()) == avAccepted
    var input = acceptedInput()
    input.socket = ObservedSocket(open: false)
    check attestationGate(input) == avAccepted
    input.namespace.uidMap = ranges("0 0 4294967295\n")
    check attestationGate(input) == avInitialNamespace

  test "only the recreated verdicts carry the recreated line":
    check recreatedVerdict(avSocketRecreated)
    check recreatedVerdict(avSocketUnlinked)
    for verdict in AttestationVerdict:
      if verdict notin {avSocketRecreated, avSocketUnlinked}:
        check not recreatedVerdict(verdict)

  test "the recreated line names the path, the attested inode and what is there now":
    check recreatedRefusal(SocketPath, 2131, ObservedSocket(open: true,
      isSocket: true, linkCount: 1, inode: 4242)) ==
      "the RunQuota socket " & SocketPath & " was recreated after this " &
      "sandbox was attested (attested inode 2131, now 4242); relaunch the " &
      "sandbox so its launcher attests the new socket."
    check recreatedRefusal(SocketPath, 2131, ObservedSocket(open: true,
      isSocket: true, linkCount: 0, inode: 2131)) ==
      "the RunQuota socket " & SocketPath & " was recreated after this " &
      "sandbox was attested (attested inode 2131, now unlinked); relaunch " &
      "the sandbox so its launcher attests the new socket."

  test "the trusting line names the socket and how it was reached":
    check trustingNotice("runquota run", SocketPath, SocketDev, SocketIno, 3) ==
      "runquota run: trusting " & SocketPath & " by the attestation from " &
      "outside this user namespace (socket 26:2131, via inherited " &
      "descriptor 3)"
    check trustingNotice("runquota run", SocketPath, SocketDev, SocketIno, -1) ==
      "runquota run: trusting " & SocketPath & " by the attestation from " &
      "outside this user namespace (socket 26:2131, via path)"
