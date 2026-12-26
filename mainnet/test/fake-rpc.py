#!/usr/bin/env python3
"""Fake 1912 JSON-RPC for test-scripts.sh (localhost only, test use).

Usage: fake-rpc.py <scenario.json> <port-file>
The scenario is read on every request, so a test can change it between runs:
  {"chain_id": "0x778", "block_number": "0x..", "peer_count": "0x0",
   "blocks": {"<0x number>": {block}}, "accounts": {"<address lowercase>": {"balance", "nonce", "pending_nonce", "code"}},
   "calls": {"<4-byte selector>": "<result>"}, "logs": [log, ...], "txs": {"<hash>": {tx}},
   "receipts": {"<tx hash>": {receipt}},
   "txpool_pending": "0x0", "errors": {"<method>": "<message>"}, "results": {"<method>": <result>},
   "beacon": {"<GET path with query>": <JSON reply>}}   (beacon API, GET and POST; 404 when absent)
Beacon POST bodies go to the file "posts" next to the scenario, as "<path> <body>".
Every method name goes to the file "methods" next to the scenario, so a test can prove what was not called.
Replies are compact JSON, as geth and Lighthouse send them.
Like a non-archive geth, it refuses state older than the last 128 blocks.
"""
import http.server
import json
import sys
from pathlib import Path

SCENARIO, PORT_FILE = Path(sys.argv[1]), Path(sys.argv[2])
ZERO = "0x0"
STATE_BLOCKS = 128  # geth without --gcmode archive keeps the state of this many recent blocks
STATE_METHODS = ("eth_getBalance", "eth_getTransactionCount", "eth_getCode", "eth_call")


def block_for(s: dict, tag: str):
    if tag == "latest":
        tag = s.get("block_number", ZERO)
    return s.get("blocks", {}).get(tag)


def state_error(s: dict, method: str, params: list):
    """The error of a non-archive geth for state it no longer has, else None."""
    if method not in STATE_METHODS or not params[1].startswith("0x"):
        return None
    first, last = s.get("lost_states", [0, -1])  # what a restart of geth lost
    number = int(params[1], 16)
    if int(s.get("block_number", ZERO), 16) - number < STATE_BLOCKS and not first <= number <= last:
        return None
    return "missing trie node (path ) <nil>"


def answer(s: dict, method: str, params: list):
    if method in s.get("results", {}):
        return s["results"][method]

    def account() -> dict:
        return s.get("accounts", {}).get(params[0].lower(), {})

    table = {
        "eth_chainId": lambda: s.get("chain_id", "0x778"),
        "eth_blockNumber": lambda: s.get("block_number", ZERO),
        "net_peerCount": lambda: s.get("peer_count", ZERO),
        "eth_getBlockByNumber": lambda: block_for(s, params[0]),
        "eth_getBalance": lambda: account().get("balance", ZERO),
        "eth_getTransactionCount": lambda: account().get("pending_nonce" if params[1] == "pending" else "nonce", account().get("nonce", ZERO)),
        "eth_getCode": lambda: account().get("code", "0x"),
        "eth_call": lambda: s.get("calls", {})[params[0]["data"][:10]],
        "eth_getTransactionByHash": lambda: s.get("txs", {}).get(params[0]),
        "eth_getTransactionReceipt": lambda: s.get("receipts", {}).get(params[0]),
        "txpool_status": lambda: {"pending": s.get("txpool_pending", ZERO), "queued": ZERO},
        "eth_getLogs": lambda: [
            log for log in s.get("logs", [])
            if int(params[0]["fromBlock"], 16) <= int(log["blockNumber"], 16) <= int(params[0]["toBlock"], 16)
        ],
    }
    if method not in table:
        raise KeyError(method)
    return table[method]()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path != "/":
            with (SCENARIO.parent / "posts").open("a") as posts:
                posts.write(f"{self.path} {body.decode()}\n")
            return self.do_GET()
        requests = json.loads(body)
        scenario = json.loads(SCENARIO.read_text())
        replies = [self.reply(scenario, request) for request in (requests if isinstance(requests, list) else [requests])]
        out = json.dumps(replies if isinstance(requests, list) else replies[0], separators=(",", ":")).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(out)

    @staticmethod
    def reply(scenario: dict, request: dict) -> dict:
        with (SCENARIO.parent / "methods").open("a") as methods:
            methods.write(request["method"] + "\n")
        reply = {"jsonrpc": "2.0", "id": request["id"]}
        if request["method"] in scenario.get("errors", {}):
            reply["error"] = {"code": -32000, "message": scenario["errors"][request["method"]]}
        elif missing_state := state_error(scenario, request["method"], request["params"]):
            reply["error"] = {"code": -32000, "message": missing_state}
        else:
            try:
                reply["result"] = answer(scenario, request["method"], request["params"])
            except KeyError as missing:
                reply["error"] = {"code": -32601, "message": f"fake: no answer for {missing}"}
        return reply

    def do_GET(self) -> None:
        reply = json.loads(SCENARIO.read_text()).get("beacon", {}).get(self.path)
        self.send_response(200 if reply is not None else 404)
        self.end_headers()
        if reply is not None:
            self.wfile.write(json.dumps(reply, separators=(",", ":")).encode())

    def log_message(self, *args: object) -> None:
        pass


if __name__ == "__main__":
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    PORT_FILE.write_text(str(server.server_port))
    server.serve_forever()
