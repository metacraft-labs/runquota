## The fleet shipper's pure rules (`runquota_cli_support/fleet_ship`): its
## backoff and its arguments.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The wait after N failures in a row: 5 minutes, doubling, at most an
##   hour, and never less than 5 minutes. Mutations: the cap dropped (8 h
##   after seven failures); no doubling.
## * `--now`, `--backfill-since YYYY-MM-DD` as that UTC midnight, and every
##   malformed form refused: no date, a date that does not exist, another
##   format, a date before 1970, an unknown word. Mutation: the date parsed
##   in local time.
##
## * curl's arguments (`fleet_http.curlArguments`): `-q` first, so no
##   `.curlrc` is read; headers from standard input, never on the command
##   line; the URL last, after `--`; a loopback hub past any proxy; and a
##   pinned request trusts the CA file alone, through `--cacert` AND an
##   empty `--capath`. The `--capath` cannot be caught end to end here: the
##   Nix `curl` has no compiled-in CA directory and reads no `SSL_CERT_DIR`
##   once `--cacert` is given, so a request without it is still refused
##   (measured 2026-12-11); a distribution's `curl` built with a CA
##   directory would consult it. Mutations: `--capath` dropped; `--noproxy`
##   dropped; the URL before the options.
## * Apple's `/usr/bin/curl` is refused for a pinned request on macOS only,
##   and only when pinning (`pinnedCurlRefusal`). Mutation: the check
##   dropped.
##
## NO MOCKS: the module's own procedures.

import std/[options, strutils, unittest]

import runquota_cli_support/fleet_http
import runquota_cli_support/fleet_ship

suite "fleet ship rules":
  test "the backoff doubles from 5 minutes to an hour":
    const minute = 60'i64 * 1000
    check backoffMillis(0) == 5 * minute
    check backoffMillis(1) == 5 * minute
    check backoffMillis(2) == 10 * minute
    check backoffMillis(3) == 20 * minute
    check backoffMillis(4) == 40 * minute
    check backoffMillis(5) == 60 * minute
    check backoffMillis(7) == 60 * minute
    check backoffMillis(1000) == 60 * minute

  test "the arguments":
    var options: ShipOptions
    var error = ""
    check parseShipArgs(["--now"], options, error)
    check options.now
    check options.backfillSince.isNone
    options = ShipOptions()
    check parseShipArgs(["--backfill-since", "2026-12-01"], options, error)
    check options.backfillSince == some(1_796_083_200_000'i64)
    for bad in [@["--backfill-since"], @["--backfill-since", "2026-02-30"],
                @["--backfill-since", "01/12/2026"],
                @["--backfill-since", "1969-12-31"],
                @["--backfill-since", "2026-12-01x"], @["--later"]]:
      checkpoint $bad
      options = ShipOptions()
      error = ""
      check not parseShipArgs(bad, options, error)
      check error.len > 0

  test "curl's arguments pin the authority and read nothing ambient":
    let pinned = curlArguments("https://hub.example:8443/v1/ingest", 300,
      caFile = "/etc/runquota/ca.pem", emptyCaDir = "/tmp/no-ca",
      bodyFile = "/spool/a.zst")
    check pinned[0] == "-q"
    check pinned[^2] == "--"
    check pinned[^1] == "https://hub.example:8443/v1/ingest"
    let cacert = pinned.find("--cacert")
    require cacert >= 0
    check pinned[cacert + 1] == "/etc/runquota/ca.pem"
    let capath = pinned.find("--capath")
    require capath >= 0
    check pinned[capath + 1] == "/tmp/no-ca"
    let header = pinned.find("--header")
    require header >= 0
    check pinned[header + 1] == "@-"
    check "@/spool/a.zst" in pinned
    check "--noproxy" notin pinned
    # No header, and so no token, is ever an argument.
    for arg in pinned:
      check not arg.toLowerAscii.startsWith("authorization")
    let loopback = curlArguments("http://127.0.0.1:9/v1/ingest", 90)
    let noproxy = loopback.find("--noproxy")
    require noproxy >= 0
    check loopback[noproxy + 1] == "*"
    check "--cacert" notin loopback
    check "--capath" notin loopback
    check "--request" notin loopback

  test "Apple's curl is refused for a pinned request on macOS":
    check "Apple" in pinnedCurlRefusal("/usr/bin/curl", "/etc/ca.pem",
      onMacos = true)
    check pinnedCurlRefusal("/nix/store/x-curl-8-bin/bin/curl",
      "/etc/ca.pem", onMacos = true) == ""
    check pinnedCurlRefusal("/usr/bin/curl", "", onMacos = true) == ""
    check pinnedCurlRefusal("/usr/bin/curl", "/etc/ca.pem",
      onMacos = false) == ""
