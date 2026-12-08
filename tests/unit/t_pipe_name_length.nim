## A Windows pipe name is bounded in UTF-16 code units, not in bytes.
##
## RAN ON: every host. The bound is the name's own, so `classEndpointProblem`
## and `connectEndpoint`'s length check apply it on every platform (a
## `\\.\pipe\` endpoint on a POSIX host fails its open later, for another
## reason), and this file needs no daemon and no Windows.
##
## `CreateNamedPipeW` and `CreateFileW` take the name as UTF-16, and "the
## entire pipe name string can be up to 256 characters long" counts its
## WCHARs:
## https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createnamedpipea
## Nim strings are UTF-8, so `path.len` counts bytes: a name of 200 Cyrillic
## letters (two bytes each in UTF-8, one code unit each in UTF-16) is 409
## bytes but 209 UTF-16 code units, and Windows accepts it. A character
## outside the Basic Multilingual Plane is four bytes in UTF-8 and a
## surrogate pair, two code units, in UTF-16.
##
## Each case names the mutation that fails it:
##
## * the Cyrillic name is accepted by both checks -- counting bytes
##   (`path.len`, as before) refuses it;
## * at the bound in two-byte characters a name is accepted and one more is
##   refused, naming its length in code units -- counting bytes refuses the
##   first; counting nothing refuses neither;
## * at the bound in surrogate pairs likewise -- counting each pair as one
##   (counting runes, not code units) accepts the overlong name;
## * a `\\?\pipe\` name is bounded the same way, and the refusal says so --
##   a message naming only `\\.\pipe\` fails it.
##
## No mocks: the real checks the client and the daemon call.

import std/[strutils, unittest]
import runquota_ipc

const
  dotPrefix = "\\\\.\\pipe\\"
  questionPrefix = "\\\\?\\pipe\\"
  cyrillic = "ж"       # Ж: 2 bytes in UTF-8, 1 UTF-16 code unit
  supplementary = "\u{1D11E}" # 𝄞: 4 bytes in UTF-8, 2 UTF-16 code units

proc repeated(text: string; count: int): string =
  for _ in 0 ..< count:
    result.add text

proc lengthRefusal(name: string): string =
  ## What `connectEndpoint` raised for `name` when it was a length refusal
  ## (`EndpointPathTooLongError`), else "".
  try:
    discard connectEndpoint(Endpoint(kind: endpointNamedPipe, path: name))
  except EndpointPathTooLongError as error:
    return error.msg
  except CatchableError:
    discard
  ""

suite "a pipe name is bounded in UTF-16 code units":
  test "200 Cyrillic letters fit, though their UTF-8 is 409 bytes":
    let name = dotPrefix & repeated(cyrillic, 200)
    check name.len == 409
    check classEndpointProblem(name, endpointNamedPipe) == ""
    check lengthRefusal(name) == ""

  test "the bound in two-byte characters, and one past it":
    let atBound = dotPrefix & repeated(cyrillic, windowsPipeNameLimit -
      dotPrefix.len)
    let pastBound = atBound & cyrillic
    check classEndpointProblem(atBound, endpointNamedPipe) == ""
    check lengthRefusal(atBound) == ""
    let problem = classEndpointProblem(pastBound, endpointNamedPipe)
    checkpoint problem
    check problem.len > 0
    check "257 UTF-16" in problem
    let refusal = lengthRefusal(pastBound)
    checkpoint refusal
    check "257 UTF-16" in refusal

  test "a character outside the BMP counts as its surrogate pair":
    # 9 + 2 * 123 = 255, then one ASCII letter: 256, the bound.
    let atBound = dotPrefix & "a" & repeated(supplementary, 123)
    # 9 + 2 * 124 = 257: 133 runes, but 257 code units.
    let pastBound = dotPrefix & repeated(supplementary, 124)
    check classEndpointProblem(atBound, endpointNamedPipe) == ""
    check lengthRefusal(atBound) == ""
    check classEndpointProblem(pastBound, endpointNamedPipe) != ""
    check lengthRefusal(pastBound) != ""

  test "a \\\\?\\pipe\\ name is bounded alike, and the refusal names both prefixes":
    let atBound = questionPrefix & repeated(cyrillic, windowsPipeNameLimit -
      questionPrefix.len)
    check lengthRefusal(atBound) == ""
    let refusal = lengthRefusal(atBound & "x")
    checkpoint refusal
    check refusal.len > 0
    check questionPrefix in refusal
    check dotPrefix in refusal
    let problem = classEndpointProblem(atBound & "x", endpointNamedPipe)
    checkpoint problem
    check questionPrefix in problem
