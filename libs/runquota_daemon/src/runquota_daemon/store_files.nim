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
  # From the C header, not from std/posix: its macOS arm declares neither,
  # and the values differ between platforms and architectures (Linux
  # x86_64 and aarch64 alone disagree), so they are never written here.
  var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  var oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

when defined(windows):
  import std/winlean
  from runquota_ipc/segment_mode import SegmentSecurity, initSegmentSecurity,
    initSegmentDirectorySecurity

import std/[locks, os, strutils, times]

import runquota_core/process_owned

import runquota_ipc
import runquota_observation_store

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

const narrowAttempts = 3
  ## How often one file is looked at before a mode that will not read back
  ## as ``StoreFileMode`` is believed. See `narrowStoreFiles`.

proc narrowStoreFiles*(path: string): string =
  ## Gives the store and whichever of its `-wal` and `-shm` files exist
  ## exactly ``StoreFileMode``, and checks it took. "" when every file is
  ## the daemon's alone; otherwise the first file that is not, and the
  ## access found on it.
  ##
  ## A FILE THAT VANISHES WHILE IT IS CHECKED IS NOT EXPOSED. SQLite deletes
  ## `-wal` and `-shm` when the store's last connection closes, and creates
  ## them again at the next open; on Windows that is after nearly every
  ## write, because the connection pool cannot tell a file's identity there
  ## (`sqlite_inproc.fileIdentity`) and so reopens. A file seen by
  ## `fileExists` can therefore be gone -- or pending delete, which refuses
  ## its security descriptor -- by the time its mode is read, and the read
  ## returns -1. That used to be reported as "readable by others (mode 0?)"
  ## and, from the periodic pass (`startStoreFileNarrower`), turned capture
  ## off for the rest of the daemon's life while the store was healthy. So
  ## a mode that does not read back narrow is believed only for a file that
  ## still exists afterwards, and only after ``narrowAttempts`` looks: a
  ## file recreated in between is a new file, checked (and narrowed) anew.
  ## A file that exists and stays wide, or stays unreadable, is still
  ## reported exactly as before.
  for file in storeFiles(path):
    if symlinkExists(file):
      # A link would have the mode applied to whatever it points at, and
      # its own mode read back as 0777: refuse rather than follow it.
      return file & " is a symbolic link; the store's files must be " &
        "regular files of the daemon's account"
    var mode = StoreFileMode
    for attempt in 0 ..< narrowAttempts:
      if not fileExists(file):
        mode = StoreFileMode
        break
      when defined(posix):
        var info: Stat
        if lstat(file.cstring, info) == 0 and info.st_uid != getuid():
          return file & " is owned by uid " & $info.st_uid &
            ", not by the daemon's account (uid " & $getuid() & ")"
      if segmentFileMode(file) != StoreFileMode:
        discard setSegmentFileMode(file, StoreFileMode)
      mode = segmentFileMode(file)
      if mode == StoreFileMode:
        break
      if not fileExists(file):
        # Deleted between the look and the read: nothing left to expose.
        mode = StoreFileMode
        break
      if attempt + 1 < narrowAttempts:
        sleep(10)
    if mode != StoreFileMode:
      return file & " is readable by others (mode 0" &
        (if mode < 0: "?" else: toOct(mode, 3)) &
        ") and could not be restricted to the daemon's account"
  ""

type StoreSetAside* = object
  ## What `setAsideStoreNotOwnedBy` did. At most one field is non-empty.
  refusal*: string
    ## Why a store another account owns was left in place: capture stays
    ## off, and this is the reason given.
  report*: string
    ## The line to log when it was set aside.

