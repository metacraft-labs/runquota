## SHA-256 fed in pieces gives the digest of the whole (runquota_core's
## `Sha256`), so a file can be hashed without reading it whole.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The FIPS 180-4 example vectors ("", "abc", the 448-bit message, a
##   million "a"). THE POSITIVE CONTROL for the padding. Mutations: the
##   padding's length test off by one; the length's bytes in the wrong order.
## * Every message of 0 to 200 bytes, split at every point and in 7-byte
##   pieces, gives `sha256Hex` of the whole. Mutation: a pending partial
##   block dropped on `update`.
##
## NO MOCKS: pure computation.

import std/[strutils, unittest]

import runquota_core/sha256

suite "SHA-256 in pieces":
  test "the FIPS 180-4 example vectors":
    check sha256Hex("") ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    var ctx = initSha256()
    let thousand = repeat('a', 1000)
    for _ in 0 ..< 1000:
      ctx.update(thousand)
    check ctx.finishHex() ==
      "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"

  test "any split gives the digest of the whole":
    for n in 0 .. 200:
      var message = newString(n)
      for i in 0 ..< n:
        message[i] = char((i * 31 + n) mod 256)
      let whole = sha256Hex(message)
      for cut in 0 .. n:
        var ctx = initSha256()
        ctx.update(message.toOpenArray(0, cut - 1))
        ctx.update(message.toOpenArray(cut, n - 1))
        checkpoint $n & " cut at " & $cut
        check ctx.finishHex() == whole
      var pieces = initSha256()
      var i = 0
      while i < n:
        pieces.update(message.toOpenArray(i, min(i + 7, n) - 1))
        i += 7
      check pieces.finishHex() == whole
