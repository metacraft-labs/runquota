## GitHub Actions OIDC tokens made by the tests: RSA keys from `openssl`,
## the JWKS document the hub fetches through a `file://` URL, and RS256
## signatures (RFC 7515), so the hub's real verification runs against keys
## the test controls.

import std/[json, os, osproc, strutils]

import runquota_core/jwt

proc openssl*(args: openArray[string]): string =
  let (output, code) = execCmdEx(quoteShellCommand(@["openssl"] & @args))
  doAssert code == 0, output
  output

proc newKey*(dir, name: string): string =
  ## A fresh 2048-bit RSA private key file.
  result = dir / name & ".pem"
  discard openssl(["genpkey", "-algorithm", "RSA", "-pkeyopt",
    "rsa_keygen_bits:2048", "-out", result])

proc modulusOf*(keyPath: string): string =
  ## The key's modulus as a JWK `n`.
  let line = openssl(["rsa", "-in", keyPath, "-noout", "-modulus"]).strip()
  base64UrlEncode(parseHexStr(line.split('=')[1]))

proc writeJwks*(path: string; keys: openArray[(string, string)]) =
  ## A JWKS document of (kid, key file) pairs.
  var all = newJArray()
  for (kid, keyPath) in keys:
    all.add(%*{"kty": "RSA", "kid": kid, "alg": "RS256", "use": "sig",
      "n": modulusOf(keyPath), "e": "AQAB"})
  writeFile(path, $(%*{"keys": all}))

proc sign*(dir, keyPath, kid: string; claims: JsonNode): string =
  ## A compact JWS of `claims`, signed RS256 with `keyPath` under `kid`.
  let input = base64UrlEncode($(%*{"alg": "RS256", "kid": kid,
    "typ": "JWT"})) & "." & base64UrlEncode($claims)
  writeFile(dir / "input", input)
  discard openssl(["dgst", "-sha256", "-sign", keyPath, "-out",
    dir / "signature", dir / "input"])
  input & "." & base64UrlEncode(readFile(dir / "signature"))

proc with*(claims: JsonNode; key: string; value: JsonNode): JsonNode =
  ## `claims` with one claim replaced.
  result = claims.copy
  result[key] = value
