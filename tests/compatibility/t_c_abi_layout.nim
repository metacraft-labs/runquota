import std/unittest

import runquota_c

import runquota_core
import runquota_client
import runquota_protocol

suite "RunQuota C ABI: the I/O class":
  # The learned I/O class: the C ABI gains an explicit choice. `ioClass` keeps its v1 values (0 normal, 1
  # io-heavy, 2 exclusive-io); OR-ing `RqIoClassDeclared` (0x100) declares
  # it, `normal` included. Without the flag a v1 caller reads as it always
  # did: its class is sent, and a non-normal one is declared (charged).
  proc request(ioClass: uint32): RqResourceRequestV1 =
    RqResourceRequestV1(size: rq_resource_request_v1_size(),
      cpuMilliSlots: 1000, memoryBytes: 1024, ioClass: ioClass)

  test "a v1 value is sent as before, with nobody declaring normal":
    var r = request(0)
    let plain = toResourceRequest(addr r)
    check plain.resources.ioClass == ioNormal
    check plain.width.ioChoice == icNone
    r = request(1)
    check toResourceRequest(addr r).resources.ioClass == ioHeavy

  test "the declared flag declares the class, normal included":
    var r = request(RqIoClassDeclared or 0'u32)
    let declaredNormal = toResourceRequest(addr r)
    check declaredNormal.resources.ioClass == ioNormal
    check declaredNormal.width.ioChoice == icDeclared
    r = request(RqIoClassDeclared or 2'u32)
    let exclusive = toResourceRequest(addr r)
    check exclusive.resources.ioClass == ioExclusive
    check exclusive.width.ioChoice == icDeclared

  test "an unknown class is not sent":
    var r = request(RqIoClassDeclared or 7'u32)
    let unknown = toResourceRequest(addr r)
    check unknown.resources.ioClass == ioNormal
    check unknown.width.ioChoice == icNone

suite "RunQuota C ABI layout":
  test "resource request v1 carries a stable size field":
    check rq_abi_layout_ok()
    check rq_resource_request_v1_size() == uint32(sizeof(RqResourceRequestV1))
    let version = rq_abi_version()
    check version.major == 1'u16
    # Minor 1: `ioClass` carries `RQ_IO_CLASS_DECLARED`. Minor 2:
    # `rq_lease_narrow` and `rq_lease_declare_plan` were added.
    check version.minor == 2'u16

  test "a plan phase is two u32 fields, in that order, unpadded":
    # `rq_lease_declare_plan` reads an array of these that C code laid out,
    # so the size, the field order and the stride are the ABI. Mutation:
    # widening a field or reordering them moves an offset or the size.
    check sizeof(RqLeasePlanPhase) == 8
    var phase: RqLeasePlanPhase
    let base = cast[uint](addr phase)
    check cast[uint](addr phase.cpuMilli) - base == 0'u
    check cast[uint](addr phase.expectedMillis) - base == 4'u
    var two: array[2, RqLeasePlanPhase]
    check cast[uint](addr two[1]) - cast[uint](addr two[0]) == 8'u

  test "status codes keep their v1 numeric values":
    check ord(rqOk) == 0
    check ord(rqErrUnavailable) == 1
    check ord(rqErrUnsupportedVersion) == 2
    check ord(rqErrDenied) == 3
    check ord(rqErrProtocol) == 5
