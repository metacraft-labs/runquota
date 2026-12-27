## A lease's label is text that other users' tools read. `runquota leases
## --json` writes each label into a JSON string as it came, and a reader that
## decodes strictly (Python's `json`, and any reader that checks its input is
## UTF-8) refuses the WHOLE listing when one label holds a byte that is not
## UTF-8. So one client could make the listing unreadable for every tool on
## the host. The daemon therefore refuses a request whose label is not valid
## UTF-8, at every request that names a label, and never repairs it.
##
## TEXT THE DAEMON DID NOT TAKE FROM A REQUEST IS REPAIRED, NOT REFUSED. A
## lease file an older `runquotad` wrote may hold a label cut inside a
## character, or one taken before labels were checked; a daemon that reads
## it must still start and charge that lease. `repairedUtf8` shows each byte
## that does not start a valid sequence as U+FFFD.
##
## The strict check itself is `runquota_core/utf8_text`, re-exported here.

import runquota_core/utf8_text
export utf8_text
