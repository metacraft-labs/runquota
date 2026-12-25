## `runquota status`'s line for a registered VM (`virtualMachineLine`): a
## refused report of the VM's process, while the daemon shows it
## (`unreported_process` in `status --json`), is on the line with the
## process and the refusal; with nothing refused the line names neither.

import std/[json, strutils, unittest]
import runquota_cli_support {.all.}

const Shown = """{"lease_id":7,"name":"vm","shape_cpu_milli":2000,""" &
  """"memory_bytes":1073741824,"charged_cpu_milli":2000,"link":"unlinked",""" &
  """"counted_at":"full_shape"}"""

suite "a VM's status line":
  test "a refused report of its process is on the line, with the refusal":
    let vm = parseJson(Shown)
    vm["unreported_process"] = %*{"process_id": 4242,
      "problem": "vsock CID 9 is already registered to another virtual machine (lease 3)"}
    let line = virtualMachineLine(vm)
    checkpoint line
    check line.startsWith("virtual_machine vm: lease=7 ")
    check line.endsWith(" unreported_process=4242 unreported_problem=" &
      "\"vsock CID 9 is already registered to another virtual machine " &
      "(lease 3)\"")

  test "CONTROL: with nothing refused the line names no process":
    let line = virtualMachineLine(parseJson(Shown))
    checkpoint line
    check line.startsWith("virtual_machine vm: lease=7 ")
    check "unreported" notin line
