## A DAEMON THAT CANNOT USE ITS OBSERVATION STORE SAYS SO WHERE PEOPLE LOOK.
##
## Such a daemon grants leases as before and records nothing. After a
## rollback to a release that does not know the store's schema, that would go
## on until somebody missed the history, for only `runquota observations`
## named the reason. `runquota status` and `runquota leases --json` warn too.
##
## THE CASES: a store of a newer schema and a file that is no database are
## warned of, by the text and the JSON; CONTROLS: a store in use and a daemon
## told not to record have nothing to warn of.
##
## NO MOCKS: the built `runquotad` and `runquota`, a real store, a real socket.
## Mutations: a warning for `newer schema` only fails the second case; one
## for every daemon without capture fails the last.

when defined(posix):
  import std/[json, os, strutils, unittest]

  import runquota_observation_store
  import daemon_restart_fixture

  proc warningsOf(scene: RestartScene; subject: string): seq[string] =
    ## Fails its caller's checks by its value: a `check` in a proc would
    ## leave the case `[OK]`.
    let answer = scene.runquota([subject, "--json"])
    if answer.code != 0:
      return @["EXIT " & $answer.code, answer.output]
    let warnings = parseJson(answer.output){"warnings"}
    if warnings.isNil and subject == "leases": return
    if warnings.isNil or warnings.kind != JArray:
      return @["NO LIST OF WARNINGS", answer.output]
    for warning in warnings: result.add(warning.getStr())

  proc textWarning(scene: RestartScene): string =
    let answer = scene.runquota(["status"])
    if answer.code != 0: return "EXIT " & $answer.code
    for line in answer.output.splitLines():
      if line.startsWith("warning: "): return line

  proc storeStatusOnceChecked(scene: RestartScene): string =
    ## The daemon answers before it has opened its store, and warns of nothing
    ## until then. What the store's state is once that is over.
    for _ in 0 ..< 1200:
      let answer = scene.runquota(["observations", "--json"])
      if answer.code != 0: return "EXIT " & $answer.code
      result = parseJson(answer.output){
        "observations", "store_status"}.getStr()
      if result notin ["", "verifying"]: return
      sleep(25)

  suite "an observation store that cannot be used":
    test "of a newer schema is warned of, and is left as it is":
      var scene = newScene("rqwnew")
      defer: scene.cleanup()
      let store = scene.root / "obs.sqlite3"
      check openObservationStore(store).captureEnabled
      let newer = $(spineSchemaVersion + 1)
      check runSqlite(store, "pragma user_version = " & newer & ";").ok
      check runSqlite(store, "pragma wal_checkpoint(truncate);").ok
      let before = readFile(store)
      scene.startDaemon(["--observation-db", store])
      check scene.storeStatusOnceChecked() notin ["", "verifying", "open"]
      for subject in ["status", "leases"]:
        checkpoint subject
        let warnings = scene.warningsOf(subject)
        check warnings.len == 1
        check "nothing is recorded" in warnings[0]
        check ("schema " & newer) in warnings[0]
      let line = scene.textWarning()
      check "nothing is recorded" in line
      check ("schema " & newer) in line
      # Leases are granted all the same.
      check scene.runquota(["run", "--mem", "64MiB", "--", "true"]).code == 0
      check readFile(store) == before
      # And in the daemon's log.
      check ("schema " & newer) in scene.stopDaemon()

    test "that is no database is warned of":
      var scene = newScene("rqwbad")
      defer: scene.cleanup()
      let store = scene.root / "obs.sqlite3"
      writeFile(store, repeat("not a database. ", 300))
      scene.startDaemon(["--observation-db", store])
      check scene.storeStatusOnceChecked() notin ["", "verifying", "open"]
      for subject in ["status", "leases"]:
        checkpoint subject
        let warnings = scene.warningsOf(subject)
        check warnings.len == 1
        check "nothing is recorded" in warnings[0]

    test "that is fine but whose host has no identity is warned of":
      # The store opens, and still no row is written: `status` reads the
      # store's own state as "open".
      var scene = newScene("rqwid")
      defer: scene.cleanup()
      scene.startDaemon(["--observation-db", scene.root / "obs.sqlite3",
        "--host-identity-file", scene.root / "missing" / "host-id"])
      check scene.storeStatusOnceChecked() == "open"
      for subject in ["status", "leases"]:
        checkpoint subject
        let warnings = scene.warningsOf(subject)
        check warnings.len == 1
        check "nothing is recorded" in warnings[0]
        check "host identity" in warnings[0]
      check "host identity" in scene.textWarning()

    test "control: a store in use has no warning":
      var scene = newScene("rqwok")
      defer: scene.cleanup()
      let store = scene.root / "obs.sqlite3"
      scene.startDaemon(["--observation-db", store])
      check scene.storeStatusOnceChecked() == "open"
      for subject in ["status", "leases"]:
        checkpoint subject
        check scene.warningsOf(subject).len == 0
      check scene.textWarning() == ""

    test "control: a daemon told not to record has no warning":
      var scene = newScene("rqwoff")
      defer: scene.cleanup()
      scene.startDaemon()
      for subject in ["status", "leases"]:
        checkpoint subject
        check scene.warningsOf(subject).len == 0
      check scene.textWarning() == ""
      # Not even an empty list: scripts compare this answer as a text.
      check scene.runquota(["leases", "--json"]).output.strip() ==
        "{\"leases\":[]}"
else:
  import ../support/reasoned_skip
  platformUnavailable("t_an_unusable_store_is_warned_of", "POSIX",
    "the restart scene is driven by POSIX signals")