proc setAsideStoreNotOwnedBy*(path: string; daemonUid: int): StoreSetAside =
  ## A STORE ANOTHER ACCOUNT OWNS IS SET ASIDE, NOT REFUSED. An earlier
  ## daemon that ran as another account -- a per-user daemon before the
  ## host-wide one -- leaves a store the host-wide daemon may not trust, and
  ## refusing it kept capture off at every start, with only a root `chown`
  ## to clear it. So, as the fleet spool does (`prepareFleetSpool`), what is
  ## not provably the daemon's is renamed aside, never opened or deleted,
  ## and the caller then creates a fresh store.
  ##
  ## Only when the store's directory is a real directory owned by
  ## `daemonUid`: entries in a directory somebody else controls are not the
  ## daemon's to rearrange, and the store is then left in place with the
  ## reason in `refusal`. The `-wal` and `-shm` go first, so a journal is
  ## never left beside the new store, where SQLite would replay it into
  ## it. A name already taken, or a rename that fails, stops it there.
  ##
  ## Symbolic links are not handled here: `narrowStoreFiles` refuses them.
  ## Nothing to do (no store, or every file the daemon's) returns both
  ## fields empty. POSIX only; on Windows the store's DACL is what is set.
  when defined(posix):
    if path.len == 0:
      return
    var foreign = ""
    var foreignUid = -1
    for file in storeFiles(path):
      var info: Stat
      if lstat(file.cstring, info) != 0 or not S_ISREG(info.st_mode):
        continue
      if int(info.st_uid) != daemonUid and foreign.len == 0:
        foreign = file
        foreignUid = int(info.st_uid)
    if foreign.len == 0:
      return
    let owned = foreign & " is owned by uid " & $foreignUid &
      ", not by the daemon's account (uid " & $daemonUid & ")"
    let dir = path.parentDir
    var dirInfo: Stat
    if lstat((if dir.len == 0: "." else: dir).cstring, dirInfo) != 0 or
        not S_ISDIR(dirInfo.st_mode) or int(dirInfo.st_uid) != daemonUid:
      result.refusal = owned & ", and its directory is not the daemon's, " &
        "so it was left in place"
      return
    let aside = path & ".set-aside-" & $getTime().toUnix()
    for suffix in ["-wal", "-shm", ""]:
      let target = aside & suffix
      if fileExists(target) or symlinkExists(target) or dirExists(target):
        result.refusal = owned & ", and " & target & " already exists, " &
          "so it was left in place"
        return
    for suffix in ["-wal", "-shm", ""]:
      let source = path & suffix
      var info: Stat
      if lstat(source.cstring, info) != 0:
        continue
      # Within one directory `moveFile` is rename(2): the entry moves, a
      # link is never followed, and nothing is copied.
      try:
        moveFile(source, aside & suffix)
      except OSError as error:
        result.refusal = owned & ", and " & source & " could not be " &
          "renamed aside (" & error.msg.strip() & ")"
        return
    result.report = owned & "; set aside as " & aside &
      ", and a new store is created in its place"
  else:
    discard path
    discard daemonUid

# THE NARROWER'S FINDING, HANDED TO THE DAEMON. The narrower runs on a thread
# of its own (Windows, below), and it does not write the store: what it found
# -- the store files it could not narrow -- is recorded here, and a daemon
# thread applies it to the store under the daemon-wide lock, the lock every
# other reader and writer of the store holds (``applyStoreFileFinding``).
# Two reasons, both about the store's ``report`` string:
#   * OWNERSHIP. Under ORC a string belongs to the thread that allocated it,
#     and freeing it after that thread has exited dereferences a dead heap
#     (``runquota_core/process_owned``). The store outlives the narrower
#     thread, so a report the narrower allocated was freed, at the latest when
#     the store was destroyed after the thread was joined, from a heap that no
#     longer existed. The finding is kept in process-owned memory instead, and
#     the report is composed on the daemon thread that stores it.
#   * MUTUAL EXCLUSION. The daemon writes the report under the daemon-wide
#     lock (a failed declaration or write folded into the store), which the
#     narrower never takes. With the narrower out of the store, every access
#     to the report is under that one lock.
# The cost: capture turns off when a daemon thread next asks whether capture
# is enabled or reads the store's status, not at the moment the pass ran.
# Nothing blocking runs under ``findingLock``: it guards one short copy.

var
  findingLock: Lock
  storeFileFinding: OwnedStrings
    ## At most one finding: the store files a pass could not narrow, not yet
    ## applied. Process-owned bytes, so which thread frees them does not
    ## matter.
initLock(findingLock)

