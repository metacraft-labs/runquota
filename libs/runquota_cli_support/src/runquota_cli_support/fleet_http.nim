## One request to the fleet hub, through the system's `curl`: the read API's
## GETs (`fleet_reader`) and the shipper's POSTs (`fleet_ship`).
##
## WHY CURL. The `runquota` binary wraps every leased command, and linking a
## TLS library into it would load that library at every start, so it links
## none; it runs `curl` for the request.
##
## THE TOKEN NEVER REACHES A COMMAND LINE OR A FILE. Every header, the
## bearer token's included, goes to curl on its standard input (`--header
## @-`), never in its arguments, which any local user can read, and never in
## a file.
##
## NOTHING OUTSIDE THIS REQUEST STEERS IT. `-q` first, so curl reads no
## `.curlrc` (whose options could write the token to a trace file or move
## the body); a loopback `http` hub is reached directly, never through a
## proxy `http_proxy` names, since the token travels unencrypted there.
##
## A PINNED CERTIFICATE AUTHORITY. With `caFile`, curl trusts that file
## alone: `--cacert` names it, and `--capath` names an empty directory, so
## neither the system's bundle nor a CA directory compiled into curl can
## vouch for the hub. A certificate any other authority issued for the
## hub's name is refused.
##
## NOT APPLE'S CURL. macOS's `/usr/bin/curl` falls back to the system
## keychain when a certificate fails against `--cacert`, so with it any
## authority the keychain trusts (an MDM-installed one included) could
## vouch for the hub. A pinned request refuses to run it; the Nix modules
## put a store curl first on the shipper's PATH.

import std/[os, osproc, streams, strutils, tempfiles, uri]

const curlTimeoutSeconds* = 90
  ## A read's bound; a POST of an artifact passes its own.

type
  FleetReply* = object
    reached*: bool
      ## Whether a hub answered at all.
    httpStatus*: int
    body*: string
    failure*: string
      ## Why no hub answered, or what curl said.
    retryAfterSeconds*: int
      ## The answer's `Retry-After` in seconds (RFC 9110, 10.2.3); 0 when it
      ## has none, gives a date, or this curl cannot report it.

proc isLoopbackHttp*(url: string): bool =
  ## `http://` to a loopback address, without user information: the only
  ## plain-HTTP hub accepted. The host is the parsed one, after any `@`.
  let u = parseUri(url)
  u.scheme == "http" and '@' notin url and u.hostname in ["127.0.0.1",
    "localhost", "::1", "[::1]"]

proc readTokenFile*(path, what, hint: string; token: var string;
                    error: var string): bool =
  ## A bearer token kept in a file: exactly one token, and on POSIX refused
  ## when its group or others may read or write it, as `ssh` refuses a
  ## readable key. `what` names it and `hint` says how to get one, in the
  ## error.
  if not fileExists(path):
    error = "no " & what & " at " & path & ": " & hint
    return false
  when defined(posix):
    let perms = getFilePermissions(path)
    if perms * {fpGroupRead, fpGroupWrite, fpOthersRead,
                fpOthersWrite} != {}:
      error = "the " & what & " " & path & " may be read by others; " &
        "chmod 600 it"
      return false
  try:
    token = readFile(path).strip()
  except IOError as e:
    error = "the " & what & " " & path & " could not be read: " & e.msg
    return false
  if token.len == 0 or '\n' in token or '\r' in token:
    error = "the " & what & " " & path & " is not one token"
    return false
  true

const retryMarker = "--runquota-retry-after:"
  ## What `--write-out` prints before the `Retry-After` header's value
  ## (`%header{retry-after}`, curl 7.84 and later). A curl that does not
  ## know the variable prints something that is not a number there, which
  ## reads as no header.
const statusMarker = "--runquota-http-status:"
  ## What `--write-out` prints after the body, then the HTTP status; the
  ## last occurrence is curl's. No control character in it: it travels on
  ## curl's command line, which Windows passes as one string.

proc curlArguments*(url: string; timeoutSeconds: int; caFile = "";
                    emptyCaDir = ""; bodyFile = ""): seq[string] =
  ## curl's whole command line for one request, the headers excepted (they
  ## go on its standard input). With `caFile`, `emptyCaDir` must name an
  ## empty directory only this process can write. Options:
  ## https://curl.se/docs/manpage.html
  result = @["-q", "--silent", "--show-error", "--max-time",
    $timeoutSeconds, "--proto", "=https,http", "--header", "@-",
    "--write-out", retryMarker & "%header{retry-after}" & statusMarker &
      "%{http_code}"]
  if isLoopbackHttp(url):
    result.add(["--noproxy", "*"])
  if caFile.len > 0:
    result.add(["--cacert", caFile, "--capath", emptyCaDir])
    when defined(windows):
      # Windows' curl uses Schannel, which by default refuses a certificate
      # whose revocation it cannot check, as a private authority without a
      # CRL distribution point is; check it where it can be checked.
      result.add("--ssl-revoke-best-effort")
  if bodyFile.len > 0:
    result.add(["--request", "POST", "--data-binary", "@" & bodyFile])
  result.add(["--", url])

