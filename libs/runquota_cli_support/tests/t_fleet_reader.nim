## The local rules of `runquota stats --fleet` (`fleet_reader`), checked
## before any hub is asked: where the hub is and whether its URL may carry
## a token, the reader token file, and the values the hub would refuse.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * An `https://` hub, and `http://` on a loopback address, are accepted.
##   THE POSITIVE CONTROL.
## * `http://` anywhere else is refused, including addresses that only look
##   like loopback (`127.0.0.1.example.com`, `localhost.example.com`, a
##   userinfo of `127.0.0.1@`). Mutation: the scheme check dropped, or a
##   prefix match on the host.
## * A token file others may read or write is refused; a missing file, an
##   empty one and one holding two lines are refused; a 0600 file is read.
##   Mutation: the permission check dropped.
## * A `--host` that is not a fleet name, and a key, hardware id or
##   repository past the hub's bounds, are usage errors here rather than a
##   hub refusal reported as an unreachable hub.
##
## NO MOCKS: real files with real modes; no hub is contacted.

import std/[os, strutils, tempfiles, unittest]

import runquota_cli_support/fleet_reader
import runquota_cli_support/stats

suite "stats --fleet, before the hub is asked":
  var dir = ""
  setup:
    dir = createTempDir("rq_fleet_reader_", "")
  teardown:
    delEnv(fleetHubEnv)
    removeDir(dir)

  test "which hub URLs may carry a token":
    for (url, accepted) in [
        ("https://hub.example.com", true),
        ("https://hub.example.com/", true),
        ("http://127.0.0.1:8080", true),
        ("http://localhost:8080", true),
        ("http://[::1]:8080", true),
        ("http://hub.example.com", false),
        ("http://127.0.0.1.example.com", false),
        ("http://localhost.example.com:8080", false),
        ("http://127.0.0.1@hub.example.com", false),
        ("ftp://127.0.0.1", false),
        ("hub.example.com", false)]:
      putEnv(fleetHubEnv, url)
      var hub, error = ""
      checkpoint url
      check fleetHub(hub, error) == accepted
      if accepted:
        check not hub.endsWith("/")
      else:
        check error.len > 0

  when defined(posix):
    test "the reader token file":
      let path = dir / "fleet-reader-token"
      var token, error = ""
      check not readReaderToken(path, token, error)
      check "no reader token" in error
      writeFile(path, "rqfr_" & repeat("a", 64) & "\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite})
      check readReaderToken(path, token, error)
      check token == "rqfr_" & repeat("a", 64)
      for loose in [{fpUserRead, fpUserWrite, fpGroupRead},
                    {fpUserRead, fpUserWrite, fpOthersRead},
                    {fpUserRead, fpUserWrite, fpOthersWrite}]:
        setFilePermissions(path, loose)
        check not readReaderToken(path, token, error)
        check "chmod 600" in error
      setFilePermissions(path, {fpUserRead, fpUserWrite})
      for bad in ["", "\n", "one\ntwo\n"]:
        writeFile(path, bad)
        check not readReaderToken(path, token, error)

  test "values the hub would refuse are usage errors here":
    var options = StatsOptions(verb: svTop, fleet: true, limit: 20)
    check fleetOptionsProblem(options) == ""
    options.hosts = @["build-1.office"]
    check fleetOptionsProblem(options) == ""
    for host in ["my box", "-dash", "", repeat("h", 129), "a/b"]:
      options.hosts = @[host]
      check fleetOptionsProblem(options).len > 0
    options.hosts = @[]
    options.statsKey = repeat("k", 4097)
    check fleetOptionsProblem(options).len > 0
    options.statsKey = repeat("k", 4096)
    check fleetOptionsProblem(options) == ""
    options.repository = repeat("r", 2049)
    check fleetOptionsProblem(options).len > 0
    options.repository = ""
    options.hardware = repeat("h", 2049)
    check fleetOptionsProblem(options).len > 0
