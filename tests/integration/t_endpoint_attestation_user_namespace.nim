## A CLIENT IN A USER NAMESPACE THAT CANNOT NAME THE DAEMON'S ACCOUNT REACHES
## THE ENDPOINT ONLY THROUGH AN ATTESTATION MADE OUTSIDE IT.
##
## Inside a user namespace that maps neither the daemon's account nor its
## group, every host account reads as the kernel's overflow id (65534), the
## endpoint's included, so the ordinary owner check refuses the host endpoint.
## Whatever creates the namespace runs its namespace-creating command under
## `runquota endpoint attest [--fd] -- <command>` outside it: the verb checks
## the endpoint as an ordinary client would, and executes the command with
## `RUNQUOTA_ENDPOINT_ATTESTED` (the socket's path and its `st_dev:st_ino`)
## and, with `--fd`, an inherited `O_PATH` descriptor of the socket file
## itself, never of a directory. Every other descriptor and variable the
## caller gave is passed on unchanged, and a refused endpoint still runs the
## command, without the attestation. The client accepts the endpoint
## only when the socket it can reach is that object.
##
## THE NAMESPACES ARE REAL. The daemon is this test's own `runquotad` in a
## private directory, under the HOST policy: its owner is this test's uid and
## its group the directory's own (as in
## `t_host_endpoint_restart_over_stale_socket`), so nothing touches the host
## endpoint. The client is the shipped `runquota run` started under
## `unshare --user` with no map written, so every host id, this test's own
## included, reads as 65534 -- the condition of a sandbox that maps only its
## own user, with the daemon's account outside it. The kernel still checks
## access against the real ids, so the connect itself succeeds. Every case
## runs under `RUNQUOTA_STRICT=1`, where a refused endpoint exits 1 instead of
## running the command unleased.
##
## Where a case needs to replace what the client sees at the endpoint path,
## it does so the way a sandbox could: an outer
## `unshare --user --map-root-user --mount` bind-mounts another socket over
## the attested path (or over its directory), and the client runs in an inner
## `unshare --user` with no map, which keeps the outer mount namespace.
##
## THE NO-DIRECTORY-DESCRIPTOR CHECK uses this test binary itself as the
## namespace's first process (`ProbeEnvVar`): it lists `/proc/self/fd` and
## reports the kind of each entry. Its negative control hands it a directory
## descriptor and requires the listing to show it.
##
## No mocks: the built `runquotad` and `runquota`, `unshare(1)`, `mount(8)`,
## real sockets and the kernel's own namespaces. Linux only. On a host that
## does not allow unprivileged user namespaces every case FAILS, naming the
## missing prerequisite (`user_namespaces.userNamespaceUnavailable`).

import ../support/reasoned_skip

when not defined(linux):
  platformUnavailable("t_endpoint_attestation_user_namespace", "Linux",
    "user namespaces and O_PATH descriptors are Linux's")
