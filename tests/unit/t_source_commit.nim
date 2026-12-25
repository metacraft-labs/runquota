## `--version` names the commit recorded beside a program, and only when the
## record is that program's own.
##
## Falsifying mutations: not comparing the digest (a replaced program then
## claims the older one's commit); dropping the note on uncommitted changes;
## accepting a shortened id; believing the record when the program cannot be
## read.
import std/[os, strutils, tempfiles, unittest]
import runquota_core
import runquota_core/image_digest

# 40 hexadecimal digits, in pieces: a whole one looks like a secret.
const Commit = "0123456789" & repeat("abcdef0123", 3)

suite "the source commit in --version":
  let dir = createTempDir("rqsource", "")
  let program = dir / "program"
  let record = program & SourceCommitSuffix

  setup:
    writeFile(program, "the program's bytes")
    removeFile(record)

  test "its own record: the commit":
    writeFile(record, imageDigestOf(program) & " " & Commit & "\n")
    check sourceCommitOf(program) == Commit
    check sourceCommitNote(sourceCommitOf(program)) == "(source 0123456789ab)"

  test "a changed checkout says so":
    writeFile(record, imageDigestOf(program) & " " & Commit & "-dirty\n")
    check sourceCommitNote(sourceCommitOf(program)) ==
      "(source 0123456789ab, with uncommitted changes)"

  test "no record: said, never guessed":
    check sourceCommitOf(program) == ""
    check sourceCommitNote("") == "(source commit not recorded)"

  test "a record of another build of the program is not believed":
    writeFile(record, imageDigestOf(program) & " " & Commit & "\n")
    writeFile(program, "the bytes of a newer build")
    check sourceCommitOf(program) == ""

  test "a program that cannot be read has no commit":
    # The record is good, so only the missing program can be the reason.
    writeFile(record, imageDigestOf(program) & " " & Commit & "\n")
    check sourceCommitOf(program) == Commit
    removeFile(program)
    check sourceCommitOf(program) == ""

  test "a malformed record is not believed":
    let digest = imageDigestOf(program)
    for wrong in ["", Commit, digest, digest & " 0123456789ab",
        digest & " " & Commit & "0", digest & " " & Commit & "-changed",
        digest & " g" & Commit[1 .. ^1], digest & " " & Commit & " more",
        repeat(' ', 300) & digest & " " & Commit]:
      checkpoint wrong
      writeFile(record, wrong & "\n")
      check sourceCommitOf(program) == ""

  test "the line starts with the program and the version":
    check versionLine("runquotad") ==
      "runquotad " & versionString() & " (source commit not recorded)"

  removeDir(dir)
