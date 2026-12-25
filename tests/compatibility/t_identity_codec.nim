## The wire form of identity declarations, and what an older peer sees.
##
## * `DeclareIdentity` (kind 60) round-trips for a repository and a task,
##   and is refused with an unknown kind, an over-long field or trailing
##   bytes, so a peer cannot make one declaration cost unbounded memory.
## * Kinds 58 and 59 are reserved holes in the kind enum: a frame naming one
##   is an unknown kind, never a value that names no kind.
## * A finish without a task carries no new presence bit, so it is the same
##   bytes an older daemon reads; one with a task sets bit 8 and decodes
##   with the id; a present bit with an empty or over-long id is refused.
##
## NO MOCKS: the real codec over real byte strings.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

const RepositoryRemote = "github.com/example/repo"

proc repositoryDeclaration(): DeclareIdentityMessage =
  DeclareIdentityMessage(sessionId: sessionId(7),
    id: repositoryId(RepositoryRemote), kind: ikRepository,
    canonicalRemote: RepositoryRemote)

proc taskDeclaration(): DeclareIdentityMessage =
  let repository = repositoryId(RepositoryRemote)
  DeclareIdentityMessage(sessionId: sessionId(7),
    id: taskId(repository, "test", "suite/case"), kind: ikTask,
    repositoryId: repository, taskKind: "test", name: "suite/case")

suite "DeclareIdentity":
  test "a repository and a task round-trip":
    var decoded: DeclareIdentityMessage
    let repository = repositoryDeclaration()
    check decodeDeclareIdentity(encodeDeclareIdentity(repository), decoded)
    check decoded.kind == ikRepository
    check decoded.sessionId.value == 7
    check decoded.id == repository.id
    check decoded.canonicalRemote == RepositoryRemote
    let task = taskDeclaration()
    check decodeDeclareIdentity(encodeDeclareIdentity(task), decoded)
    check decoded.kind == ikTask
    check decoded.id == task.id
    check decoded.repositoryId == task.repositoryId
    check decoded.taskKind == "test"
    check decoded.name == "suite/case"

  test "an unknown kind, an over-long field and trailing bytes are refused":
    var decoded: DeclareIdentityMessage
    var unknown = encodeDeclareIdentity(repositoryDeclaration())
    unknown[8] = char(2)
    check not decodeDeclareIdentity(unknown, decoded)
    check not decodeDeclareIdentity(
      encodeDeclareIdentity(repositoryDeclaration()) & "x", decoded)
    check not decodeDeclareIdentity(
      encodeDeclareIdentity(taskDeclaration()) & "x", decoded)
    var longRemote = repositoryDeclaration()
    longRemote.canonicalRemote = 'a'.repeat(MaxCanonicalRemoteBytes + 1)
    check not decodeDeclareIdentity(encodeDeclareIdentity(longRemote), decoded)
    var longName = taskDeclaration()
    longName.name = 'n'.repeat(MaxTaskNameBytes + 1)
    check not decodeDeclareIdentity(encodeDeclareIdentity(longName), decoded)
    var longKind = taskDeclaration()
    longKind.taskKind = 'k'.repeat(MaxTaskKindBytes + 1)
    check not decodeDeclareIdentity(encodeDeclareIdentity(longKind), decoded)
    var longId = taskDeclaration()
    longId.id = 'i'.repeat(MaxIdentityIdBytes + 1)
    check not decodeDeclareIdentity(encodeDeclareIdentity(longId), decoded)
    # Truncated: every prefix of a valid payload is refused.
    let whole = encodeDeclareIdentity(taskDeclaration())
    for cut in 0 ..< whole.len:
      check not decodeDeclareIdentity(whole[0 ..< cut], decoded)

  test "kind 60 is known, beside the narrowing kinds 58 and 59":
    # Every kind from 58 to 60 names a message: lease narrowing took 58 and
    # 59 (`ClientNarrowMinor`), and a refusal of them here would close every
    # connection that narrows a lease.
    var kind: RqspMessageKind
    check messageKindFromWire(60'u16, kind)
    check kind == rqDeclareIdentity
    check messageKindFromWire(58'u16, kind)
    check kind == rqLeaseNarrow
    check messageKindFromWire(59'u16, kind)
    check kind == rqDeclareLeasePlan
    # 69 and 70 are `RecordBenchmark` and `BenchmarkRecorded`
    # (`RecordBenchmarkMinor`); 71 is `RunExtensionRow` (`RunExtensionMinor`);
    # the first kind past the last one defined, whichever that is, is refused.
    check messageKindFromWire(69'u16, kind)
    check kind == rqRecordBenchmark
    check messageKindFromWire(70'u16, kind)
    check kind == rqBenchmarkRecorded
    check messageKindFromWire(71'u16, kind)
    check kind == rqRunExtensionRow
    check not messageKindFromWire(uint16(ord(high(RqspMessageKind))) + 1'u16,
      kind)
    check IdentityMinor == 23'u16
    check IdentityMinor == LearnedWidthMinor + 1'u16
    check RqspProtocolMinor >= IdentityMinor

suite "the finish names its task":
  proc finishWith(taskId: string): LeaseFinishedMessage =
    LeaseFinishedMessage(sessionId: sessionId(3), leaseId: leaseId(9),
      finish: succeeded(), diagnostic: okDiagnostic(),
      totals: FinishTotals(known: false), cpuProfile: noCpuProfile(),
      sizing: noFinishSizing(), memoryCap: FinishMemoryCap(present: false),
      taskId: taskId)

  test "no task: no block, the bytes an older daemon reads":
    let bare = encodeLeaseFinished(finishWith(""))
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(bare, decoded) == lfdOk
    check decoded.taskId == ""
    # The totals block is absent altogether: the payload ends with the
    # diagnostic, exactly as a finish from before the block existed.
    var w = writer()
    w.writeU64(3)
    w.writeU64(9)
    w.writeU32(uint32(ord(lfSucceeded)))
    w.writeU32(0)
    w.writeU32(0)
    w.writeU64(0)
    w.writeU32(0)
    w.writeU64(0)
    w.writeU32(0)
    w.writeDiagnostic(okDiagnostic())
    check bare == w.data

  test "a task sets bit 8 and decodes with its id":
    let id = taskId(repositoryId(""), "action", "build/x")
    let bytes = encodeLeaseFinished(finishWith(id))
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(bytes, decoded) == lfdOk
    check decoded.taskId == id
    let bare = encodeLeaseFinished(finishWith(""))
    var r = reader(bytes[bare.len .. ^1])
    var bits: uint32
    check r.readU32(bits)
    check bits == 256'u32

  test "a present bit with an empty or over-long id is refused":
    let bare = encodeLeaseFinished(finishWith(""))
    var empty = writer()
    empty.writeU32(256'u32)
    empty.writeString("")
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(bare & empty.data, decoded) == lfdMalformedPayload
    var long = writer()
    long.writeU32(256'u32)
    long.writeString('i'.repeat(MaxIdentityIdBytes + 1))
    check decodeLeaseFinished(bare & long.data, decoded) == lfdMalformedPayload
    # And the encoder never writes an over-long one.
    let tooLong = encodeLeaseFinished(finishWith('i'.repeat(
      MaxIdentityIdBytes + 1)))
    check tooLong == bare
