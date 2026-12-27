## What the host daemon keeps about each registered virtual machine, beside
## the lease that holds the VM's shape (`RegisterVirtualMachine`).
##
## The lease is the accounting: its memory is the VM's RAM, held for the
## lease's life, and its CPU charge is what `vmCpuCharge` says -- the VM's
## whole shape until a guest daemon links, then what the guest reports its
## leases hold. This row is what the charge is computed from and what
## `runquota status --json` shows. It lives exactly as long as its lease:
## whatever removes the lease removes the row (`removeLeaseFromTable`).

import runquota_codec
import runquota_protocol
import ./label_text

type
  VirtualMachineRow* = object
    leaseId*: uint64
    name*: string
    ownerKey*: string
    shapeCpuMilli*: uint32
    memoryBytes*: uint64
    started*: bool
      ## `VirtualMachineStarted` arrived: the lease watches the VM process.
    processId*: uint64
      ## The VM's process as last ACCEPTED (`VirtualMachineStarted`).
    unreportedProcessId*: uint64
      ## A process of this VM whose report the daemon REFUSED (0: none since
      ## the last accepted one). Its holder keeps the lease and watches that
      ## process itself; `processId` may name one that has exited.
    unreportedProblem*: string
      ## Why that report was refused.
    restarts*: uint64
      ## How many times the VM was restarted in place (a new hypervisor
      ## process reported for the same registration).
    linkKind*: VmLinkKind
    vsockCid*: uint32
    linkId*: uint64
      ## The link connection attached now; 0 when none.
    linkedAtMillis*: int64
    lastReportAtMillis*: int64
    reports*: uint64
    linksAttached*: uint64
      ## How many times a guest link was attached, so a link that keeps
      ## dropping is visible.
    guestVersion*: string
    guestName*: string
    guestBudgetCpuMilli*: uint32
    guestBudgetMemoryBytes*: uint64
    guestGrantedCpuMilli*: uint32
    guestUsedPresent*: bool
    guestUsedCpuMilli*: uint32
    guestPressurePresent*: bool
    guestCpuSomePermille*: uint32
    lastSequence*: uint64

proc linked*(row: VirtualMachineRow): bool =
  row.linkId != 0'u64

proc chargeMilli*(row: VirtualMachineRow): uint32 =
  vmCpuCharge(row.shapeCpuMilli, row.linked, row.guestGrantedCpuMilli,
    row.guestUsedPresent, row.guestUsedCpuMilli)

proc vmCapabilityText*(row: VirtualMachineRow): string =
  ## The capability line for a VM the host cannot see into, or "" when it is
  ## linked. AN UNLINKED VM IS A GAP IN WHAT THE HOST KNOWS, and is said so.
  if row.linked:
    ""
  elif not row.started:
    "not started yet: counted at its full shape (" & $row.shapeCpuMilli &
      "m CPU)"
  elif row.linkKind == vmLinkNone:
    "no link address: counted at its full shape (" & $row.shapeCpuMilli &
      "m CPU); its guest daemon cannot report what it uses"
  else:
    "no guest daemon link: counted at its full shape (" &
      $row.shapeCpuMilli & "m CPU) until its guest daemon links"

