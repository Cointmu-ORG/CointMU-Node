#!/usr/bin/env python3
"""Fake 1912 JSON-RPC + webhook sink for test-guard-keyless.sh (localhost only, test use).

Usage: fake-rpc.py <scenario.json> <webhook-log> <port-file>
The scenario file is read on every request, so a test can change it between runs:
  {"chain_id": "0x778", "accounts": {"<sender lowercase>": {"balance": "0x..", "nonce": "0x..",
   "pending": "0x.."}}, "code": {"<target lowercase>": "0x.."}}
POST /webhook appends the body to <webhook-log>; every other POST is JSON-RPC.
"""
import http.server
import json
import sys
from pathlib import Path

SCENARIO, WEBHOOK_LOG, PORT_FILE = (Path(arg) for arg in sys.argv[1:4])
ZERO = "0x0"


def answer(method: str, params: list) -> str:
    scenario = json.loads(SCENARIO.read_text())
    if method == "eth_chainId":
        return scenario.get("chain_id", "0x778")
    if method == "eth_getCode":
        return scenario.get("code", {}).get(params[0].lower(), "0x")
    account = scenario.get("accounts", {}).get(params[0].lower(), {})
    if method == "eth_getBalance":
        return account.get("balance", ZERO)
    if method == "eth_getTransactionCount":
        key = "pending" if params[1] == "pending" else "nonce"
        return account.get(key, account.get("nonce", ZERO))
    raise ValueError(f"unexpected method {method}")


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == "/webhook":
            with WEBHOOK_LOG.open("ab") as log:
                log.write(body + b"\n")
            out = b""
        else:
            request = json.loads(body)
            result = answer(request["method"], request["params"])
            out = json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result},
                             separators=(",", ":")).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *args: object) -> None:
        pass


if __name__ == "__main__":
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    PORT_FILE.write_text(str(server.server_port))
    server.serve_forever()
