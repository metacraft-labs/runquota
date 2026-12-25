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
##
## Test-double policy: none; the real SQLite library and the real file system.

import ../support/reasoned_skip
import std/[os, tempfiles, unittest]

import runquota_core/sqlite_inproc

const Calls = 20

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

  when not defined(windows):
    test "a store replaced under the same path gets a new connection":
      check queryBound(path, "select count(*) from t", []).ok
      let before = pooledConnectionsOpened()
      for suffix in ["", "-wal", "-shm"]:
        if fileExists(path & suffix):
          removeFile(path & suffix)
      check runBound(path, [bound("create table t (k integer)")]).ok
      check pooledConnectionsOpened() - before == 1
