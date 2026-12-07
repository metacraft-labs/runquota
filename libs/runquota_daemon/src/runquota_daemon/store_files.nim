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
##   store file itself. BORN NARROW IS THE PRIMARY GUARANTEE for `-wal` and
##   `-shm` WHEN THIS CODE CREATES THE DIRECTORY (`narrowStoreDirectory`,
##   `segment_mode.initSegmentDirectorySecurity`): an inheritable,
##   owner-and-`LocalSystem`-only DACL, so a file SQLite creates under it --
##   at the first write, or at any later recreation -- is this narrow from
##   the instant it exists, never the directory's wider ambient default
##   for even one handle's lifetime. An ALREADY-EXISTING directory is never
##   retrofitted here -- it may be the host-wide state directory
##   `hostStateDirectoryRefusal` verifies and REFUSES rather than repairs,
##   and silently narrowing it first would erase the evidence that check
##   exists to act on. `startStoreFileNarrower`'s periodic pass is kept as
##   a DEFENSIVE check behind the directory guarantee, not the primary
##   mechanism: it degrades capture if a file is ever found wider than
##   expected, which the directory ACL means it should not be, for a
##   directory this code itself created.
##
## A file that cannot be narrowed is reported, and the caller turns capture
## off rather than stopping the daemon: rows are not written where another
## user can read them, and leases are granted as before.

when defined(posix):
  import std/posix

when defined(windows):
  import std/[locks, winlean]
  from runquota_ipc/segment_mode import SegmentSecurity, initSegmentSecurity,
    initSegmentDirectorySecurity

import std/[os, strutils]

import runquota_ipc

const StoreFileMode* = 0o600

proc storeFiles*(path: string): array[3, string] =
  [path, path & "-wal", path & "-shm"]

proc migrateLegacyObservationDb*(legacyPath, newPath: string): string =
  ## Moves an already-provisioned host's store from where it lived before
  ## it had a subdirectory of its own (directly beside the identity
  ## file) into ``newPath``, the first time this daemon starts after the
  ## upgrade. "" when there was nothing to do -- no legacy store, or
  ## ``newPath`` already has one, which is never overwritten; otherwise
  ## why the move could not be completed. Never raises.
  if legacyPath.len == 0 or newPath.len == 0 or legacyPath == newPath:
    return ""
  if not fileExists(legacyPath): return ""
  if fileExists(newPath):
    return newPath & " already exists; the legacy store at " & legacyPath &
      " was left where it was rather than overwriting it"
  let newDir = newPath.parentDir
  if newDir.len > 0 and not dirExists(newDir):
    return newDir & " does not exist yet; the legacy store at " &
      legacyPath & " could not be moved into it"
  for files in [(legacyPath, newPath), (legacyPath & "-wal", newPath & "-wal"),
      (legacyPath & "-shm", newPath & "-shm")]:
    let (old, new) = files
    if fileExists(old):
      try:
        moveFile(old, new)
      except OSError as error:
        return "could not move " & old & " to " & new & " (" &
          error.msg.strip() & ")"
  ""

