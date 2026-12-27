## The daemon refuses a lease label that is not valid UTF-8.
##
## WHY: `runquota leases --json` writes each label into a JSON string as it
## came. One label with a byte that is not UTF-8 made the WHOLE listing,
## every other user's leases included, unreadable for a reader that decodes
## strictly (Python's `json`), while the command still exited 0. So one
## client could blind every tool on the host. The rule (`label_text`):
## RFC 3629, so an overlong form, a surrogate and a code point above U+10FFFF
## are refused too, which `std/unicode.validateUtf8` would let through.
##
## Each case runs against a real private `runquotad`. Each has a NEGATIVE
## CONTROL: a valid non-ASCII label on the same path is granted and listed.
##
## * `a_label_that_is_not_utf8_is_refused_wherever_a_request_names_one`:
##   through the client library, each bad label is refused on RequestLease,
##   OfferCandidates (that candidate only; a good one in the same batch is
##   granted), RequestSubLease (as `denied`, which the client takes as
##   final) and RegisterVirtualMachine (its name, which becomes the label,
##   and its label). The listing taken while the controls are held decodes
##   strictly and carries their labels. Fails if any one site is unguarded,
##   or guarded with a check that accepts surrogates or overlong forms.
## * `acquire_is_refused_before_its_command_runs_with_or_without_a_parent`:
##   the shipped CLI's `acquire --label BAD -- touch` exits 1 and never runs
##   its command, alone and as the child of a `runquota run` (a sub-lease),
##   where it must not say it falls back to a host lease.
##
## NO MOCKS. The built `runquotad` runs on a private socket in a scratch
## `0700` directory (`tests/support/private_daemon_fixture`).

import ../support/reasoned_skip

