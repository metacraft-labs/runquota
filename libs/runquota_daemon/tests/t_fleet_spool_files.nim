## The fleet export's spool and artifacts are the daemon's alone from their
## first instant (`store_files.prepareFleetSpool`, `createArtifactFile`;
## docs/database.md, "Shipping to the fleet store").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A fresh spool is created 0700, and nothing is set aside.
## * An existing spool that is a real directory of this account is kept and
##   narrowed to 0700. Mutation: keeping it without narrowing.
## * Anything else at the spool's name -- a symlink to a directory, a plain
##   file -- is set aside by rename (the link itself moves; its target is
##   untouched) and a new real directory is created. Mutation: trusting any
##   existing name (`ownSpoolDirectory` answering true).
## * An artifact is created new, 0600; an existing name, or a dangling
##   symlink, is refused and nothing is created through the link. Mutation:
##   accepting an existing name, as `createStoreFile` does for the store.
##
## The Windows arm (DACLs set at create, an existing spool always set
## aside) is compiled by `nim check --os:windows` but not run here.
##
## NO MOCKS: real directories, files and links in a scratch directory.

when defined(posix):
  import std/[os, strutils, tempfiles, unittest]

  import runquota_daemon/store_files

  proc modeOf(path: string): set[FilePermission] = getFilePermissions(path)

  const DirOnly = {fpUserRead, fpUserWrite, fpUserExec}
  const FileOnly = {fpUserRead, fpUserWrite}

  suite "the fleet spool and its artifacts":
    test "a fresh spool is created narrow":
      let dir = createTempDir("rqspool_fresh_", "")
      defer: removeDir(dir)
      var aside = "x"
      check prepareFleetSpool(dir / "fleet-spool", aside) == ""
      check aside == ""
      check dirExists(dir / "fleet-spool")
      check modeOf(dir / "fleet-spool") == DirOnly

    test "the daemon's own wide spool is kept and narrowed":
      let dir = createTempDir("rqspool_own_", "")
      defer: removeDir(dir)
      let spool = dir / "fleet-spool"
      createDir(spool)
      writeFile(spool / "kept.sqlite", "artifact")
      setFilePermissions(spool, DirOnly + {fpGroupRead, fpGroupExec,
        fpOthersRead, fpOthersExec})
      var aside = "x"
      check prepareFleetSpool(spool, aside) == ""
      check aside == ""
      check modeOf(spool) == DirOnly
      check fileExists(spool / "kept.sqlite")

    test "a planted link or file is set aside, never followed":
      let dir = createTempDir("rqspool_planted_", "")
      defer: removeDir(dir)
      let target = dir / "elsewhere"
      createDir(target)
      setFilePermissions(target, DirOnly + {fpOthersRead, fpOthersExec})
      let spool = dir / "fleet-spool"
      createSymlink(target, spool)
      var aside = ""
      check prepareFleetSpool(spool, aside) == ""
      check aside.len > 0 and aside.startsWith(spool & ".set-aside-")
      check symlinkExists(aside)           # the link moved, as a link
      check not symlinkExists(spool)
      check dirExists(spool)
      check modeOf(spool) == DirOnly
      # The link's target is untouched: neither narrowed nor moved.
      check dirExists(target)
      check fpOthersRead in modeOf(target)
      # A plain file at the name is set aside the same way.
      let other = dir / "spool-two"
      writeFile(other, "not a directory")
      var aside2 = ""
      check prepareFleetSpool(other, aside2) == ""
      check aside2.len > 0 and fileExists(aside2)
      check dirExists(other)

    test "an artifact is always new, 0600, and never made through a link":
      let dir = createTempDir("rqspool_artifact_", "")
      defer: removeDir(dir)
      let artifact = dir / "a.sqlite.partial"
      check createArtifactFile(artifact) == ""
      check modeOf(artifact) == FileOnly
      check getFileSize(artifact) == 0
      # The same name again is refused: an artifact is never reused.
      check createArtifactFile(artifact).len > 0
      # A dangling link is refused, and nothing appears at its target.
      let link = dir / "b.sqlite.partial"
      createSymlink(dir / "target-of-link", link)
      check createArtifactFile(link).len > 0
      check not fileExists(dir / "target-of-link")
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_fleet_spool_files", "Linux and macOS",
    "the cases use POSIX modes and symlinks; the Windows arm is compiled " &
    "by nim check --os:windows")