when defined(windows):
  const ERROR_ALREADY_EXISTS_W = 183'i32

  proc narrowStoreDirectory*(path: string): string =
    ## Creates the store's own directory BORN NARROW -- an inheritable
    ## DACL granting only the daemon's account and ``LocalSystem``, so
    ## whatever SQLite creates under it from this point on (the store
    ## file, and ``-wal``/``-shm`` at the first write or any later
    ## recreation) is this narrow from its own first instant. "" on
    ## success, including when the directory already exists; otherwise
    ## why not. The parent of ``path`` must exist.
    ##
    ## NEVER RETROFITS AN EXISTING DIRECTORY. An already-there directory
    ## may be the DEFAULT host-wide state directory, which
    ## `hostStateDirectoryRefusal` verifies on every start and REFUSES
    ## (capture off) rather than repairs when it is writable by a
    ## principal other than its owner -- an invisible fix here would be
    ## exactly the invisible failure that check exists to surface instead
    ## (`t_observation_socket_write_path.nim`'s "an untrusted host state
    ## directory refuses the identity, not the daemon"). Narrowing is
    ## safe only for a directory nothing has judged yet: one this call
    ## itself is creating.
    if path.len == 0 or dirExists(path): return ""
    var security: SegmentSecurity
    initSegmentDirectorySecurity(security)
    if not security.ok:
      return path & ": cannot be restricted to the daemon's account " &
        "(its security descriptor could not be built)"
    if createDirectoryW(newWideCString(path),
        addr security.attributes) == 0:
      let err = osLastError()
      if OSErrorCode(ERROR_ALREADY_EXISTS_W) != err:
        return path & ": cannot be created with its own account's " &
          "inheritable DACL (" & osErrorMsg(err) & ")"
    ""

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
    # THE DACL IS PART OF THE CREATE, exactly as the mode is on POSIX
    # (`posix.open` with `O_CREAT or O_EXCL` above): a file created under
    # the directory's inherited DACL and narrowed afterward has a window
    # in which another account can open it, and a handle opened in that
    # window keeps its access for the life of that handle. One
    # `CreateFileW` with the descriptor already attached has no such
    # window -- the same pattern `runquota_stats_table/publisher.nim`
    # uses for the stats table.
    var security: SegmentSecurity
    initSegmentSecurity(security, StoreFileMode)
    if not security.ok:
      return path & ": cannot be restricted to the daemon's account " &
        "(its security descriptor could not be built)"
    let handle = createFileW(newWideCString(path),
      GENERIC_READ or GENERIC_WRITE, 0, addr security.attributes,
      CREATE_NEW, FILE_ATTRIBUTE_NORMAL, Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      let err = osLastError()
      if err == OSErrorCode(ERROR_FILE_EXISTS):
        return ""
      return path & ": cannot be created with its own account's DACL (" &
        osErrorMsg(err) & ")"
    discard closeHandle(handle)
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

when defined(windows):
  ## THE DEFENSIVE BACKSTOP, NOT THE PRIMARY MECHANISM. `narrowStoreDirectory`
  ## is what keeps `-wal`/`-shm` narrow now: an inheritable DACL on the
  ## store's own directory means SQLite -- which opens and closes its own
  ## connections per `runSqlScript` call ("schema, migrations,
  ## maintenance", retention's pruning passes included, each able to
  ## delete and recreate `-wal`/`-shm` on a WAL-mode database) -- creates
  ## them already narrow, with no window, every time. This loop exists
  ## for when that is somehow not true: a directory from before this
  ## fix, an operator's own change to it, anything this code did not
  ## anticipate. It checks every second and, on finding a file wider
  ## than expected, applies the SAME "cannot be narrowed -> capture off"
  ## policy the startup path already has -- a signal that the PRIMARY
  ## guarantee failed, not a quiet, expected fix-up.
  ##
  ## POSIX NEEDS NONE OF THIS: SQLite there creates `-wal`/`-shm` with the
  ## database file's own mode (sqlite.org/tempfiles.html), so a recreated
  ## one is `0600` the moment it exists, with no window and no DACL to
  ## project.
  import runquota_observation_store

  type
    NarrowerArgs = tuple[path: string; intervalMillis: int;
                        store: ObservationStore]

  var narrowerThread: Thread[NarrowerArgs]
  var narrowerLock: Lock
  var narrowerActive: bool
  var narrowerStop: bool
  initLock(narrowerLock)

  proc narrowerShouldStop(): bool =
    acquire(narrowerLock)
    result = narrowerStop
    release(narrowerLock)

  proc narrowPass(args: NarrowerArgs) =
    let exposed = narrowStoreFiles(args.path)
    if exposed.len > 0 and args.store.captureEnabled:
      args.store.degradeCapture(
        "runquota observation store: " & exposed & "; capture disabled")

  proc narrowerLoop(args: NarrowerArgs) {.thread.} =
    {.cast(gcsafe).}:
      # NARROWS BEFORE THE FIRST SLEEP, not only after it: the startup
      # calls in `initDaemon` ran before `-wal`/`-shm` existed, so the
      # first chance this loop gets is also the first chance ANYTHING has
      # had to narrow a file a client's first write may have already
      # created while this thread was still starting.
      narrowPass(args)
      while not narrowerShouldStop():
        sleep(args.intervalMillis)
        if narrowerShouldStop():
          break
        narrowPass(args)

  proc startStoreFileNarrower*(path: string; intervalMillis: int;
                               store: ObservationStore) =
    ## Starts the periodic re-narrow for ``path``. A non-positive interval,
    ## an empty path or a nil store leaves it inactive, as the ambient
    ## sampler and retention sweeper represent being turned off.
    acquire(narrowerLock)
    let already = narrowerActive
    if not already:
      narrowerStop = false
      narrowerActive = true
    release(narrowerLock)
    if already or path.len == 0 or intervalMillis <= 0 or store.isNil:
      return
    createThread(narrowerThread, narrowerLoop,
      (path, intervalMillis, store))

  proc stopStoreFileNarrower*() =
    acquire(narrowerLock)
    let wasActive = narrowerActive
    narrowerStop = true
    release(narrowerLock)
    if wasActive:
      joinThread(narrowerThread)
      acquire(narrowerLock)
      narrowerActive = false
      release(narrowerLock)

  proc storeFileNarrowerActive*(): bool =
    acquire(narrowerLock)
    result = narrowerActive
    release(narrowerLock)