else:
  import std/[algorithm, os, osproc, posix, streams, strtabs, strutils,
    unittest]
  import std/net

  import private_daemon_fixture
  import pinned_cpu_pressure
  import host_true_command
  import user_namespaces
  import daemon_binary

  const
    ProbeEnvVar = "RQ_ATTEST_TEST_PROBE"
      ## Set to `fds`: this binary lists its descriptors and exits.
    AttestedVar = "RUNQUOTA_ENDPOINT_ATTESTED"
    DbusSocket = "/run/dbus/system_bus_socket"
      ## A root-owned host socket every Linux desktop and most servers have:
      ## the foreign socket of the overmount cases.

  var oPath {.importc: "O_PATH", header: "<fcntl.h>".}: cint
  var oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

  if getEnv(ProbeEnvVar) == "fds":
    # THE NAMESPACE'S FIRST PROCESS, as the attesting creator starts it. One
    # line per open descriptor: `<n> dir|socket|other`. Read before anything
    # else in this process opens a file, so only inherited ones are listed
    # (and the directory `walkDir` itself opens, which is close-on-exec and
    # reported apart).
    var listed: seq[string]
    for kind, entry in walkDir("/proc/self/fd", relative = true):
      listed.add entry
    for entry in listed:
      let fd = try: parseInt(entry) except ValueError: -1
      if fd < 0: continue
      var info: Stat
      if fstat(cint(fd), info) != 0:
        continue # the listing's own directory descriptor, now closed
      let flags = fcntl(cint(fd), F_GETFD)
      let what =
        if S_ISDIR(info.st_mode): "dir"
        elif S_ISSOCK(info.st_mode): "socket"
        else: "other"
      echo entry, " ", what, " ", (if (flags and FD_CLOEXEC) != 0: "cloexec"
        else: "inherited")
    echo "var=", getEnv(AttestedVar, "unset")
    echo "mark=", getEnv("RQ_ATTEST_TEST_MARK", "unset")
    quit(0)

  let unshareExe = findExe("unshare")
  let mountExe = findExe("mount")
  let shExe = "/bin/sh"
  let overflowUid = try: readFile("/proc/sys/kernel/overflowuid").strip()
                    except IOError: "65534"

  type Ran = tuple[code: int; output, errors: string]

  proc runSplit(command: seq[string]; env: StringTableRef): Ran =
    ## Runs `command` to completion with its standard output and standard
    ## error apart: the verb's contract is about which of the two it writes.
    ## Every output here is a few lines, far below a pipe's buffer.
    let p = startProcess(command[0], args = command[1 .. ^1], env = env,
      options = {})
    defer: p.close()
    let code = p.waitForExit(120_000)
    result = (code, p.outputStream.readAll(), p.errorStream.readAll())

  proc inodeOf(path: string): tuple[device, inode: uint64] =
    var info: Stat
    if stat(path.cstring, info) == 0:
      result = (uint64(info.st_dev), uint64(info.st_ino))

  # ------------------------------------------------------------------
  # The daemon: host policy, this uid, the directory's group, 0750.
  # ------------------------------------------------------------------
  let root = scratchDir("rqat")
  let endpointDir = root / "ep"
  createDir(endpointDir)
  setFilePermissions(endpointDir, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec})
  let socketPath = endpointDir / "d.sock"
  var dirInfo: Stat
  doAssert lstat(endpointDir.cstring, dirInfo) == 0
  let env = cleanEnvironment()
  env.del(AttestedVar)
  env["RUNQUOTA_ENDPOINT_OWNER_UID"] = $getuid()
  env["RUNQUOTA_ENDPOINT_GROUP"] = $int64(dirInfo.st_gid)
  env["RUNQUOTA_SOCKET"] = socketPath
  env["RUNQUOTA_MEMORY_CAP"] = "none"
  env["RUNQUOTA_STRICT"] = "1"

  var daemon: Process
  proc startDaemon(): bool =
    daemon = launch(root, socketPath, env, pinnedCpuPressureArgs(root))
    awaitSocket(daemon, socketPath)

  proc withEnv(changes: openArray[(string, string)]): StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for k, v in env: result[k] = v
    for (k, v) in changes:
      if v.len == 0: result.del(k) else: result[k] = v

  proc withEnvOf(base: StringTableRef;
                 changes: openArray[(string, string)]): StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for k, v in base: result[k] = v
    for (k, v) in changes: result[k] = v

  proc client(): seq[string] =
    ## The launcher under test: `runquota run --verbose -- true`.
    @[cliPath(), "run", "--verbose", "--width", "1", "--", trueCommand()]

  proc unmapped(command: seq[string]): seq[string] =
    ## `command` in a new user namespace with no map written.
    @[unshareExe, "--user", "--"] & command

  proc attestFd(command: seq[string]): seq[string] =
    ## `runquota endpoint attest --fd -- <command>`: the verb keeps the
    ## socket descriptor open and runs `command` with it and the variable.
    @[cliPath(), "endpoint", "attest", "--fd", "--"] & command

  proc report(ran: Ran): string =
    "exit " & $ran.code & "\nstdout:\n" & ran.output & "\nstderr:\n" &
      ran.errors

  proc fdSet(listing: string): seq[string] =
    ## The `<n> <kind> inherited` lines of the probe's listing, sorted.
    for line in listing.splitLines():
      if line.endsWith(" inherited"): result.add line
    result.sort()

  proc printVar(): seq[string] =
    ## A command that prints what it was given as the attestation.
    @[shExe, "-c", "printf 'var=%s\\n' \"${" & AttestedVar & "-unset}\""]

  proc pathAttestation(): string =
    ## The value `runquota endpoint attest -- <command>` gives its command
    ## without `--fd`: the path form, which a creator that cannot keep a
    ## descriptor open exports itself.
    let ran = runSplit(@[cliPath(), "endpoint", "attest", "--"] & printVar(),
      env)
    checkpoint "attest: " & report(ran)
    let line = ran.output.strip()
    if ran.code != 0 or not line.startsWith("var=") or line == "var=unset":
      return ""
    line["var=".len .. ^1]

  proc trusted(ran: Ran; via: string): bool =
    ## The client passed, and said it trusted the endpoint by the
    ## attestation `via` its descriptor (`"inherited descriptor "`, a prefix,
    ## since the number is the verb's) or its path (`"path)"`).
    let (device, inode) = inodeOf(socketPath)
    ran.code == 0 and ("runquota run: trusting " & socketPath &
      " by the attestation from outside this user namespace (socket " &
      $device & ":" & $inode & ", via " & via) in ran.errors

  proc addedDescriptors(direct, wrapped: string): seq[string] =
    ## The inherited descriptors the wrapped run has and the direct one does
    ## not: what the verb added. The caller's own (this process may itself
    ## have inherited sockets from its session) are in both.
    let before = fdSet(direct)
    for line in fdSet(wrapped):
      if line notin before: result.add line

  proc shQuote(s: string): string = quoteShell(s)

  let nsProblem = userNamespaceUnavailable(["--mount"])

  template whenNamespaces(body: untyped) =
    if nsProblem.len > 0:
      checkpoint "MISSING PREREQUISITE: " & nsProblem
      fail()
    else:
      body

  try:
    suite "endpoint attestation in a user namespace":
      prerequisite startDaemon(),
        daemon.startupContext("the daemon did not bind " & socketPath)

      test "without --fd the verb gives the command the path form":
        let value = pathAttestation()
        let (device, inode) = inodeOf(socketPath)
        check value == "path=" & socketPath & ";sockid=" & $device & ":" &
          $inode

      test "the exec form keeps every descriptor and variable and adds one socket":
        # A descriptor and a variable of the caller's own, which must reach
        # the command unchanged, and a stale attestation, which must not.
        let extra = posix.open("/dev/null", O_RDONLY)
        prerequisite extra >= 0, "cannot open /dev/null"
        var direct, wrapped: Ran
        try:
          let probe = withEnv({ProbeEnvVar: "fds",
            "RQ_ATTEST_TEST_MARK": "kept", AttestedVar: "fd=9;path=/stale"})
          direct = runSplit(@[getAppFilename()], probe)
          wrapped = runSplit(@[cliPath(), "endpoint", "attest", "--fd", "--",
            getAppFilename()], probe)
        finally:
          discard posix.close(extra)
        checkpoint "direct: " & report(direct)
        checkpoint "wrapped: " & report(wrapped)
        check direct.code == 0 and wrapped.code == 0
        check ($extra & " other inherited") in direct.output
        let before = fdSet(direct.output)
        let after = fdSet(wrapped.output)
        var added, lost: seq[string]
        for line in after:
          if line notin before: added.add line
        for line in before:
          if line notin after: lost.add line
        check lost.len == 0
        check added.len == 1
        check added.len == 1 and added[0].endsWith(" socket inherited")
        check "mark=kept" in wrapped.output
        let (device, inode) = inodeOf(socketPath)
        if added.len == 1:
          let fd = added[0].splitWhitespace()[0]
          check ("var=fd=" & fd & ";path=" & socketPath & ";sockid=" &
            $device & ":" & $inode) in wrapped.output
        check "/stale" notin wrapped.output

      test "the verb's descriptor is above the standard streams when they are closed":
        # Standard input and output closed, so the lowest free numbers are 0
        # and 1: the verb must still hand on a descriptor numbered 3 or more.
        let inner = "exec 1>&2; exec " & quoteShellCommand(@[getAppFilename()])
        let outer = "exec 0<&- 1>&-; exec " & quoteShellCommand(@[cliPath(),
          "endpoint", "attest", "--fd", "--", shExe, "-c", inner])
        let ran = runSplit(@[shExe, "-c", outer], withEnv({ProbeEnvVar: "fds"}))
        checkpoint report(ran)
        check ran.code == 0
        var fd = -1
        for line in ran.errors.splitLines():
          if line.startsWith("var=fd="):
            fd = try: parseInt(line["var=fd=".len ..< line.find(';')])
                 except ValueError: -1
        check fd >= 3
        check ($fd & " socket inherited") in ran.errors

      test "an attestation naming a standard stream is refused":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let ran = runSplit(unmapped(client()),
            withEnv({AttestedVar: "fd=1;" & value}))
          checkpoint report(ran)
          check ran.code == 1
          check "trusting" notin ran.errors

      test "the exec form passes the command's exit status through":
        let ran = runSplit(@[cliPath(), "endpoint", "attest", "--fd", "--",
          shExe, "-c", "exit 42"], env)
        checkpoint report(ran)
        check ran.code == 42

      test "a command that is not found exits 127, one that cannot run 126":
        let missing = runSplit(@[cliPath(), "endpoint", "attest", "--",
          root / "no-such-command"], env)
        checkpoint report(missing)
        check missing.code == 127
        let plain = root / "not-executable"
        writeFile(plain, "#!/bin/sh\nexit 0\n")
        setFilePermissions(plain, {fpUserRead, fpUserWrite})
        defer: removeFile(plain)
        let cannot = runSplit(@[cliPath(), "endpoint", "attest", "--", plain],
          env)
        checkpoint report(cannot)
        check cannot.code == 126

      test "no command is a usage error":
        for args in [@["endpoint", "attest", "--fd"],
                     @["endpoint", "attest", "--fd", "--"],
                     @["endpoint", "attest"]]:
          let ran = runSplit(@[cliPath()] & args, env)
          checkpoint report(ran)
          check ran.code == 2
          check ran.output.len == 0

      test "a refusal still runs the command, without the attestation":
        # Owned by another account than the configured one, and absent. Both
        # with a stale attestation the caller set, which must be removed.
        let foreign = withEnv({AttestedVar: "fd=9;path=/stale",
          "RUNQUOTA_ENDPOINT_OWNER_UID": $(int(getuid()) + 1)})
        let absent = withEnv({AttestedVar: "fd=9;path=/stale",
          "RUNQUOTA_SOCKET": root / "absent" / "d.sock"})
        for (what, cases) in [("foreign-owned", foreign), ("absent", absent)]:
          let probe = withEnvOf(cases, {ProbeEnvVar: "fds"})
          let direct = runSplit(@[getAppFilename()], probe)
          let ran = runSplit(@[cliPath(), "endpoint", "attest", "--fd", "--",
            getAppFilename()], probe)
          checkpoint what & ": " & report(ran)
          check ran.code == 0
          check "var=unset" in ran.output
          # No descriptor was added: the verb opened none.
          check addedDescriptors(direct.output, ran.output).len == 0
          check "runquota endpoint attest: not attesting " in ran.errors
          check "; running the command without an attestation" in ran.errors
        let refusal = runSplit(@[cliPath(), "endpoint", "attest", "--", shExe,
          "-c", "true"], foreign)
        checkpoint "foreign reason: " & report(refusal)
        check refusal.code == 0
        check ("refusing a path owned by uid " & $getuid()) in refusal.errors
        # The client then refuses under strict, as without the verb.
        whenNamespaces:
          let strict = runSplit(@[cliPath(), "endpoint", "attest", "--fd",
            "--"] & unmapped(client()), absent)
          checkpoint "strict client: " & report(strict)
          check strict.code == 1
          check "trusting" notin strict.errors

      test "with no attestation the client is refused (negative control)":
        whenNamespaces:
          let ran = runSplit(unmapped(client()), env)
          checkpoint report(ran)
          check ran.code == 1
          check "RUNQUOTA_STRICT is set" in ran.errors
          check "refusing a path owned by uid " & overflowUid in ran.errors

      test "the refusal names the user namespace, its check and both remedies":
        # The owner check's own words ("a path owned by uid 65534") read as a
        # broken host. The cause is the namespace, and only a change outside
        # it helps, so the strict refusal and the warning both say so, on
        # their one line. Attesting is named first: it keeps the sandbox,
        # which is usually there on purpose. Mutation: a hint left empty for an untrusted
        # endpoint turns both checks red.
        proc explained(ran: Ran): bool =
          for line in ran.errors.splitLines():
            if "cannot use the RunQuota daemon at " & socketPath in line:
              return "user namespace" in line and
                "/proc/self/uid_map" in line and "PrivateTmp" in line and
                "runquota endpoint attest" in line and
                "remove the setting where its isolation is not needed" in
                  line and
                # Present first: `find` gives -1 for a phrase that is missing,
                  # which would pass the order check.
                "Attest the socket" in line and
                line.find("Attest the socket") < line.find("remove the setting")
        whenNamespaces:
          let strict = runSplit(unmapped(client()), env)
          checkpoint report(strict)
          check strict.code == 1
          check explained(strict)
          let warned = runSplit(unmapped(client()),
            withEnv({"RUNQUOTA_STRICT": ""}))
          checkpoint report(warned)
          check warned.code == 0
          check explained(warned)

      test "a wrong owner outside such a namespace gets no namespace hint":
        # The control: the same refusal where every account can be named is
        # a real mismatch, and blaming a namespace would mislead. So is one
        # in a namespace that maps the owner it reads.
        let foreign = $(int64(getuid()) + 1)
        let plain = runSplit(client(),
          withEnv({"RUNQUOTA_ENDPOINT_OWNER_UID": foreign}))
        checkpoint report(plain)
        check plain.code == 1
        check "refusing a path owned by uid " & $getuid() in plain.errors
        check "user namespace" notin plain.errors
        whenNamespaces:
          let mapped = runSplit(@[unshareExe, "--user", "--map-current-user",
            "--"] & client(), withEnv({"RUNQUOTA_ENDPOINT_OWNER_UID": foreign}))
          checkpoint report(mapped)
          check mapped.code == 1
          check "refusing a path owned by uid " & $getuid() in mapped.errors
          check "user namespace" notin mapped.errors

      test "attested with the verb's descriptor, the client passes":
        whenNamespaces:
          let ran = runSplit(attestFd(unmapped(client())), env)
          checkpoint report(ran)
          check trusted(ran, "inherited descriptor ")

      test "attested by path, the client passes":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let ran = runSplit(unmapped(client()),
            withEnv({AttestedVar: value}))
          checkpoint report(ran)
          check trusted(ran, "path)")

      test "no directory descriptor reaches the namespace's first process":
        whenNamespaces:
          let probe = withEnv({ProbeEnvVar: "fds"})
          let direct = runSplit(unmapped(@[getAppFilename()]), probe)
          let ran = runSplit(attestFd(unmapped(@[getAppFilename()])), probe)
          checkpoint "direct: " & report(direct)
          checkpoint report(ran)
          check ran.code == 0
          # None is a directory, whatever else this process inherited.
          var dirs = 0
          for line in ran.output.splitLines():
            let fields = line.splitWhitespace()
            if fields.len == 3 and fields[2] == "inherited" and
                fields[1] == "dir":
              inc dirs
          check dirs == 0
          # And the verb added exactly one descriptor: the socket's.
          let added = addedDescriptors(direct.output, ran.output)
          check added.len == 1
          check added.len == 1 and added[0].endsWith(" socket inherited")

      test "negative control: a directory descriptor handed in is seen":
        whenNamespaces:
          # Not close-on-exec, so it reaches the verb and everything it runs.
          let dirFd = posix.open(root.cstring, O_RDONLY or oDirectory)
          prerequisite dirFd >= 0, "cannot open " & root
          var ran: Ran
          try:
            ran = runSplit(attestFd(unmapped(@[getAppFilename()])),
              withEnv({ProbeEnvVar: "fds"}))
          finally:
            discard posix.close(dirFd)
          checkpoint report(ran)
          check ran.code == 0
          check ($dirFd & " dir inherited") in ran.output

      test "a closed descriptor is refused":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let ran = runSplit(unmapped(client()),
            withEnv({AttestedVar: "fd=250;" & value}))
          checkpoint report(ran)
          check ran.code == 1
          check "trusting" notin ran.errors

      test "a descriptor number reused for another socket is refused":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          # Another socket of this user, with the endpoint's own mode, so
          # only its identity differs.
          let other = root / "other.sock"
          var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
          listener.bindUnix(other)
          listener.listen()
          setFilePermissions(other, {fpUserRead, fpUserWrite, fpGroupRead,
            fpGroupWrite})
          let otherFd = posix.open(other.cstring, oPath)
          prerequisite otherFd >= 0, "cannot open " & other
          var ran: Ran
          try:
            ran = runSplit(unmapped(client()),
              withEnv({AttestedVar: "fd=" & $otherFd & ";" & value}))
          finally:
            discard posix.close(otherFd)
            listener.close()
            removeFile(other)
          checkpoint report(ran)
          check ran.code == 1
          check "trusting" notin ran.errors

      test "malformed attestations are refused as a whole":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let (device, inode) = inodeOf(socketPath)
          let sockid = "sockid=" & $device & ":" & $inode
          let good = "path=" & socketPath
          # An unknown key, a repeated key, no sockid, a raw ';' and a raw
          # '=' in the path, a socket name of '..', and another endpoint
          # than this client's.
          let malformed = [value & ";x=1", value & ";" & sockid, good,
            "path=" & endpointDir & "/d;s.sock;" & sockid,
            "path=" & endpointDir & "/d=s.sock;" & sockid,
            "path=" & endpointDir & "/..;" & sockid,
            "path=" & endpointDir & "/other.sock;" & sockid]
          for bad in malformed:
            let ran = runSplit(unmapped(client()),
              withEnv({AttestedVar: bad}))
            checkpoint "value " & bad & ": " & report(ran)
            check ran.code == 1
            check "trusting" notin ran.errors

      test "a directory of the test user's own named by RUNQUOTA_SOCKET is refused":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let mine = root / "mine"
          createDir(mine)
          setFilePermissions(mine, {fpUserRead, fpUserWrite, fpUserExec,
            fpGroupRead, fpGroupExec})
          let impostor = mine / "d.sock"
          var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
          listener.bindUnix(impostor)
          listener.listen()
          setFilePermissions(impostor, {fpUserRead, fpUserWrite,
            fpGroupRead, fpGroupWrite})
          var ran: Ran
          try:
            ran = runSplit(unmapped(client()), withEnv({AttestedVar: value,
              "RUNQUOTA_SOCKET": impostor}))
          finally:
            listener.close()
            removeDir(mine)
          checkpoint report(ran)
          check ran.code == 1
          check "trusting" notin ran.errors

      test "a namespace that maps the configured owner ignores the attestation":
        whenNamespaces:
          # Mapped to itself: the ordinary check reads the real owner and
          # passes, and the attestation is not what the client relied on.
          let same = runSplit(attestFd(@[unshareExe, "--user",
            "--map-current-user", "--"] & client()), env)
          checkpoint report(same)
          check same.code == 0
          check "trusting" notin same.errors
          # Mapped to root: the ordinary check reads uid 0 and refuses, and
          # the attestation does not change that.
          let rooted = runSplit(attestFd(@[unshareExe, "--user",
            "--map-root-user", "--"] & client()), env)
          checkpoint report(rooted)
          check rooted.code == 1
          check "trusting" notin rooted.errors
          check "refusing a path owned by uid 0" in rooted.errors

      test "a namespace mapping 65534 to a real account is refused":
        whenNamespaces:
          # The spec's case: this test's uid mapped to 65534, so the endpoint
          # reads 65534 but names an account.
          let mapped = runSplit(attestFd(@[unshareExe, "--user",
            "--map-user=65534", "--"] & client()), env)
          checkpoint report(mapped)
          check mapped.code == 1
          check "trusting" notin mapped.errors

      test "rule 3 alone: a socket reading 65534 through a map is refused":
        whenNamespaces:
          # The same namespace, with a client configured for an owner and a
          # group the namespace does not map (uid 0, gid 0), so that rule 2
          # passes and the socket's owner, read as 65534 THROUGH the map, is
          # the only thing left to refuse it.
          let value = pathAttestation()
          check value.len > 0
          let elsewhere = withEnv({AttestedVar: value,
            "RUNQUOTA_ENDPOINT_OWNER_UID": "0", "RUNQUOTA_ENDPOINT_GROUP": "0"})
          let mapped = runSplit(@[unshareExe, "--user", "--map-user=65534",
            "--"] & client(), elsewhere)
          checkpoint report(mapped)
          check mapped.code == 1
          check "trusting" notin mapped.errors
          # Control: the same client without the map is accepted, so it is
          # the map that refused it.
          let control = runSplit(unmapped(client()), elsewhere)
          checkpoint "control: " & report(control)
          check trusted(control, "path)")

      test "a sandbox that bind-mounts only the genuine socket passes by path":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let keep = root / "keep"
          writeFile(keep, "")
          defer: removeFile(keep)
          # The socket kept aside, the endpoint directory replaced by a
          # tmpfs of the sandbox's own, and only the socket bound back in.
          let script = "set -e; " &
            shQuote(mountExe) & " --bind " & shQuote(socketPath) & " " &
              shQuote(keep) & "; " &
            shQuote(mountExe) & " -t tmpfs -o mode=0755 tmpfs " &
              shQuote(endpointDir) & "; " &
            ": > " & shQuote(socketPath) & "; " &
            shQuote(mountExe) & " --bind " & shQuote(keep) & " " &
              shQuote(socketPath) & "; " &
            "exec " & quoteShellCommand(unmapped(client()))
          let ran = runSplit(@[unshareExe, "--user", "--map-root-user",
            "--mount", "--", shExe, "-c", script],
            withEnv({AttestedVar: value}))
          checkpoint report(ran)
          check trusted(ran, "path)")

      test "an overmounted foreign socket: the descriptor still reaches the daemon":
        whenNamespaces:
          prerequisite inodeOf(DbusSocket).inode != 0,
            "PREREQUISITE MISSING: no " & DbusSocket & " on this host"
          let foreign = inodeOf(DbusSocket)
          let script = "set -e; " &
            shQuote(mountExe) & " --bind " & shQuote(DbusSocket) & " " &
              shQuote(socketPath) & "; " &
            "stat -L -c 'over=%d:%i' " & shQuote(socketPath) & " >&2; " &
            "exec " & quoteShellCommand(unmapped(client()))
          let ran = runSplit(attestFd(@[unshareExe, "--user",
            "--map-root-user", "--mount", "--", shExe, "-c", script]), env)
          checkpoint report(ran)
          # The overmount took effect: the path names the foreign socket.
          check ("over=" & $foreign.device & ":" & $foreign.inode) in
            ran.errors
          check trusted(ran, "inherited descriptor ")

      test "an overmounted foreign socket is refused in the path form":
        whenNamespaces:
          prerequisite inodeOf(DbusSocket).inode != 0,
            "PREREQUISITE MISSING: no " & DbusSocket & " on this host"
          let value = pathAttestation()
          check value.len > 0
          let foreign = inodeOf(DbusSocket)
          # A single-file bind mount over the socket in the genuine directory.
          let overSocket = "set -e; " &
            shQuote(mountExe) & " --bind " & shQuote(DbusSocket) & " " &
              shQuote(socketPath) & "; " &
            "stat -L -c 'over=%d:%i' " & shQuote(socketPath) & " >&2; " &
            "exec " & quoteShellCommand(unmapped(client()))
          let single = runSplit(@[unshareExe, "--user", "--map-root-user",
            "--mount", "--", shExe, "-c", overSocket],
            withEnv({AttestedVar: value}))
          checkpoint "single-file: " & report(single)
          check ("over=" & $foreign.device & ":" & $foreign.inode) in
            single.errors
          check single.code == 1
          check "trusting" notin single.errors
          # A directory holding the foreign socket under the socket's name,
          # mounted over the endpoint directory.
          let foreignDir = root / "foreign"
          createDir(foreignDir)
          writeFile(foreignDir / "d.sock", "")
          defer: removeDir(foreignDir)
          let overDir = "set -e; " &
            shQuote(mountExe) & " --bind " & shQuote(DbusSocket) & " " &
              shQuote(foreignDir / "d.sock") & "; " &
            shQuote(mountExe) & " --rbind " & shQuote(foreignDir) & " " &
              shQuote(endpointDir) & "; " &
            "stat -L -c 'over=%d:%i' " & shQuote(socketPath) & " >&2; " &
            "exec " & quoteShellCommand(unmapped(client()))
          let directory = runSplit(@[unshareExe, "--user", "--map-root-user",
            "--mount", "--", shExe, "-c", overDir],
            withEnv({AttestedVar: value}))
          checkpoint "directory: " & report(directory)
          check ("over=" & $foreign.device & ":" & $foreign.inode) in
            directory.errors
          check directory.code == 1
          check "trusting" notin directory.errors

      test "a foreign socket with the endpoint's own mode is refused by its inode":
        whenNamespaces:
          # The impostor a host account could make: its own socket, mode
          # 0660, reading 65534 like the genuine one. Only the inode tells.
          let value = pathAttestation()
          check value.len > 0
          let impostor = root / "impostor.sock"
          var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
          listener.bindUnix(impostor)
          listener.listen()
          setFilePermissions(impostor, {fpUserRead, fpUserWrite,
            fpGroupRead, fpGroupWrite})
          var single, viaFd: Ran
          try:
            let script = "set -e; " &
              shQuote(mountExe) & " --bind " & shQuote(impostor) & " " &
                shQuote(socketPath) & "; " &
              "exec " & quoteShellCommand(unmapped(client()))
            single = runSplit(@[unshareExe, "--user", "--map-root-user",
              "--mount", "--", shExe, "-c", script],
              withEnv({AttestedVar: value}))
            viaFd = runSplit(attestFd(@[unshareExe, "--user",
              "--map-root-user", "--mount", "--", shExe, "-c", script]), env)
          finally:
            listener.close()
            removeFile(impostor)
          checkpoint "path form: " & report(single)
          check single.code == 1
          check "trusting" notin single.errors
          checkpoint "descriptor form: " & report(viaFd)
          check trusted(viaFd, "inherited descriptor ")

      test "a nested runquota run inside the namespace passes the descriptor on":
        whenNamespaces:
          # The outer launcher closes every inherited descriptor above 2 in
          # its child except the attested socket's, so the inner client is
          # still served through it.
          let nested = @[cliPath(), "run", "--verbose", "--width", "1",
            "--"] & client()
          let ran = runSplit(attestFd(unmapped(nested)), env)
          checkpoint report(ran)
          check ran.code == 0
          check ran.errors.count("runquota run: trusting " & socketPath &
            " by the attestation from outside this user namespace") == 2

      test "a launcher keeps the attested socket descriptor and no directory one":
        # In the initial namespace: what is asserted is the launcher's
        # descriptor hygiene, which does not depend on the namespace.
        let (device, inode) = inodeOf(socketPath)
        let socketFd = posix.open(socketPath.cstring, oPath)
        let dirFd = posix.open(root.cstring, O_RDONLY or oDirectory)
        prerequisite socketFd >= 0 and dirFd >= 0, "cannot open the probes"
        var kept, notKept, mismatched: Ran
        try:
          let launcher = @[cliPath(), "run", "--width", "1", "--",
            getAppFilename()]
          kept = runSplit(launcher, withEnv({ProbeEnvVar: "fds",
            AttestedVar: "fd=" & $socketFd & ";path=" & socketPath &
              ";sockid=" & $device & ":" & $inode}))
          # Negative control: the variable names a DIRECTORY descriptor.
          notKept = runSplit(launcher, withEnv({ProbeEnvVar: "fds",
            AttestedVar: "fd=" & $dirFd & ";path=" & socketPath &
              ";sockid=" & $device & ":" & $inode}))
          # The socket descriptor, with a sockid that is not its own.
          mismatched = runSplit(launcher, withEnv({ProbeEnvVar: "fds",
            AttestedVar: "fd=" & $socketFd & ";path=" & socketPath &
              ";sockid=" & $device & ":" & $(inode + 1)}))
        finally:
          discard posix.close(socketFd)
          discard posix.close(dirFd)
        checkpoint "socket named: " & report(kept)
        check kept.code == 0
        check ($socketFd & " socket inherited") in kept.output
        check ($dirFd & " dir") notin kept.output
        checkpoint "directory named: " & report(notKept)
        check notKept.code == 0
        check ($dirFd & " dir") notin notKept.output
        check ($socketFd & " socket") notin notKept.output
        checkpoint "sockid mismatch: " & report(mismatched)
        check mismatched.code == 0
        check ($socketFd & " socket") notin mismatched.output
        # The variable reaches the command unchanged either way.
        check ("var=fd=" & $socketFd & ";path=" & socketPath & ";sockid=" &
          $device & ":" & $(inode + 1)) in mismatched.output

      test "a launcher keeps no attested socket descriptor that is not O_PATH":
        # Every other check passes: the descriptor is a socket, above 2, and
        # the variable's sockid is that descriptor's own `st_dev:st_ino`.
        # What `runquota endpoint attest --fd` hands on is an O_PATH
        # descriptor of the socket file, which can name the socket and do
        # nothing else with it; a listening or a connected socket can accept
        # or carry traffic, so neither may pass through the launcher.
        let launcher = @[cliPath(), "run", "--width", "1", "--",
          getAppFilename()]
        let listenPath = root / "l.sock"
        var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
        listener.bindUnix(listenPath)
        listener.listen()
        var connected = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
        connected.connectUnix(listenPath)
        var cases: seq[tuple[label: string; fd: cint; direct, ran: Ran]]
        var viaVerb: Ran
        try:
          for (label, fd) in [("listening", cint(listener.getFd)),
                              ("connected", cint(connected.getFd))]:
            # Nim opens sockets close-on-exec; clear it, so the descriptor
            # reaches the launcher and only the launcher can drop it.
            discard fcntl(fd, F_SETFD, 0)
            var info: Stat
            discard fstat(fd, info)
            let probe = withEnv({ProbeEnvVar: "fds",
              AttestedVar: "fd=" & $fd & ";path=" & socketPath & ";sockid=" &
                $uint64(info.st_dev) & ":" & $uint64(info.st_ino)})
            cases.add (label, fd, runSplit(@[getAppFilename()], probe),
              runSplit(launcher, probe))
          # Negative control: the O_PATH descriptor the verb hands on IS kept.
          viaVerb = runSplit(attestFd(launcher), withEnv({ProbeEnvVar: "fds"}))
        finally:
          connected.close()
          listener.close()
          removeFile(listenPath)
        check cases.len == 2
        for c in cases:
          checkpoint c.label & ", without a launcher: " & report(c.direct)
          checkpoint c.label & ", through the launcher: " & report(c.ran)
          # The descriptor is inheritable: without a launcher the probe has it.
          check ($c.fd & " socket inherited") in c.direct.output
          check c.ran.code == 0
          check ($c.fd & " socket") notin c.ran.output
          # The variable reaches the command unchanged.
          check ("var=fd=" & $c.fd & ";path=" & socketPath & ";") in
            c.ran.output
        checkpoint "through the verb: " & report(viaVerb)
        check viaVerb.code == 0
        var verbFd = ""
        for line in viaVerb.output.splitLines():
          if line.startsWith("var=fd="):
            verbFd = line["var=fd=".len .. ^1].split(';')[0]
        check verbFd.len > 0
        check (verbFd & " socket inherited") in viaVerb.output

      test "a sandbox that exposes no socket path is served through the descriptor":
        whenNamespaces:
          # The scratch root, endpoint directory and all, hidden under an
          # empty tmpfs: nothing is at the endpoint path.
          let script = "set -e; " &
            shQuote(mountExe) & " -t tmpfs tmpfs " & shQuote(root) & "; " &
            "test ! -e " & shQuote(socketPath) & "; " &
            "exec " & quoteShellCommand(unmapped(client()))
          let hidden = @[unshareExe, "--user", "--map-root-user", "--mount",
            "--", shExe, "-c", script]
          let served = runSplit(attestFd(hidden), env)
          checkpoint "with the descriptor: " & report(served)
          check trusted(served, "inherited descriptor ")
          # Without the attestation it is absent, as today.
          let absent = runSplit(hidden, env)
          checkpoint "without: " & report(absent)
          check absent.code == 1
          check "ENOENT" in absent.errors
          check "trusting" notin absent.errors

      test "after a daemon restart the descriptor form is refused as recreated":
        whenNamespaces:
          let attested = inodeOf(socketPath)
          let ready = root / "ready"
          let go = root / "go"
          removeFile(ready)
          removeFile(go)
          let script = ": > " & shQuote(ready) & "; " &
            "while [ ! -e " & shQuote(go) & " ]; do sleep 0.1; done; " &
            "exec " & quoteShellCommand(client())
          let p = startProcess(cliPath(), args = attestFd(unmapped(@[shExe,
            "-c", script]))[1 .. ^1], env = env, options = {})
          var ran: Ran
          try:
            var waited = 0
            while not fileExists(ready) and p.running and waited < 60_000:
              sleep(50)
              waited += 50
            prerequisite fileExists(ready), "the sandbox did not start"
            stopOwned(daemon)
            prerequisite startDaemon(),
              daemon.startupContext("the restarted daemon did not bind")
            check inodeOf(socketPath) != attested
            writeFile(go, "")
            let code = p.waitForExit(120_000)
            ran = (code, p.outputStream.readAll(), p.errorStream.readAll())
          finally:
            if p.running:
              p.kill()
              discard p.waitForExit()
            p.close()
          checkpoint report(ran)
          check ran.code == 1
          check ("runquota run: the RunQuota socket " & socketPath &
            " was recreated after this sandbox was attested (attested inode " &
            $attested.inode & ", now unlinked); relaunch the sandbox so its " &
            "launcher attests the new socket.") in ran.errors

      test "after a daemon restart the path form is refused as recreated":
        whenNamespaces:
          let value = pathAttestation()
          check value.len > 0
          let attested = inodeOf(socketPath)
          # Pin the old inode so the new socket cannot be given its number.
          let pin = posix.open(socketPath.cstring, oPath or O_CLOEXEC)
          prerequisite pin >= 0, "cannot pin " & socketPath
          var ran: Ran
          var now: tuple[device, inode: uint64]
          try:
            stopOwned(daemon)
            prerequisite startDaemon(),
              daemon.startupContext("the restarted daemon did not bind")
            now = inodeOf(socketPath)
            check now != attested
            ran = runSplit(unmapped(client()), withEnv({AttestedVar: value}))
          finally:
            discard posix.close(pin)
          checkpoint report(ran)
          check ran.code == 1
          check ("runquota run: the RunQuota socket " & socketPath &
            " was recreated after this sandbox was attested (attested inode " &
            $attested.inode & ", now " & $now.inode & "); relaunch the " &
            "sandbox so its launcher attests the new socket.") in ran.errors
          # Attested afresh, it passes again.
          let fresh = runSplit(attestFd(unmapped(client())), env)
          checkpoint "fresh: " & report(fresh)
          check trusted(fresh, "inherited descriptor ")
  finally:
    if daemon != nil:
      stopOwned(daemon)
    removeDir(root)