proc readToEnd*(s: Stream): string =
  ## Everything `s` yields until its end. Not `streams.readAll`, which stops
  ## at the first read shorter than its buffer: on a pipe that is not the
  ## end, and curl's body and the status line `--write-out` prints after it
  ## can arrive in two reads (they did, on Windows).
  var buffer: array[4096, char]
  while true:
    let n = s.readData(addr buffer[0], buffer.len)
    if n <= 0:
      break
    let at = result.len
    result.setLen(at + n)
    copyMem(addr result[at], addr buffer[0], n)

proc pinnedCurlRefusal*(curl, caFile: string; onMacos: bool): string =
  ## Why `curl` (resolved, symbolic links followed) cannot make a pinned
  ## request, or "": on macOS, Apple's `/usr/bin/curl` falls back to the
  ## system keychain when a certificate fails against `--cacert`.
  if onMacos and caFile.len > 0 and curl == "/usr/bin/curl":
    return "the curl on PATH is Apple's (" & curl & "), which trusts the " &
      "system keychain beyond --cacert, so it cannot pin the hub's " &
      "authority: put another curl first on PATH"
  ""

proc locateCurl(): string =
  ## The `curl` to run, symbolic links followed; "" when there is none.
  ## On Windows, the system's (`%SystemRoot%\System32\curl.exe`, Windows
  ## 10 and later) first, then `curl.exe` on PATH, NEVER the current
  ## directory and never a `.cmd` or `.bat`: `findExe` would take either,
  ## and a repository the user runs `runquota stats --fleet` in could then
  ## plant one and read the token from its standard input.
  when defined(windows):
    let system = getEnv("SystemRoot") / "System32" / "curl.exe"
    if getEnv("SystemRoot").len > 0 and fileExists(system):
      return system
    for dir in getEnv("PATH").split(PathSep):
      if dir.len == 0 or dir == ".":
        continue
      let candidate = dir / "curl.exe"
      if fileExists(candidate):
        return candidate
    ""
  else:
    # On POSIX `findExe` searches PATH only, not the current directory.
    findExe("curl")

proc fleetRequest*(url: string; headers: openArray[string];
                   bodyFile = ""; caFile = "";
                   timeoutSeconds = curlTimeoutSeconds): FleetReply =
  ## One request through `curl`: a GET, or a POST of `bodyFile`'s bytes when
  ## it is set. `headers` are whole header lines (`Name: value`), sent on
  ## curl's standard input. The body and the HTTP status come back; a curl
  ## failure (no hub, TLS, timeout) is `reached = false`.
  let curl = locateCurl()
  if curl.len == 0:
    return FleetReply(failure: "curl could not be started: no curl on PATH")
  let refusal = pinnedCurlRefusal(curl, caFile, onMacos = defined(macosx))
  if refusal.len > 0:
    return FleetReply(failure: refusal)
  var emptyCaDir = ""
  if caFile.len > 0:
    try:
      emptyCaDir = createTempDir("runquota_no_ca_", "")
      # Ours alone: nobody may plant an authority in it during the request.
      setFilePermissions(emptyCaDir, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError as e:
      return FleetReply(failure: "could not make an empty CA directory: " &
        e.msg)
  defer:
    if emptyCaDir.len > 0:
      try: removeDir(emptyCaDir)
      except OSError: discard
  let args = curlArguments(url, timeoutSeconds, caFile, emptyCaDir, bodyFile)
  var process: Process
  try:
    process = startProcess(curl, args = args, options = {})
  except OSError as e:
    return FleetReply(failure: "curl could not be started: " & e.msg)
  try:
    let input = process.inputStream
    for header in headers:
      input.write(header & "\n")
    input.close()
    # curl's own messages go to stderr and never into the body. They are
    # short (`--silent --show-error`), so reading stdout first cannot fill
    # the stderr pipe.
    let output = readToEnd(process.outputStream)
    let messages = readToEnd(process.errorStream)
    let code = process.waitForExit()
    let at = output.rfind(statusMarker)
    # What curl said, bounded: it is kept in the store as the last error.
    let said = messages.strip()
    let saidTail = said[max(0, said.len - 300) .. ^1]
    if code != 0:
      return FleetReply(failure: "curl failed (exit " & $code & "): " &
        saidTail)
    if at < 0:
      # What curl did print, so the failure explains itself: its length and
      # its last bytes, escaped.
      let tail = output[max(0, output.len - 160) .. ^1]
      return FleetReply(failure: "curl printed no status (" & $output.len &
        " bytes on stdout, ending " & tail.escape & "; stderr " &
        saidTail.escape & ")")
    var status = 0
    try:
      status = parseInt(output[at + statusMarker.len .. ^1].strip())
    except ValueError:
      return FleetReply(failure: "curl reported no HTTP status")
    # The retry marker is the last one before the status marker.
    let retryAt = output.rfind(retryMarker, last = at)
    var retryAfter = 0
    if retryAt >= 0:
      try:
        retryAfter = max(0, parseInt(output[retryAt + retryMarker.len ..< at].
          strip()))
      except ValueError:
        retryAfter = 0
    FleetReply(reached: status != 0, httpStatus: status,
      body: output[0 ..< (if retryAt >= 0: retryAt else: at)],
      retryAfterSeconds: retryAfter,
      failure: if status == 0: "the hub did not answer" else: "")
  finally:
    process.close()
