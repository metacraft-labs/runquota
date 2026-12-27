## The SQLite pool reuses one connection for repeated calls on one store, and
## opens a new one when the file is replaced or made read-only.
##
## The pool exists so that the per-build paths (the observation writer, the
## learned-estimate writer, the aggregate publisher, queries) do not pay for a
## SQLite open per call, and so that the store's ``-wal``/``-shm`` files are
## not deleted and recreated by every last close. On Windows it did not: the
## file identity it compares had no Windows form, so every call found the idle
## connection "changed", closed it and opened another
## (``pooledConnectionsOpened`` grew by one per call). This test runs on every
## platform; ON WINDOWS it is the check of that defect. On Linux and macOS it
## guards the same contract.
##
## Cases:
##   1. N calls (writes and reads) on one store open exactly one connection.
##   2. The store made read-only: the next call opens a new connection (the
##      old one would keep writing through its handle).
##   3. (POSIX) the store replaced by another file of the same name: the next
##      call opens a new connection. Windows refuses to delete or replace a
##      file SQLite holds open, so this case cannot arise there; the id rules
##      that would catch it are t_file_identity_windows_probe.nim's.
##   4. A statement that finds the file damaged: its connection is closed, and
##      so are the idle ones to that store. The next call opens the file
##      afresh, and works again once the file is whole.
##   5. A statement that fails for another reason keeps its connection.
##
## Test-double policy: none; the real SQLite library and the real file system.

import ../support/reasoned_skip
import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc

const Calls = 20

proc rootPageOffset(path, table: string): int =
  ## Where the first page of `table` starts in the file. The page size is the
  ## big-endian number at byte 16 of the header, and 1 stands for 65536
  ## (https://www.sqlite.org/fileformat2.html#page_size).
  let page = queryBound(path,
    "select rootpage from sqlite_master where name = ?", [sqlText(table)])
  doAssert page.ok, page.error
  let header = readFile(path)
  var size = ord(header[16]) * 256 + ord(header[17])
  if size == 1: size = 65536
  (parseInt(page.output.strip()) - 1) * size

proc overwriteByte(path: string; offset: int; value: char): char =
  ## Writes one byte directly into the file, past SQLite, so no connection is
  ## told of a change. Returns the byte that stood there.
  var file = open(path, fmReadWriteExisting)
  defer: file.close()
  file.setFilePos(offset)
  result = file.readChar()
  file.setFilePos(offset)
  file.write(value)

proc slowQuery(path: string) {.thread.} =
  ## Keeps one connection to `path` busy for a while, and reads no table.
  discard queryBound(path, "with recursive n(i) as (select 1 union all " &
    "select i + 1 from n where i < 1000000) select count(*) from n", [])

