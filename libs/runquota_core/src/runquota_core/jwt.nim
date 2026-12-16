## Reading a JSON Web Token's parts (RFC 7519) without verifying it: the
## base64url segments (RFC 4648 § 5, no padding), the header's `alg` and
## `kid`, and the claims RunQuota checks of a GitHub Actions OIDC token
## (docs/database.md, "Benchmark records";
## https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/about-security-hardening-with-openid-connect#understanding-the-oidc-token).
##
## THE DAEMON READS, THE HUB VERIFIES. `runquotad` reads the claims to
## refuse a token that has expired, is addressed to another host, or is
## reused, before it writes a record; it never checks the signature, which
## the fleet hub does against GitHub's keys. So nothing here trusts a claim:
## it parses, bounds and reports.
##
## Never raises: a token that does not parse is `parsed = false` with the
## reason.

import std/[json, options, strutils]

type
  JwtParts* = object
    parsed*: bool
    detail*: string
      ## Why not, when `parsed` is false.
    signingInput*: string
      ## `header.payload` as sent: what the signature covers.
    signature*: string
      ## The signature's bytes.
    alg*: string
    kid*: string
    claims*: JsonNode
      ## The payload, a JSON object.

const maxJwtBytes* = 8192
  ## A GitHub Actions OIDC token is about 1.5 KB.

proc base64UrlDecode*(text: string; output: var string): bool =
  ## RFC 4648 § 5 without padding (`=` is refused, as JWS forbids it).
  output = newStringOfCap(text.len * 3 div 4)
  var buffer = 0'u32
  var bits = 0
  for c in text:
    var v: uint32
    case c
    of 'A'..'Z': v = uint32(ord(c) - ord('A'))
    of 'a'..'z': v = uint32(ord(c) - ord('a') + 26)
    of '0'..'9': v = uint32(ord(c) - ord('0') + 52)
    of '-': v = 62
    of '_': v = 63
    else: return false
    buffer = (buffer shl 6) or v
    bits += 6
    if bits >= 8:
      bits -= 8
      output.add(char((buffer shr uint32(bits)) and 0xff'u32))
  # A final group of one character carries no whole byte, and leftover bits
  # must be zero (a canonical encoding).
  if bits >= 6 or (buffer and ((1'u32 shl uint32(bits)) - 1)) != 0:
    return false
  true

proc base64UrlEncode*(data: string): string =
  ## The inverse, for tests and the hub's own key handling.
  const alphabet =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  var buffer = 0'u32
  var bits = 0
  for c in data:
    buffer = (buffer shl 8) or uint32(ord(c))
    bits += 8
    while bits >= 6:
      bits -= 6
      result.add(alphabet[int((buffer shr uint32(bits)) and 63)])
  if bits > 0:
    result.add(alphabet[int((buffer shl uint32(6 - bits)) and 63)])

proc parseJwt*(token: string): JwtParts =
  ## The token's three segments, its header's `alg` and `kid`, and its
  ## claims. Not verified.
  result = JwtParts(parsed: false, claims: newJObject())
  if token.len == 0 or token.len > maxJwtBytes:
    result.detail = "the token is empty or over " & $maxJwtBytes & " bytes"
    return
  let parts = token.split('.')
  if parts.len != 3:
    result.detail = "a token has three dot-separated parts"
    return
  var header, payload, signature: string
  if not base64UrlDecode(parts[0], header) or
      not base64UrlDecode(parts[1], payload) or
      not base64UrlDecode(parts[2], signature):
    result.detail = "a part of the token is not base64url"
    return
  var headerJson, claims: JsonNode
  try:
    headerJson = parseJson(header)
    claims = parseJson(payload)
  except CatchableError:
    result.detail = "the token's header or payload is not JSON"
    return
  if headerJson.kind != JObject or claims.kind != JObject:
    result.detail = "the token's header or payload is not a JSON object"
    return
  if headerJson.hasKey("alg") and headerJson["alg"].kind == JString:
    result.alg = headerJson["alg"].getStr
  if headerJson.hasKey("kid") and headerJson["kid"].kind == JString:
    result.kid = headerJson["kid"].getStr
  result.signingInput = parts[0] & "." & parts[1]
  result.signature = signature
  result.claims = claims
  result.parsed = true

proc stringClaim*(parts: JwtParts; name: string): Option[string] =
  ## A claim that is a JSON string, or none.
  if parts.claims.hasKey(name) and parts.claims[name].kind == JString:
    some(parts.claims[name].getStr)
  else:
    none(string)

proc intClaim*(parts: JwtParts; name: string): Option[int64] =
  ## A claim that is a JSON integer (seconds, for `exp`, `nbf`, `iat`; an
  ## id), or a string of decimal digits (GitHub sends `run_id` and
  ## `repository_id` as strings), or none.
  if not parts.claims.hasKey(name):
    return none(int64)
  let node = parts.claims[name]
  case node.kind
  of JInt:
    some(node.getBiggestInt)
  of JString:
    let text = node.getStr
    if text.len == 0 or text.len > 18 or not text.allCharsInSet(Digits):
      return none(int64)
    some(parseBiggestInt(text))
  else:
    none(int64)

proc audiences*(parts: JwtParts): seq[string] =
  ## `aud`: a string, or an array of strings (RFC 7519 § 4.1.3).
  if not parts.claims.hasKey("aud"):
    return @[]
  let node = parts.claims["aud"]
  case node.kind
  of JString:
    @[node.getStr]
  of JArray:
    var all: seq[string] = @[]
    for item in node:
      if item.kind == JString:
        all.add(item.getStr)
    all
  else:
    @[]

proc attestAudience*(hostId: string): string =
  ## The audience a benchmark job requests its recording token with: it
  ## names the host whose daemon records it, and the hub accepts it only
  ## for that host's records (docs/database.md, "Benchmark records").
  "runquota-hub/attest/" & hostId

const readAudience* = "runquota-hub/read"
  ## The audience of a token that reads `/v1/bench/*`.
