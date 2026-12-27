## A virtual machine's lease-file entry whose name is not UTF-8 does not
## bind (`vm_records.validVmEntryName`).
##
## Decision pinned: a restored VM's name reaches `runquota status --json` as
## it is, so an entry an older daemon wrote with a name that is not UTF-8
## must not decode; its lease is then recharged as a plain lease. An entry
## with a valid non-ASCII name still decodes; a row whose name is not UTF-8
## is not written.
## NO MOCKS: pure functions over the entry's bytes.

import std/[strutils, unittest]

import runquota_protocol
import runquota_daemon/vm_records

proc entryNamed(name: string): string =
  ## A well-formed entry for `name`: built from a valid name of the same
  ## length, then its name bytes replaced, so only the name differs.
  let row = VirtualMachineRow(name: repeat('a', name.len),
    shapeCpuMilli: 2000'u32, linkKind: vmLinkVsock, vsockCid: 7'u32)
  result = encodeVmEntry(row)
  doAssert result.len > name.len, "the control entry was not encoded"
  for i in 0 ..< name.len:
    result[1 + i] = name[i]

suite "vm_entry_name_utf8":
  test "an entry with a valid non-ASCII name decodes (control)":
    var row = VirtualMachineRow()
    check decodeVmEntry(entryNamed("vm-\xC3\xA9t\xC3\xA9"), row)
    check row.name == "vm-\xC3\xA9t\xC3\xA9"
    check row.vsockCid == 7'u32

  test "an entry whose name is not UTF-8 does not decode (mutation: drop the UTF-8 check)":
    for bad in ["vm-\xC3", "vm-\xFFx", "\xC0\xAFvm", "vm-\xED\xA0\x80"]:
      var row = VirtualMachineRow()
      check not decodeVmEntry(entryNamed(bad), row)
      check row.name == ""

  test "a row whose name is not UTF-8 is not written either":
    let row = VirtualMachineRow(name: "vm-\xC3", shapeCpuMilli: 2000'u32,
      linkKind: vmLinkVsock, vsockCid: 7'u32)
    check encodeVmEntry(row) == ""
