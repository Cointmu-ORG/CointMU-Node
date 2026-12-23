#!/usr/bin/env python3
"""Stands in for both beacon nodes behind nginx: answers 200, logs what it got.

Usage: fake-beacon.py <port file> <request log>
Each log line is "<method> <path> <body bytes>".
"""

import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HEAD_SLOT = 6400
REPLY = f'{{"data":{{"head_slot":"{HEAD_SLOT}"}}}}'.encode()


def make_handler(log: Path) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def reply(self) -> None:
            size = int(self.headers.get("Content-Length") or 0)
            self.rfile.read(size)
            with log.open("a") as out:
                out.write(f"{self.command} {self.path} {size}\n")
            self.send_response(200)
            self.send_header("Content-Length", str(len(REPLY)))
            self.end_headers()
            self.wfile.write(REPLY)

        do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = reply

        def log_message(self, *_: object) -> None:
            """Quiet: the request log is enough."""

    return Handler


def main() -> None:
    port_file, log = Path(sys.argv[1]), Path(sys.argv[2])
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(log))
    port_file.write_text(str(server.server_port))
    server.serve_forever()


if __name__ == "__main__":
    main()
