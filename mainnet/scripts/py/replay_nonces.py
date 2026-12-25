"""Which transactions of the PoS chain could be sent again on PoW 1912 after a rollback (migration plan
4.10), standard library only. Both chains have chain id 1912, so a signature is valid on both until
its sender has used that nonce on PoW. Holds no key and sends nothing.

  replay_nonces.py collect --rpc URL --after N --server LABEL --out FILE
      Sender and nonce of every transaction in the blocks after N, and of the node's pool, which
      comes on stdin as the geth console prints JSON.stringify(txpool.content). Without --rpc the file
      says that this server's node cannot be read.
  replay_nonces.py missing --rpc URL --depth D --keyless system-contracts.json [--servers 3] --signed FILE... LIST...
      The servers' lists and every signed batch file (offline-sign/ output) against PoW.
      Prints "<sender> <first nonce> <count>" for each sender that must still use nonces up to its
      highest one, D blocks deep. Exit 1 when there is one, 2 when the input cannot be trusted.
      The four keyless senders cannot sign anything new: they must hold too little on PoW to deploy.
"""
import argparse
import json
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from balance_sample import TIMEOUT_SECONDS, rpc
from ethcodec import keccak256, to_checksum, unhex

CHAIN_ID = 1912
BLOCKS_PER_REQUEST = 500  # geth answers at most 1000 calls in one request
KEYLESS_DEPLOY_WEI = 250_000 * 10**12  # their fixed gas limit and price (deploy-system.sh)
EXIT_MISSING, EXIT_BAD_INPUT = 1, 2


class BadInput(Exception):
    """An input that cannot prove what it should."""


def blocks(url: str, first: int, last: int):
    """The blocks first..last with their transactions, in order."""
    for start in range(first, last + 1, BLOCKS_PER_REQUEST):
        numbers = range(start, min(start + BLOCKS_PER_REQUEST, last + 1))
        calls = [{"jsonrpc": "2.0", "id": n, "method": "eth_getBlockByNumber", "params": [hex(n), True]} for n in numbers]
        request = urllib.request.Request(url, json.dumps(calls).encode(), {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            replies = {r["id"]: r.get("result") for r in json.load(response)}
        for number in numbers:
            if not replies.get(number):
                raise BadInput(f"the node does not give block {number}")
            yield replies[number]


def entry(tx: dict, state: str) -> dict:
    return {"from": tx["from"].lower(), "nonce": int(tx["nonce"], 16), "hash": tx["hash"], "state": state}


def write_list(args: argparse.Namespace, head: int | None, transactions: list | None) -> None:
    record = {"server": args.server, "after": args.after, "head": head, "transactions": transactions}
    Path(args.out).write_text(json.dumps(record, indent=1) + "\n")


def cmd_collect(args: argparse.Namespace) -> int:
    if not args.rpc:
        write_list(args, None, None)
        return 0
    head = int(rpc(args.rpc, "eth_blockNumber", []), 16)
    if head < args.after:
        raise BadInput(f"the node is at block {head}, before N = {args.after}")
    found = [entry(tx, "mined") for block in blocks(args.rpc, args.after + 1, head) for tx in block["transactions"]]
    pool = json.loads(json.loads(sys.stdin.read()))
    found += [entry(tx, state) for state in ("pending", "queued") for by_nonce in pool[state].values() for tx in by_nonce.values()]
    write_list(args, head, found)
    print(f"{len(found)} transaction(s) in blocks {args.after + 1}..{head} and the pool")
    return 0


def signed_entries(path: str) -> list:
    """Sender and nonce of every transaction of a signed batch file."""
    batch = json.loads(Path(path).read_text())
    if batch.get("chainId") != CHAIN_ID or not batch.get("transactions"):
        raise BadInput(f"{path} is not a batch for chain {CHAIN_ID}")
    for tx in batch["transactions"]:
        if "0x" + keccak256(unhex(tx.get("raw", "0x"))).hex() != tx.get("hash"):
            raise BadInput(f"{path} is not a signed batch: give the signer's output, not its input")
    return [{"from": batch["from"].lower(), "nonce": tx["nonce"]} for tx in batch["transactions"]]


def server_entries(paths: list, servers: int) -> list:
    lists = [json.loads(Path(path).read_text()) for path in paths]
    if len({one["server"] for one in lists}) != servers or len(lists) != servers:
        raise BadInput(f"need one list from each of the {servers} servers")
    if len({one["after"] for one in lists}) != 1:
        raise BadInput("the lists do not start at the same block N")
    readable = [one["transactions"] for one in lists if one["transactions"] is not None]
    if not readable:
        raise BadInput("no server could read the PoS chain: its transactions are unknown")
    return [tx for transactions in readable for tx in transactions]


def cmd_missing(args: argparse.Namespace) -> int:
    highest: dict = {}
    for tx in server_entries(args.lists, args.servers) + [tx for path in args.signed for tx in signed_entries(path)]:
        highest[tx["from"]] = max(tx["nonce"], highest.get(tx["from"], 0))
    keyless = {c["sender"].lower() for c in json.loads(Path(args.keyless).read_text())["contracts"]}
    deep = hex(int(rpc(args.rpc, "eth_blockNumber", []), 16) - args.depth)
    for sender in sorted(keyless):
        if int(rpc(args.rpc, "eth_getBalance", [sender, "latest"]), 16) >= KEYLESS_DEPLOY_WEI:
            raise BadInput(f"the keyless sender {to_checksum(sender[2:])} holds 0.25 CMU or more on PoW: its deploy can be sent there "
                           "and would burn the contract address (plan 4.5.1)")
    count = 0
    for sender in sorted(set(highest) - keyless):
        used = int(rpc(args.rpc, "eth_getTransactionCount", [sender, deep]), 16)
        if used <= highest[sender]:
            print(to_checksum(sender[2:]), used, highest[sender] - used + 1)
            count += 1
    print(f"{len(highest)} sender(s) checked, {count} with open nonces", file=sys.stderr)
    return EXIT_MISSING if count else 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    collect, missing = sub.add_parser("collect"), sub.add_parser("missing")
    collect.add_argument("--rpc")
    missing.add_argument("--rpc", required=True)
    collect.add_argument("--after", type=int, required=True)
    collect.add_argument("--server", required=True)
    collect.add_argument("--out", required=True)
    missing.add_argument("--depth", type=int, required=True)
    missing.add_argument("--keyless", required=True)
    missing.add_argument("--signed", action="append", default=[])
    missing.add_argument("--servers", type=int, default=3)
    missing.add_argument("lists", nargs="+")
    args = parser.parse_args()
    try:
        return {"collect": cmd_collect, "missing": cmd_missing}[args.cmd](args)
    except (BadInput, OSError, RuntimeError, KeyError, ValueError) as error:
        print(f"{type(error).__name__}: {error}", file=sys.stderr)
        return EXIT_BAD_INPUT


if __name__ == "__main__":
    sys.exit(main())