suite "the SQLite pool reuses its connection":
  var dir = ""
  var path = ""
  setup:
    dir = createTempDir("rq_pool_reuse_", "")
    path = dir / "store.sqlite"
    closePooledConnections()
    doAssert runBound(path, [bound("create table t (k integer)")]).ok
  teardown:
    closePooledConnections()
    try:
      setFilePermissions(path, {fpUserRead, fpUserWrite})
    except OSError:
      discard
    removeDir(dir)

  test "repeated writes and reads on one store open one connection":
    let before = pooledConnectionsOpened()
    for i in 0 ..< Calls:
      check runBound(path, [bound("insert into t values (?)", sqlInt(i))]).ok
      check queryBound(path, "select count(*) from t", []).ok
    let opened = pooledConnectionsOpened() - before
    checkpoint("connections opened for " & $(2 * Calls) & " calls: " & $opened)
    check opened == 0 # the connection from setup serves all

  test "a store made read-only gets a new connection":
    when defined(posix):
      # Root may write a file whatever its mode, so for root a read-only
      # mode does not make the store unwritable and nothing changes. Asked
      # of the file system, not of the user name: a read-only file this
      # process can still open for writing.
      let asRoot = block:
        let probeFile = dir / "root-probe"
        writeFile(probeFile, "")
        setFilePermissions(probeFile, {fpUserRead})
        var writable = false
        try:
          var f = open(probeFile, fmAppend)
          f.close()
          writable = true
        except IOError:
          discard
        writable
    else:
      const asRoot = false
    if asRoot:
      skipBecause("running as root: a read-only mode does not stop root writing")
    else:
      check queryBound(path, "select count(*) from t", []).ok
      let before = pooledConnectionsOpened()
      setFilePermissions(path, {fpUserRead})
      discard queryBound(path, "select count(*) from t", [])
      check pooledConnectionsOpened() - before == 1

  test "a connection that found the file damaged is closed, not reused":
    check runBound(path, [bound("insert into t values (?)", sqlInt(7))]).ok
    let at = rootPageOffset(path, "t")
    # The damage must be read from the file, not hidden by a cached page.
    closePooledConnections()
    let whole = overwriteByte(path, at, '\xff')
    let damaged = queryBound(path, "select k from t", [])
    check not damaged.ok
    check (damaged.errorCode and 0xff) == 11 # SQLITE_CORRUPT
    check pooledConnectionCount(path) == 0
    discard overwriteByte(path, at, whole)
    let again = queryBound(path, "select k from t", [])
    checkpoint(again.error)
    check again.ok
    check again.output.strip() == "7"
    check pooledConnectionCount(path) == 1

  test "a write that finds the file damaged closes its connection too":
    let at = rootPageOffset(path, "t")
    closePooledConnections()
    let whole = overwriteByte(path, at, '\xff')
    check not runBound(path, [bound("insert into t values (?)", sqlInt(1))]).ok
    check pooledConnectionCount(path) == 0
    discard overwriteByte(path, at, whole)
    let again = runBound(path, [bound("insert into t values (?)", sqlInt(2))])
    checkpoint(again.error)
    check again.ok
    check queryBound(path, "select k from t", []).output.strip() == "2"

  test "a connection that found the file to be no database is closed":
    check queryBound(path, "select k from t", []).ok
    # Byte 0 begins the header's magic text. Byte 27 is the low byte of the
    # change counter: with it changed, the open connection reads the header
    # again (https://www.sqlite.org/fileformat2.html#file_change_counter).
    let counter = readFile(path)[27]
    let whole = overwriteByte(path, 0, '\xff')
    discard overwriteByte(path, 27, char((ord(counter) + 1) and 0xff))
    let damaged = queryBound(path, "select k from t", [])
    check not damaged.ok
    check (damaged.errorCode and 0xff) == 26 # SQLITE_NOTADB
    check pooledConnectionCount(path) == 0
    discard overwriteByte(path, 0, whole)
    let again = queryBound(path, "select k from t", [])
    checkpoint(again.error)
    check again.ok

  test "the idle connections to a damaged store are closed with it":
    let other = dir / "other.sqlite"
    check runBound(other, [bound("create table t (k integer)")]).ok
    let at = rootPageOffset(path, "t")
    closePooledConnections(path)
    # Two connections to one store: one is busy while the other is opened.
    for _ in 0 ..< 50:
      if pooledConnectionCount(path) >= 2: break
      var worker: Thread[string]
      createThread(worker, slowQuery, path)
      sleep(2)
      check queryBound(path, "select 1", []).ok
      joinThread(worker)
    check pooledConnectionCount(path) == 2
    let whole = overwriteByte(path, at, '\xff')
    check not queryBound(path, "select k from t", []).ok
    check pooledConnectionCount(path) == 0
    # Another store's connection is not touched.
    check pooledConnectionCount(other) == 1
    discard overwriteByte(path, at, whole)

  test "a statement that fails for another reason keeps its connection":
    let before = pooledConnectionsOpened()
    check not queryBound(path, "select k from missing", []).ok
    check not runBound(path, [bound("insert into missing values (1)")]).ok
    check queryBound(path, "select count(*) from t", []).ok
    check pooledConnectionsOpened() == before
    check pooledConnectionCount(path) == 1

  when not defined(windows):
    test "a store replaced under the same path gets a new connection":
      check queryBound(path, "select count(*) from t", []).ok
      let before = pooledConnectionsOpened()
      for suffix in ["", "-wal", "-shm"]:
        if fileExists(path & suffix):
          removeFile(path & suffix)
      check runBound(path, [bound("create table t (k integer)")]).ok
      check pooledConnectionsOpened() - before == 1
