# First, so that on Windows the library search is restricted before any
# other module loads a library; see the module. Its initialisation
# does that; the call below asserts it again.
import runquota_core/library_search

import runquota_core/standard_streams
import runquota_cli_support
import runquota_cli_support/run_command

when isMainModule:
  holdStandardDescriptors()
  discard hardenLibrarySearch()
  # `exitWithStatus`, not `quit`: `runquota run` reports a killed child as
  # 128 + signal, and Nim's `quit` cannot carry a status above 127.
  exitWithStatus runThinApp("runquota")