proc recordStoreFileFinding*(exposed: string) =
  ## Records that ``exposed`` (the narrower's "which files, how") could not be
  ## narrowed, for the daemon to apply. Called on the narrower's thread; the
  ## bytes are copied into process-owned memory. A finding already waiting is
  ## kept: it is the first, and the one the report should name.
  if exposed.len == 0:
    return
  acquire(findingLock)
  try:
    if storeFileFinding.len == 0:
      storeFileFinding.add(exposed)
  finally:
    release(findingLock)

proc takeStoreFileFinding(): string =
  acquire(findingLock)
  try:
    if storeFileFinding.len > 0:
      result = storeFileFinding.at(0)
      storeFileFinding.clear()
  finally:
    release(findingLock)

proc storeFileFindingPending*(): bool =
  ## Whether a finding waits to be applied (for the tests).
  acquire(findingLock)
  try:
    result = storeFileFinding.len > 0
  finally:
    release(findingLock)

proc applyStoreFileFinding*(store: ObservationStore) =
  ## Applies a waiting narrower finding to ``store``: capture off, the report
  ## saying which files. Call it on a daemon thread under the daemon-wide
  ## lock, where every other access to the store is made. A store whose
  ## capture is already off keeps the report it has: the earlier reason is
  ## the one that stopped it.
  if store.isNil or store.status == ssVerifying:
    # A store still being verified -- the placeholder the daemon serves while
    # the real one opens -- leaves the finding waiting for the real store;
    # applied to the placeholder it would be lost.
    return
  let exposed = takeStoreFileFinding()
  if exposed.len == 0 or not store.captureEnabled:
    return
  let report = "runquota observation store: " & exposed & "; capture disabled"
  store.degradeCapture(report)
  # SAID, because nothing else would: the startup lines that print the
  # store's report have long been printed when capture turns off here.
  try:
    stderr.writeLine("runquotad: " & report)
  except IOError:
    discard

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

  type
    NarrowerArgs = tuple[path: string; intervalMillis: int]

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
    # Narrows, and hands what it could not narrow to the daemon: this thread
    # never touches the store (see THE NARROWER'S FINDING above).
    recordStoreFileFinding(narrowStoreFiles(args.path))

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
    ## sampler and retention sweeper represent being turned off. The thread
    ## does not receive the store: it records findings, which the daemon
    ## applies to ``store`` (``applyStoreFileFinding``).
    acquire(narrowerLock)
    let already = narrowerActive
    if not already:
      narrowerStop = false
      narrowerActive = true
    release(narrowerLock)
    if already or path.len == 0 or intervalMillis <= 0 or store.isNil:
      return
    createThread(narrowerThread, narrowerLoop, (path, intervalMillis))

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

proc observationStoreReport*(store: ObservationStore): string =
  ## ``store.report``, with a waiting narrower finding applied first. Called
  ## under the daemon-wide lock, which every writer of the report holds; the
  ## narrower thread does not write it. "" for no store.
  if store.isNil:
    return ""
  applyStoreFileFinding(store)
  store.report

