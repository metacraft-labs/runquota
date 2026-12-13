"""A loopback stand-in for the fleet hub, for the Windows shipper job.

WHY A STUB, NOT THE HUB. The real hub (`runquota-hubd`) stores into
ClickHouse, which does not run on Windows, and the Windows job exists to
exercise the HOST half: the MSI, the service, the scheduled task, the
shipper's curl and the spool's DACL. What the shipper sends is checked
against the real hub on Linux (`hub-tests/t_fleet_ship.nim`). This stub
records every request it receives and answers `POST /v1/ingest` with 200,
like a hub that accepts; the job then asserts what was recorded.

Usage: python fleet_hub_stub.py PORT_FILE LOG_FILE
  Binds 127.0.0.1 on a free port, writes the port to PORT_FILE once it
  listens, and appends one JSON line per request to LOG_FILE.
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_FILE, LOG_FILE = sys.argv[1], sys.argv[2]


class Handler(BaseHTTPRequestHandler):
    def _record(self, body: bytes) -> None:
        entry = {
            "method": self.command,
            "path": self.path,
            "authorization": self.headers.get("Authorization", ""),
            "content_type": self.headers.get("Content-Type", ""),
            "pruned": self.headers.get("X-RunQuota-Unshipped-Pruned"),
            "length": len(body),
            "magic": body[:4].hex(),
        }
        with open(LOG_FILE, "a", encoding="utf-8") as log:
            log.write(json.dumps(entry) + "\n")

    def do_POST(self) -> None:  # noqa: N802 (the stdlib's name)
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self._record(body)
        if self.path == "/v1/ingest":
            reply = b'{"accepted":true}'
            self.send_response(200)
        else:
            reply = b'{"error":"not found"}'
            self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def do_GET(self) -> None:  # noqa: N802
        self._record(b"")
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args) -> None:
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
# Written whole, then renamed into place, so a reader never sees it empty.
with open(PORT_FILE + ".tmp", "w", encoding="ascii") as f:
    f.write(str(server.server_address[1]))
os.replace(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
