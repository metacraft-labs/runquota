## Reading a JSON Web Token without verifying it (`runquota_core/jwt`):
## what the daemon checks of a benchmark job's OIDC token before it writes
## a record, and what the hub reads before it verifies one.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * base64url round-trips every byte value and every length mod 3, and a
##   padded, non-alphabet or non-canonical segment is refused. Mutation:
##   the leftover-bits check dropped (two encodings of one value).
## * A token's header `alg` and `kid`, its claims and its signing input are
##   read; `aud` as a string or an array; integer claims as JSON integers or
##   decimal strings (GitHub sends ids as strings), and nothing else.
## * Not two parts, not base64url, not JSON, not an object, or past the
##   size bound: not parsed, with a reason.
##
## NO MOCKS: the module under test and std/json.

import std/[json, options, strutils, unittest]

import runquota_core/jwt

proc segment(node: JsonNode): string = base64UrlEncode($node)

proc token(header, claims: JsonNode; signature = "sig-bytes"): string =
  segment(header) & "." & segment(claims) & "." & base64UrlEncode(signature)

suite "base64url":
  test "round-trips every byte and every length":
    var all = ""
    for b in 0 .. 255:
      all.add(char(b))
    for n in 0 .. 7:
      let data = all[0 ..< 249 + n]
      var back = ""
      check base64UrlDecode(base64UrlEncode(data), back)
      check back == data
    check base64UrlEncode("\xfb\xff") == "-_8"

  test "padding, other characters and non-canonical endings are refused":
    var out1 = ""
    check not base64UrlDecode("YQ==", out1)
    check not base64UrlDecode("Y+8", out1)
    check not base64UrlDecode("Y/8", out1)
    check not base64UrlDecode("Y", out1)
    # "YR" decodes to "a" only with its leftover bits zero ("YQ").
    check base64UrlDecode("YQ", out1) and out1 == "a"
    check not base64UrlDecode("YR", out1)

suite "a token's parts":
  test "header, claims and signing input":
    let t = token(%*{"alg": "RS256", "kid": "k1"}, %*{
      "aud": "runquota-hub/attest/host-1", "exp": 1700000300,
      "repository_id": "123456", "jti": "j-1", "event_name": "push"})
    let parts = parseJwt(t)
    check parts.parsed
    check parts.alg == "RS256"
    check parts.kid == "k1"
    check parts.signature == "sig-bytes"
    check parts.signingInput == t.rsplit('.', 1)[0]
    check parts.audiences == @["runquota-hub/attest/host-1"]
    check parts.intClaim("exp") == some(1700000300'i64)
    check parts.intClaim("repository_id") == some(123456'i64)
    check parts.stringClaim("jti") == some("j-1")
    check parts.stringClaim("exp").isNone
    check parts.intClaim("event_name").isNone
    check parts.intClaim("missing").isNone
    check attestAudience("host-1") == "runquota-hub/attest/host-1"

  test "aud as an array; ids that are not plain digits":
    let parts = parseJwt(token(%*{"alg": "RS256"}, %*{
      "aud": ["a", 7, "b"], "run_id": "-5", "run_attempt": "1e3",
      "big": "1234567890123456789"}))
    check parts.parsed
    check parts.audiences == @["a", "b"]
    check parts.intClaim("run_id").isNone
    check parts.intClaim("run_attempt").isNone
    check parts.intClaim("big").isNone

  test "malformed tokens are not parsed, with a reason":
    let good = token(%*{"alg": "RS256"}, %*{"jti": "j"})
    for bad in ["", "a.b", good & ".x", "a.b.c",
                base64UrlEncode("not json") & "." & segment(%*{}) & ".x",
                segment(%*[1]) & "." & segment(%*{}) & ".eA",
                'x'.repeat(maxJwtBytes + 1)]:
      let parts = parseJwt(bad)
      check not parts.parsed
      check parts.detail.len > 0