proc virtualMachineJson*(row: VirtualMachineRow; nowMillis: int64;
                         leaseState: string; ownerUid: string;
                         chargedMilli: uint32): string =
  ## `chargedMilli` is what the lease charges the ledger NOW, read from the
  ## lease rather than recomputed, so the figure shown is the one admission
  ## uses.
  let capability = row.vmCapabilityText
  "{\"name\":" & jsonEscape(row.name) &
    ",\"lease_id\":" & $row.leaseId &
    ",\"lease_state\":" & jsonEscape(leaseState) &
    ",\"owner_uid\":" & ownerUid &
    ",\"shape_cpu_milli\":" & $row.shapeCpuMilli &
    ",\"memory_bytes\":" & $row.memoryBytes &
    ",\"charged_cpu_milli\":" & $chargedMilli &
    ",\"started\":" & $row.started &
    ",\"process_id\":" & $row.processId &
    # ONLY WHEN THERE IS ONE: no null and no empty object, so a reader that
      # compares the row exactly sees no change while nothing was refused.
    (if row.unreportedProcessId == 0'u64: ""
      else: ",\"unreported_process\":{\"process_id\":" &
        $row.unreportedProcessId & ",\"problem\":" &
        jsonEscape(row.unreportedProblem) & "}") &
    ",\"restarts\":" & $row.restarts &
    ",\"link_kind\":" & jsonEscape(
      case row.linkKind
    of vmLinkNone: "none"
    of vmLinkVsock: "vsock") &
    ",\"vsock_cid\":" & $row.vsockCid &
    ",\"link\":" & jsonEscape(if row.linked: "linked" else: "unlinked") &
    ",\"counted_at\":" &
      jsonEscape(if row.linked: "guest-use" else: "full-shape") &
    ",\"links_attached\":" & $row.linksAttached &
    ",\"reports\":" & $row.reports &
    ",\"last_report_age_millis\":" &
      (if row.lastReportAtMillis == 0'i64: "null"
        else: $(max(0'i64, nowMillis - row.lastReportAtMillis))) &
    ",\"guest\":{\"version\":" & jsonEscape(row.guestVersion) &
      ",\"name\":" & jsonEscape(row.guestName) &
      ",\"budget_cpu_milli\":" & $row.guestBudgetCpuMilli &
      ",\"budget_memory_bytes\":" & $row.guestBudgetMemoryBytes &
      ",\"granted_cpu_milli\":" & $row.guestGrantedCpuMilli &
      ",\"used_cpu_milli\":" &
        (if row.guestUsedPresent: $row.guestUsedCpuMilli else: "null") &
      ",\"cpu_some_permille\":" &
        (if row.guestPressurePresent: $row.guestCpuSomePermille
          else: "null") & "}" &
    ",\"capability\":" &
      (if capability.len == 0: "null" else: jsonEscape(capability)) &
    "}"

# ---------------------------------------------------------------------------
# The VM's entry in its lease's record (kind 2 of the lease file's entry list)
#
# What a restarted daemon needs to rebuild this row and let the guest link
# again. Little-endian, no padding: name length u8 (1..64), the name (no
# control characters), shape_cpu_milli u32, link_kind u8 (0 none, 1 vsock),
# vsock_cid u32 (0 with no link; 3..0xFFFFFFFE for vsock), restarts u32 --
# at most 78 bytes. Memory, process, start stamp, label and session are in
# the record itself. The link and the guest's reports are NOT stored: a
# reloaded VM starts unlinked, at its full shape, and its guest links again
# by its CID. A daemon without this entry -- an older file, an entry left
# out, or an earlier release that rewrote the record -- charges the VM as
# any lease at its recorded charge, which is the full shape, and no link
# attaches to it.

const
  EntryVirtualMachine* = 2'u16
    ## The lease-file entry kind of a VM's row (`encodeVmEntry`).

const
  VmEntryMaxName = 64
  VmEntryFixed = 1 + 4 + 1 + 4 + 4

func putU32(s: var string; v: uint32) =
  for i in 0 .. 3: s.add char((v shr (8 * i)) and 0xFF'u32)

func getU32(s: string; at: int): uint32 =
  for i in 0 .. 3: result = result or (uint32(ord(s[at + i])) shl (8 * i))

func validVmEntryName(name: string): bool =
  if name.len < 1 or name.len > VmEntryMaxName: return false
  for c in name:
    if ord(c) < 0x20 or ord(c) == 0x7F: return false
  # A NAME THAT IS NOT UTF-8 is not used: restored, it would reach `runquota
  # status --json` as it is (`virtualMachineJson`), unreadable for strict
  # readers. A file an older daemon wrote may hold one, taken before VM names
  # were checked; its entry then does not bind, and the lease is recharged
  # as a plain lease with its label repaired (`label_text`).
  firstInvalidUtf8Byte(name) < 0

func validCid(kind: VmLinkKind; cid: uint32): bool =
  case kind
  of vmLinkNone: cid == 0'u32
  of vmLinkVsock: cid >= 3'u32 and cid <= 0xFFFF_FFFE'u32

func encodeVmEntry*(row: VirtualMachineRow): string =
  ## "" when the row cannot be stored (a name the registry would not accept);
  ## the caller then stores no entry, and a reload charges the full shape.
  if not validVmEntryName(row.name) or not validCid(row.linkKind, row.vsockCid):
    return ""
  result = newStringOfCap(VmEntryFixed + row.name.len)
  result.add char(row.name.len)
  result.add row.name
  result.putU32 row.shapeCpuMilli
  result.add char(ord(row.linkKind))
  result.putU32 row.vsockCid
  result.putU32 uint32(min(row.restarts, uint64(high(uint32))))

func decodeVmEntry*(bytes: string; row: var VirtualMachineRow): bool =
  ## False on a wrong length or value; `row` is then unchanged. Only the
  ## stored fields are set; the link fields stay at "not linked".
  if bytes.len < 1 + VmEntryFixed: return false
  let n = ord(bytes[0])
  if bytes.len != n + VmEntryFixed: return false # VmEntryFixed holds the length byte
  let name = bytes[1 .. n]
  if not validVmEntryName(name): return false
  var at = 1 + n
  let shape = getU32(bytes, at); at += 4
  let k = ord(bytes[at]); at += 1
  if k notin {ord(vmLinkNone), ord(vmLinkVsock)}: return false
  let kind = VmLinkKind(k)
  let cid = getU32(bytes, at); at += 4
  if not validCid(kind, cid): return false
  let restarts = getU32(bytes, at)
  row.name = name
  row.shapeCpuMilli = shape
  row.linkKind = kind
  row.vsockCid = cid
  row.restarts = uint64(restarts)
  row.linkId = 0'u64
  true
