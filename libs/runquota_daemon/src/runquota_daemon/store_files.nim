## The observation store's files are the daemon's alone.
##
## `runquotad` is the only sanctioned reader of the store: a participant asks
## over the socket, where the daemon scopes the answer to the caller. That
## rule binds nobody who can open(2) the file, because the file is plain
## SQLite. Under the service's umask (`0007`) the store came out `0640` with
## the admission group, so any participant could read every user's rows
## straight out of it. So the daemon makes the files enforce the rule:
##
## * POSIX: mode `0600`, owned by the daemon's account. The store file is
##   CREATED with that mode before SQLite opens it, so there is no window in
##   which it is readable by the group, and an existing store, `-wal` and
##   `-shm` are narrowed to it at every start. SQLite creates the `-wal` and
##   `-shm` files with the database file's mode
##   (https://www.sqlite.org/tempfiles.html), so they follow it.
## * Windows: the same mode written as a protected DACL of the owner,
##   LocalSystem and Administrators (`runquota_ipc/segment_mode`), on the
##   store and on the `-wal` and `-shm` files that exist after it opened.
##
## A file that cannot be narrowed is reported, and the caller turns capture
## off (OS-4): rows are not written where another user can read them.

when defined(posix):
  import std/posix

import std/[os, strutils]

import runquota_ipc

const StoreFileMode* = 0o600

proc storeFiles*(path: string): array[3, string] =
  [path, path & "-wal", path & "-shm"]

proc createStoreFile*(path: string): string =
  ## Creates the store file empty with ``StoreFileMode`` when it does not
  ## exist (SQLite takes an empty file as a new database). "" on success or
  ## when it already exists; otherwise why not. The parent must exist.
  if path.len == 0 or fileExists(path):
    return ""
  when defined(posix):
    # O_EXCL fails on any existing name, a symlink included, so the store
    # is never created through a link.
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL or
      O_CLOEXEC, Mode(StoreFileMode))
    if fd < 0:
      if errno == EEXIST:
        return ""
      return path & ": cannot be created with mode 0600 (" &
        $strerror(errno) & ")"
    discard posix.close(fd)
    # The umask may only take bits away, never add any; set it exactly.
    if chmod(path.cstring, Mode(StoreFileMode)) != 0:
      return path & ": cannot be given mode 0600 (" & $strerror(errno) & ")"
    ""
  else:
    try:
      writeFile(path, "")
    except IOError as error:
      return path & ": cannot be created (" & error.msg & ")"
    if not setSegmentFileMode(path, StoreFileMode):
      return path & ": cannot be restricted to the daemon's account"
    ""

proc narrowStoreFiles*(path: string): string =
  ## Gives the store and whichever of its `-wal` and `-shm` files exist
  ## exactly ``StoreFileMode``, and checks it took. "" when every file is
  ## the daemon's alone; otherwise the first file that is not, and the
  ## access found on it.
  for file in storeFiles(path):
    if symlinkExists(file):
      # A link would have the mode applied to whatever it points at, and
      # its own mode read back as 0777: refuse rather than follow it.
      return file & " is a symbolic link; the store's files must be " &
        "regular files of the daemon's account"
    if not fileExists(file):
      continue
    when defined(posix):
      var info: Stat
      if lstat(file.cstring, info) == 0 and info.st_uid != getuid():
        return file & " is owned by uid " & $info.st_uid &
          ", not by the daemon's account (uid " & $getuid() & ")"
    if segmentFileMode(file) != StoreFileMode:
      discard setSegmentFileMode(file, StoreFileMode)
    let mode = segmentFileMode(file)
    if mode != StoreFileMode:
      return file & " is readable by others (mode 0" &
        (if mode < 0: "?" else: toOct(mode, 3)) &
        ") and could not be restricted to the daemon's account"
  ""
