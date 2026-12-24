#!/usr/bin/env python3
"""Public identities of the PoS nodes and the state of their peers; standard library only.

  pos_peers.py identity --label L --enode E --chain-config DIR
      /eth/v1/node/identity on stdin; prints the identity file that the other servers get
  pos_peers.py check --own FILE --mesh "IP ..." --bn-port N --geth-port N FILE...
      exit 1 unless every file is another server of the mesh, once, on the same genesis, with an ENR
      and an enode at its mesh address and the wanted ports
  pos_peers.py on-chain "PEER_ID ..."
      /lighthouse/peers/connected on stdin; prints how many of these peers have a Status that fits
      our chain (sync status Synced, Advanced or Behind)
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from enr import decode, problems

SAME_CHAIN = ("Synced", "Advanced", "Behind")  # the others are Unknown (no Status yet) and IrrelevantPeer
GENESIS_FIELDS = ("genesis_validators_root", "genesis_ssz_sha256", "config_yaml_sha256", "genesis_json_sha256")
ENODE = re.compile(r"enode://[0-9a-f]{128}@([0-9.]+):(\d+)(\?discport=\d+)?")
PEER_ID = re.compile(r"[1-9A-HJ-NP-Za-km-z]{40,60}")


def identity(label: str, enode: str, chain_config: Path, node: dict) -> dict:
    pins = dict(line.split("=", 1) for line in (chain_config / "pins.txt").read_text().splitlines() if "=" in line)
    hashes = {f"{name.replace('.', '_')}_sha256": hashlib.sha256((chain_config / name).read_bytes()).hexdigest()
              for name in ("genesis.ssz", "config.yaml", "genesis.json")}
    return {"label": label, "peer_id": node["peer_id"], "enr": node["enr"], "enode": enode,
            "genesis_validators_root": pins["genesis_validators_root"], **hashes}


def peer_problems(own: dict, peer: dict, mesh: list[str], bn_port: int, geth_port: int) -> list[str]:
    found = [f"{field} differs from this server's" for field in GENESIS_FIELDS if peer[field] != own[field]]
    match = ENODE.fullmatch(peer["enode"])
    if not match:
        return found + ["the enode is malformed"]
    address, port = match[1], int(match[2])
    if address not in mesh:
        return found + [f"{address} is not in MESH_SERVERS"]
    if port != geth_port:
        found.append(f"enode port {port}, want {geth_port}")
    if not PEER_ID.fullmatch(peer["peer_id"]):
        found.append("the peer id is malformed")
    return found + [f"ENR {p}" for p in problems(decode(peer["enr"]), address, bn_port)]


def check(args: argparse.Namespace) -> int:
    own = json.loads(Path(args.own).read_text())
    seen = {own["label"], own["peer_id"], own["enode"]}
    bad = []
    for path in args.files:
        peer = json.loads(Path(path).read_text())
        same = {peer["label"], peer["peer_id"], peer["enode"]}
        if seen & same:
            bad.append(f"{path}: this server's own file, or the same server twice")
        seen |= same
        bad += [f"{path}: {p}" for p in peer_problems(own, peer, args.mesh.split(), args.bn_port, args.geth_port)]
    for line in bad:
        print(line, file=sys.stderr)
    return 1 if bad else 0


def on_chain(peers: list, trusted: set[str]) -> int:
    def status(peer: dict) -> str:
        value = peer["peer_info"]["sync_status"]
        return value if isinstance(value, str) else next(iter(value))
    return sum(1 for p in peers if p["peer_id"] in trusted and status(p) in SAME_CHAIN)


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    own = sub.add_parser("identity")
    for flag in ("--label", "--enode"):
        own.add_argument(flag, required=True)
    own.add_argument("--chain-config", type=Path, required=True)
    chk = sub.add_parser("check")
    for flag in ("--own", "--mesh"):
        chk.add_argument(flag, required=True)
    for flag in ("--bn-port", "--geth-port"):
        chk.add_argument(flag, type=int, required=True)
    chk.add_argument("files", nargs="+")
    sub.add_parser("on-chain").add_argument("ids")
    args = parser.parse_args()
    if args.command == "check":
        return check(args)
    data = json.load(sys.stdin)
    if args.command == "identity":
        print(json.dumps(identity(args.label, args.enode, args.chain_config, data["data"]), indent=2))
    else:
        print(on_chain(data, set(args.ids.split())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