when defined(posix):
  import std/[os, osproc, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    MiB = 1024'u64 * 1024'u64
    # Invalid, each for its own reason: stray bytes (the reported case), a
    # surrogate, an overlong form, a code point above U+10FFFF, a cut-off
    # sequence. The middle three pass `std/unicode.validateUtf8`.
    BadLabels = ["bad\xFF\xFElabel", "x\xED\xA0\x80", "ab\xE0\x80\xAF",
                 "\xF4\x90\x80\x80", "cut\xE2\x82"]
    Good = "\xC3\xA9tude \xE2\x82\xAC \xF0\x9D\x84\x9E"
    Rule = "must be valid UTF-8"

  proc strictUtf8(s: string): bool =
    ## The test's own strict decoder, independent of `label_text`: the
    ## code point by bit arithmetic, then the shortest form, no surrogate,
    ## at most U+10FFFF.
    var i = 0
    while i < s.len:
      let b = ord(s[i])
      if b < 0x80:
        inc i
        continue
      var n = 0
      var cp = 0
      var least = 0
      if (b and 0xE0) == 0xC0:
        n = 1
        cp = b and 0x1F
        least = 0x80
      elif (b and 0xF0) == 0xE0:
        n = 2
        cp = b and 0x0F
        least = 0x800
      elif (b and 0xF8) == 0xF0:
        n = 3
        cp = b and 0x07
        least = 0x10000
      else:
        return false
      if i + n >= s.len:
        return false
      for k in 1 .. n:
        let c = ord(s[i + k])
        if (c and 0xC0) != 0x80:
          return false
        cp = (cp shl 6) or (c and 0x3F)
      if cp < least or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
        return false
      i += n + 1
    true

  type
    Fixture = object
      root, socket: string
      env: StringTableRef
      daemon: Process

  proc startFixture(tag: string): Fixture =
    result.root = scratchDir(tag)
    result.socket = result.root / "rq.sock"
    result.env = privateEnv(result.socket)
    let args = daemonArgs(result.root, result.socket,
      ["--cpu-milli", "4000", "--memory-bytes", $(4096'u64 * MiB)])
    result.daemon = launchOwned(result.root, result.socket, result.env, args,
      what = "the private daemon")
    # The client library finds the daemon as the CLI does.
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", result.socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    delEnv("RUNQUOTA_SESSION")
    delEnv("RUNQUOTA_SESSION_PRIORITY")
    delEnv("RUNQUOTA_PARENT_LEASE")

  proc stopFixture(fixture: var Fixture) =
    stopOwned(fixture.daemon)

  proc request(label: string; milli = 1000'u32): ResourceRequest =
    resourceRequest(label, milliCpu(milli), bytes(64'u64 * MiB))

  proc releaseWhenGranted(session: var RunQuotaSession;
                          one: OfferedLease): bool =
    ## Releases the candidate's lease once it is granted (at once, or by a
    ## later GrantNext); false when no grant arrives.
    if one.lease.active:
      var granted = one.lease
      granted.release()
      return true
    for _ in 0 ..< 300:
      for grant in session.pollNextGrant():
        if grant.clientCandidateId == one.clientCandidateId and
            grant.lease.active:
          var granted = grant.lease
          granted.release()
          return true
      sleep(10)
    false

  template refusal(client, body: untyped): (
      DiagnosticCode, string) =
    ## The code and message of the refusal `body` raised, or `diagOk`.
    var outcome = (diagOk, "")
    try:
      body
    except RunQuotaClientError:
      outcome = (client.lastDiagnostic.code, client.lastDiagnostic.message)
    outcome

  suite "lease_label_utf8":
    test "a_label_that_is_not_utf8_is_refused_wherever_a_request_names_one":
      var fixture = startFixture("lease-label-utf8")
      try:
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("utf8-labels", "1")
        var parent = session.requestLease(request("parent", 2000))
        prerequisite parent.active, "the parent lease was not granted"
        let vmShape = resourceVector(milliCpu(1000'u32), bytes(64'u64 * MiB))
        for bad in BadLabels:
          # RequestLease.
          let (leaseCode, leaseText) = refusal(client):
            var lease = session.requestLease(request(bad))
            lease.release()
          check leaseCode == diagInvalidArgument
          check ("a lease label " & Rule) in leaseText
          check bad notin leaseText
          # OfferCandidates: the bad candidate only.
          let offered = session.offerCandidates([toCandidate(1'u64,
            request(bad)), toCandidate(2'u64, request(Good))])
          check offered.len == 2
          for one in offered:
            if one.clientCandidateId == 1'u64:
              check one.diagnostic.code == diagInvalidArgument
              check ("a lease label " & Rule) in one.diagnostic.message
              check not one.lease.active
              check not one.queued
            else:
              # CONTROL: the good candidate of the same batch.
              check one.lease.active or one.queued
              let released = session.releaseWhenGranted(one)
              check released
          # RequestSubLease: final (`denied`), never "the parent is unusable".
          let (subCode, subText) = refusal(client):
            var child = session.requestSubLeaseWaiting(
              parent.parentLeaseReference(), bad, "", milliCpu(1000'u32),
              milliCpu(1000'u32), bytes(16'u64 * MiB), maxPolls = 50)
            child.release()
          check subCode == diagDenied
          check ("a lease label " & Rule) in subText
          # RegisterVirtualMachine: the name, then the label.
          let (nameCode, nameText) = refusal(client):
            discard session.registerVirtualMachineWaiting(bad, "", vmShape,
              maxPolls = 50)
          check nameCode == diagInvalidArgument
          check ("a virtual machine name " & Rule) in nameText
          let (vmLabelCode, vmLabelText) = refusal(client):
            discard session.registerVirtualMachineWaiting("vm-utf8", bad,
              vmShape, maxPolls = 50)
          check vmLabelCode == diagInvalidArgument
          check ("a lease label " & Rule) in vmLabelText
        # CONTROLS, held while the listing is read: a sub-lease and a VM
        # with valid non-ASCII text.
        var child = session.requestSubLeaseWaiting(
          parent.parentLeaseReference(), Good, "", milliCpu(1000'u32),
          milliCpu(1000'u32), bytes(16'u64 * MiB), maxPolls = 50)
        check child.active
        var vm = session.registerVirtualMachineWaiting("vm-\xC3\xA9", "",
          vmShape, maxPolls = 50)
        check vm.active
        let (code, listing) = cli(fixture.env, ["leases", "--json"])
        check code == 0
        check strictUtf8(listing)
        check Good in listing
        check "vm vm-\xC3\xA9" in listing
        check "\xFF" notin listing
        # Anti-vacuity: the decoder does refuse what the daemon now refuses.
        for bad in BadLabels:
          check not strictUtf8("{\"label\":\"" & bad & "\"}")
        # Every lease the session holds is released before it closes: the
        # daemon refuses to close a session that still owns leases.
        vm.release()
        child.release()
        parent.release()
        session.closeSession()
      finally:
        stopFixture(fixture)

    test "acquire_is_refused_before_its_command_runs_with_or_without_a_parent":
      var fixture = startFixture("lease-label-utf8-cli")
      try:
        let marker = fixture.root / "ran"
        let touch = "touch '" & marker & "'"
        proc alone(label: string): seq[string] =
          @["acquire", "--cpu", "1000", "--mem", "64MiB", "--label", label,
            "--", "/bin/sh", "-c", touch]
        proc underRun(label: string): seq[string] =
          @["run", "--stats-key", "t-lease-label-utf8/outer", "--mem",
            "128MiB", "--", cliPath(), "acquire", "--cpu", "1000", "--mem",
            "16MiB", "--label", label, "--", "/bin/sh", "-c", touch]
        for bad in ["bad\xFF\xFElabel", "x\xED\xA0\x80"]:
          let (code, output) = cli(fixture.env, alone(bad))
          check code == 1
          check Rule in output
          check not fileExists(marker)
          let (nestedCode, nestedOutput) = cli(fixture.env, underRun(bad))
          check nestedCode != 0
          check Rule in nestedOutput
          check "taking a host lease" notin nestedOutput
          check "cannot be used" notin nestedOutput
          check not fileExists(marker)
        # CONTROL: the same two forms with a valid non-ASCII label.
        for args in [alone(Good), underRun(Good)]:
          let (code, output) = cli(fixture.env, args)
          check code == 0
          if code != 0: echo output
          check fileExists(marker)
          removeFile(marker)
      finally:
        stopFixture(fixture)
else:
  platformUnavailable("t_lease_label_utf8", "Linux and macOS",
    "the cases drive /bin/sh steps against a private Unix-socket daemon; " &
    "the daemon's label check itself is platform-neutral")
