## Which source commit this program was built from, for `--version`.
##
## The version number alone does not tell two builds apart: it changes only at
## a release, and hosts run builds from the commits between.
##
## THE COMMIT IS IN A FILE BESIDE THE PROGRAM, NOT IN IT. Clients compare
## daemons by the digest of their image (`image_digest`), so a commit compiled
## in would make two builds of the same code look like different daemons. The
## file is `<program>.source-commit`, one line: the program's digest, a space
## and the commit. `scripts/lib/source_commit.sh` writes it.
##
## THE DIGEST TIES THE TWO TOGETHER. A program that was replaced, or copied to
## where another one's file is, does not match it, and then `--version` says
## that the commit is not recorded. It never guesses.
import std/[os, strutils]
import runquota_core/image_digest

const
  SourceCommitSuffix* = ".source-commit"
  DirtySuffix = "-dirty"
  CommitDigits = 40
  ShownDigits = 12
  MaxFileBytes = 256
    ## A valid file has at most 119 bytes; a longer one is not read further.

func isSourceCommit*(value: string): bool =
  ## A full commit id, with `-dirty` when the tree held uncommitted changes.
  let digits =
    if value.endsWith(DirtySuffix): value.len - DirtySuffix.len
    else: value.len
  if digits != CommitDigits:
    return false
  for i in 0 ..< digits:
    if value[i] notin HexDigits:
      return false
  true

proc sourceCommitOf*(program: string): string =
  ## The commit recorded for the program at `program`, or "" when there is no
  ## file, it is not well formed, or it describes another program.
  let text =
    try:
      let file = open(program & SourceCommitSuffix)
      defer: file.close()
      var buffer = newString(MaxFileBytes)
      buffer.setLen(file.readChars(buffer))
      buffer
    except IOError, OSError:
      return ""
  let fields = text.splitWhitespace()
  if fields.len != 2 or not isSourceCommit(fields[1]):
    return ""
  let digest = imageDigestOf(program)
  if digest.len == 0 or fields[0] != digest:
    return ""
  fields[1]

func sourceCommitNote*(commit: string): string =
  ## What `--version` says about `commit`, in parentheses.
  if commit.len == 0:
    return "(source commit not recorded)"
  "(source " & commit[0 ..< ShownDigits] &
    (if commit.endsWith(DirtySuffix): ", with uncommitted changes" else: "") & ")"
