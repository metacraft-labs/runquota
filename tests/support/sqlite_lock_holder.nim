## A real SQLite write lock that a test holds for exactly as long as it says.
##
## Several observation-store tests need another connection to hold the write
## lock while production code tries to write: the ambient sampler must keep
## sampling behind it, and a declaration must give up after the busy timeout
## without degrading the store. The lock has to be a REAL one -- real SQLite,
## real file, a real second connection -- or the tests prove nothing about the
## lock handling they exist for.
##
## The holder is the ``sqlite3`` command-line tool in a child process, driven
## over its standard input. That is what makes the hold's length the TEST's
## decision rather than the machine's: the tool takes ``begin immediate`` and
## then waits on its input, holding the lock until ``releaseSqliteLock``
## writes the ``rollback``. A lock held by work instead (a recursive CTE that
## counts some millions of rows) lasts as long as the CPU takes to finish it,
## and a fast enough machine ends it before the test is done with it; one
## such test failed on a CI runner and on a workstation for that reason.
##
## The tool comes from ``PATH``: the dev shell provides it (``pkgs.sqlite`` in
## ``flake.nix``) for exactly these tests.
##
## READINESS IS A FILE THE TOOL WRITES. ``.once FILE`` sends the next result
## to ``FILE``, and the next statement runs only after ``begin immediate``
## succeeded (``-bail`` stops the script at a failure), so the file holding
## ``locked`` is the tool's own statement that it has the lock. A sleep would
## be a guess. Tool commands: https://www.sqlite.org/cli.html

import std/[monotimes, os, osproc, streams, strutils, times]

proc startSqliteLockHolder*(dbPath, readyFile: string;
                           exclusive = false): Process =
  ## Starts a ``sqlite3`` process that takes the write lock on ``dbPath``
  ## (``begin immediate``) and writes ``locked`` to ``readyFile`` once it
  ## has it. The lock is held until ``releaseSqliteLock``.
  ##
  ## ``exclusive`` takes ``begin exclusive`` in rollback-journal mode
  ## instead, which blocks READERS too (under WAL an exclusive writer does
  ## not): a daemon's open-time ``quick_check`` then waits on it, holding
  ## the daemon's store in "verifying" for as long as the test says. The
  ## check gives up after its 5 s busy timeout, so release it before then.
  let tool = findExe("sqlite3")
  doAssert tool.len > 0,
    "the sqlite3 tool is not on PATH; the dev shell provides it"
  result = startProcess(tool, args = ["-batch", "-bail", dbPath],
    options = {poStdErrToStdOut})
  # `.timeout` lets the holder queue behind a writer that is just finishing,
  # rather than fail at once; nothing else should be writing yet.
  let begin =
    if exclusive: "pragma journal_mode = delete;\nbegin exclusive;\n"
    else: "begin immediate;\n"
  result.inputStream.write(".timeout 5000\n" & begin & ".once '" &
    readyFile.replace('\\', '/') & "'\nselect 'locked';\n")
  result.inputStream.flush()

proc sqliteLockHeld*(readyFile: string): bool =
  ## Whether the holder has reported that it has the lock.
  fileExists(readyFile) and readFile(readyFile).strip() == "locked"

proc awaitSqliteLock*(readyFile: string; millis = 10_000): bool =
  ## Waits up to ``millis`` for the holder to report that it has the lock.
  let start = getMonoTime()
  while (getMonoTime() - start).inMilliseconds < millis:
    if sqliteLockHeld(readyFile):
      return true
    sleep(10)
  sqliteLockHeld(readyFile)

proc releaseSqliteLock*(holder: Process) =
  ## Ends the holder's transaction and waits for the tool to exit, so the
  ## lock is free when this returns. The holder wrote nothing, so the
  ## transaction is rolled back.
  holder.inputStream.write("rollback;\n.quit\n")
  holder.inputStream.flush()
  let code = holder.waitForExit(5000)
  if code == -1:
    holder.kill()
    discard holder.waitForExit()
  doAssert code == 0, "SQLite lock holder did not exit cleanly"

proc abandonSqliteLock*(holder: Process) =
  ## Kills a holder that was not released, on a test's failure path. The
  ## kill drops the lock: SQLite rolls back a transaction whose connection
  ## died. A holder that has already exited -- ``-bail`` ended its script,
  ## or a failed ``releaseSqliteLock`` already killed and reaped it -- is
  ## only reaped, never signalled: its pid may belong to another process by
  ## now.
  if holder.running:
    holder.kill()
  discard holder.waitForExit()
