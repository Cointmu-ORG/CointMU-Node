"""Checks of the freeze (migration plan 4.2 steps 3 to 5), standard library only.

  freeze_checks.py outside-peers --mesh "IP IP IP"
      stdin: what `geth attach --exec` prints for "<remote address> <enode>" lines joined by
      newlines. Prints the enode of every peer that is not on loopback or a mesh server.
  freeze_checks.py etherbases --rpc URL --from A --to B --allowed "ADDR ADDR"
      Exit 1 when a block of A..B was not mined by one of these addresses; names the last block
      before the first such block.
  freeze_checks.py agree HEAD.json HEAD.json HEAD.json
      The head files of the three servers. Prints N and H3 as JSON, or exits 1 and says why.
      H3 is the highest of the three: P2P was closed only when the last server had closed it.
"""
import argparse
import ipaddress
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from balance_sample import rpc

SERVERS = 3


def is_inside(remote: str, mesh: set) -> bool:
    address = ipaddress.ip_address(remote.rsplit(":", 1)[0].strip("[]").split("%")[0])
    mapped = getattr(address, "ipv4_mapped", None) or address
    return mapped.is_loopback or mapped in mesh


def cmd_outside_peers(args: argparse.Namespace) -> int:
    mesh = {ipaddress.ip_address(a) for a in args.mesh.split()}
    for line in json.loads(sys.stdin.read()).splitlines():
        remote, enode = line.split(" ", 1)
        if not is_inside(remote, mesh):
            print(enode)
    return 0


def cmd_etherbases(args: argparse.Namespace) -> int:
    allowed = {a.lower() for a in args.allowed.split()}
    for number in range(args.first, args.last + 1):
        block = rpc(args.rpc, "eth_getBlockByNumber", [hex(number), False])
        if block["miner"].lower() not in allowed:
            print(f"block {number} was mined by {block['miner']}, not by a server; the last block before it is {number - 1}",
                  file=sys.stderr)
            return 1
    print(f"blocks {args.first}..{args.last}: all mined by the servers")
    return 0


def disagreement(heads: list) -> str | None:
    if len({h["server"] for h in heads}) != SERVERS:
        return "need one head file from each of the three servers"
    if len({(h["head"], h["hash"]) for h in heads}) != 1:
        return "the servers disagree: " + ", ".join(f"{h['server']} {h['head']} {h['hash']}" for h in heads)
    last_mined = max(h["h4"] for h in heads)
    if heads[0]["head"] != last_mined:
        return f"head {heads[0]['head']} is not H4 = {last_mined}: a block came after the miners stopped"
    return None


def cmd_agree(args: argparse.Namespace) -> int:
    heads = [json.loads(Path(path).read_text()) for path in args.files]
    problem = disagreement(heads)
    if problem:
        print(problem, file=sys.stderr)
        return 1
    print(json.dumps({"block": heads[0]["head"], "hash": heads[0]["hash"], "h3": max(h["h3"] for h in heads)}))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    peers = sub.add_parser("outside-peers")
    peers.add_argument("--mesh", required=True)
    etherbases = sub.add_parser("etherbases")
    etherbases.add_argument("--rpc", required=True)
    etherbases.add_argument("--from", dest="first", type=int, required=True)
    etherbases.add_argument("--to", dest="last", type=int, required=True)
    etherbases.add_argument("--allowed", required=True)
    agree = sub.add_parser("agree")
    agree.add_argument("files", nargs=SERVERS)
    args = parser.parse_args()
    return {"outside-peers": cmd_outside_peers, "etherbases": cmd_etherbases, "agree": cmd_agree}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