proc createArtifactFile*(path: string): string =
  ## Creates a fleet artifact EMPTY and narrow, and FAILS when anything is
  ## already at ``path`` -- a file, a directory or a link, dangling or not.
  ## Unlike ``createStoreFile``, an existing name is never accepted: an
  ## artifact is always new, and a name someone else made would receive
  ## every consenting owner's rows. "" on success, otherwise why not.
  if path.len == 0:
    return "no artifact path"
  when defined(posix):
    # O_EXCL fails on any existing name, a dangling symlink included, and
    # O_NOFOLLOW makes doubly sure no link is followed.
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL or
      oNoFollow or O_CLOEXEC, Mode(StoreFileMode))
    if fd < 0:
      return path & ": cannot be created new with mode 0600 (" &
        $strerror(errno) & ")"
    discard posix.close(fd)
    if chmod(path.cstring, Mode(StoreFileMode)) != 0:
      return path & ": cannot be given mode 0600 (" & $strerror(errno) & ")"
    ""
  else:
    var security: SegmentSecurity
    initSegmentSecurity(security, StoreFileMode)
    if not security.ok:
      return path & ": cannot be restricted to the daemon's account " &
        "(its security descriptor could not be built)"
    # CREATE_NEW fails on any existing name, and the DACL is part of the
    # create, so there is no window in which another account can open it.
    let handle = createFileW(newWideCString(path),
      GENERIC_READ or GENERIC_WRITE, 0, addr security.attributes,
      CREATE_NEW, FILE_ATTRIBUTE_NORMAL, Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      return path & ": cannot be created new with its own account's DACL (" &
        osErrorMsg(osLastError()) & ")"
    discard closeHandle(handle)
    ""

proc createSpoolDirectoryNew(path: string): string =
  ## Creates ``path`` as a new directory the daemon's account alone may
  ## enter, FAILING when the name exists. Windows: the store directory's
  ## protected, inheritable DACL is part of the create, so every file
  ## SQLite makes inside (a rollback journal holds unredacted pages while
  ## the redaction runs) is narrow from its first instant. POSIX: 0700.
  when defined(windows):
    var security: SegmentSecurity
    initSegmentDirectorySecurity(security)
    if not security.ok:
      return path & ": cannot be restricted to the daemon's account " &
        "(its security descriptor could not be built)"
    if createDirectoryW(newWideCString(path),
        addr security.attributes) == 0:
      return path & ": cannot be created new with its own account's " &
        "DACL (" & osErrorMsg(osLastError()) & ")"
    ""
  elif defined(posix):
    if mkdir(path.cstring, Mode(0o700)) != 0:
      return path & ": cannot be created new with mode 0700 (" &
        $strerror(errno) & ")"
    if chmod(path.cstring, Mode(0o700)) != 0:
      return path & ": cannot be given mode 0700 (" & $strerror(errno) & ")"
    ""
  else:
    "no spool on this platform"

proc ownSpoolDirectory(path: string): bool =
  ## POSIX: whether ``path`` is a real directory (not a link) of the
  ## daemon's account, narrowed to 0700 through a descriptor opened
  ## without following links, so the mode lands on what was checked.
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDONLY or oDirectory or
      oNoFollow or O_CLOEXEC)
    if fd < 0:
      return false
    defer: discard posix.close(fd)
    var info: Stat
    if fstat(fd, info) != 0 or not S_ISDIR(info.st_mode) or
        info.st_uid != getuid():
      return false
    fchmod(fd, Mode(0o700)) == 0
  else:
    false

proc prepareFleetSpool*(path: string; setAside: var string): string =
  ## Makes the fleet export's spool (docs/database.md, "Shipping to the
  ## fleet store") a directory the daemon's account alone may read: an
  ## artifact holds every consenting owner's rows, and SQLite's rollback
  ## journal beside it holds them unredacted while the redaction runs.
  ## The daemon calls it once per process, before its first export. ""
  ## when ready, otherwise why not; ``setAside`` names where an existing
  ## spool that could not be kept was moved, "" when none was.
  ##
  ## AN EXISTING SPOOL IS KEPT ONLY WHEN IT PROVABLY IS THE DAEMON'S: on
  ## POSIX a real directory of its account (then narrowed to 0700). On
  ## Windows nothing here can prove that a DACL denies READ to everyone
  ## else, so an existing spool is never trusted there. Anything not kept
  ## is RENAMED ASIDE, never deleted: it may be another account's, holding
  ## links or junctions that a recursive delete by the daemon would
  ## follow. Its contents are artifacts the shipper has not acknowledged,
  ## which the next export answers again. Then a new spool is created
  ## narrow by a create that fails if the name was taken in between.
  setAside = ""
  if path.len == 0:
    return "no spool directory"
  var present = false
  try:
    present = symlinkExists(path) or fileExists(path) or dirExists(path)
  except CatchableError:
    present = true
  if present:
    if ownSpoolDirectory(path):
      return ""
    let aside = path & ".set-aside-" & $getTime().toUnix()
    try:
      # A rename moves the directory entry itself, a link included, and
      # never follows it.
      moveFile(path, aside)
    except CatchableError as error:
      try:
        moveDir(path, aside)
      except CatchableError:
        return path & " exists and is not provably the daemon's, and " &
          "could not be set aside (" & error.msg.strip() & ")"
    setAside = aside
  createSpoolDirectoryNew(path)
