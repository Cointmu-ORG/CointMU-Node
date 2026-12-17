"""Balance sample at block N (migration plan 4.2 step 7 and 4.9 item 2), standard library only.

  balance_sample.py take --rpc URL --block N --out FILE [--scan-blocks K] [--random 50] [ADDRESS...]
      Candidates: the given addresses (deployer, funders, known contracts, the explorer's top
      holders), the genesis-alloc accounts (--genesis), and every coinbase, sender and recipient in
      the last K blocks up to N. Keeps the given and genesis addresses, the 20 largest candidates,
      every candidate with code, and a fixed-seed random 50 of the rest (seed: hash(N)).
      Writes {"block": N, "hash": .., "accounts": {address: {balance, nonce, code_keccak}}}.
  balance_sample.py compare --rpc URL --sample FILE [--block N]
      Exit 1 when any account's balance, nonce or code differs at that block (default: the
      sample's block). One line per difference.
Shortcut: geth 1.10.26 keeps no address preimages by default, so the true top-20 holders cannot
be listed from the state; pass the explorer's list as ADDRESS arguments for that.
"""
import argparse
import json
import random
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ethcodec import keccak256, unhex

TIMEOUT_SECONDS = 30
TOP_HOLDERS = 20


def rpc(url: str, method: str, params: list):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(url, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
        reply = json.load(response)
    if "error" in reply:
        raise RuntimeError(f"{method}: {reply['error']}")
    return reply["result"]


def account_at(url: str, address: str, tag: str) -> dict:
    code = rpc(url, "eth_getCode", [address, tag])
    return {
        "balance": int(rpc(url, "eth_getBalance", [address, tag]), 16),
        "nonce": int(rpc(url, "eth_getTransactionCount", [address, tag]), 16),
        "code_keccak": "0x" + keccak256(unhex(code)).hex(),
    }


def scan_candidates(url: str, block: int, count: int) -> set:
    found = set()
    for number in range(max(0, block - count + 1), block + 1):
        blk = rpc(url, "eth_getBlockByNumber", [hex(number), True])
        found.add(blk["miner"].lower())
        for tx in blk["transactions"]:
            found.add(tx["from"].lower())
            if tx.get("to"):
                found.add(tx["to"].lower())
    return found


def cmd_take(args) -> int:
    tag = hex(args.block)
    block_hash = rpc(args.rpc, "eth_getBlockByNumber", [tag, False])["hash"]
    fixed = {a.lower() for a in args.addresses}
    if args.genesis:
        fixed |= {("0x" + a.lower().removeprefix("0x")) for a in json.loads(Path(args.genesis).read_text())["alloc"]}
    candidates = scan_candidates(args.rpc, args.block, args.scan_blocks) - fixed
    states = {a: account_at(args.rpc, a, tag) for a in sorted(candidates | fixed)}
    by_balance = sorted(candidates, key=lambda a: states[a]["balance"], reverse=True)
    keep = fixed | set(by_balance[:TOP_HOLDERS])
    keep |= {a for a in candidates if states[a]["code_keccak"] != "0x" + keccak256(b"").hex()}
    rest = sorted(candidates - keep)
    keep |= set(random.Random(block_hash).sample(rest, min(args.random, len(rest))))
    out = {"block": args.block, "hash": block_hash, "accounts": {a: states[a] for a in sorted(keep)}}
    Path(args.out).write_text(json.dumps(out, indent=1) + "\n")
    print(f"{len(keep)} accounts sampled at block {args.block} from {len(candidates | fixed)} candidates")
    return 0


def cmd_compare(args) -> int:
    sample = json.loads(Path(args.sample).read_text())
    block = sample["block"] if args.block is None else args.block
    differences = 0
    for address, want in sample["accounts"].items():
        have = account_at(args.rpc, address, hex(block))
        for field in ("balance", "nonce", "code_keccak"):
            if have[field] != want[field]:
                print(f"{address} {field}: {have[field]} at block {block}, sample has {want[field]}")
                differences += 1
    print(f"{len(sample['accounts'])} accounts compared at block {block}: {differences} difference(s)")
    return 1 if differences else 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    take = sub.add_parser("take")
    take.add_argument("--rpc", required=True)
    take.add_argument("--block", type=int, required=True)
    take.add_argument("--out", required=True)
    take.add_argument("--genesis")
    take.add_argument("--scan-blocks", type=int, default=10000)
    take.add_argument("--random", type=int, default=50)
    take.add_argument("addresses", nargs="*")
    compare = sub.add_parser("compare")
    compare.add_argument("--rpc", required=True)
    compare.add_argument("--sample", required=True)
    compare.add_argument("--block", type=int)
    args = parser.parse_args()
    return {"take": cmd_take, "compare": cmd_compare}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
