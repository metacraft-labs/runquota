## The host file of a private daemon. `runquotad --host-config PATH` refuses
## a path with no file at it (a named file must exist), so a test that wants
## the built-in defaults names a file with only the schema line, made here,
## rather than none.

import std/os

proc namedHostFile*(path: string): string =
  ## `path`, after making a schema-only file there when there is none; a
  ## file a test wrote first is kept. Its folder must exist already.
  if not fileExists(path):
    writeFile(path, "schema = \"runquota.host-config.v1\"\n")
  path
