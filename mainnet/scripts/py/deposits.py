"""Deposit data and deposit-contract checks (migration plan 4.6), standard library plus py_ecc for
the BLS signature check only.

  deposits.py check --fork-version V --withdrawal-address A --per-file N FILE...
      check-deposit-data.sh: each FILE is one server's deposits.json (ethstaker-deposit-cli format,
      as `lighthouse validator-manager create` writes it). Exit 1 with one line per problem.
  deposits.py calldata FILE...
      One line per deposit: deposit(bytes,bytes,bytes,bytes32) calldata, for the maintainers' wallets.
  deposits.py logged-pubkeys LOGS
      The pubkeys already deposited, one per line.
  deposits.py tree LOGS
      `<count> <root>` that the contract must report after exactly these logs.
  deposits.py count <eth_call result of get_deposit_count()>
  deposits.py logs --logs LOGS --senders SENDERS --funders "A B" --count N --root R FILE...
      verify-deposits.sh: LOGS is the eth_getLogs result of DepositEvent, SENDERS maps tx hash to
      sender, R is get_deposit_root(). Writes the validators in deposit order to stdout as
      `pubkey:withdrawal_credentials:balance_gwei` lines (the genesis tool's input).
"""
import argparse
import hashlib
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ethcodec import abi_dynamic_bytes, keccak256, unhex

DEPOSIT_GWEI = 32_000_000_000
DOMAIN_DEPOSIT = bytes.fromhex("03000000")
TREE_DEPTH = 32
DEPOSIT_EVENT_TOPIC = "0x" + keccak256(b"DepositEvent(bytes,bytes,bytes,bytes,bytes)").hex()
DEPOSIT_SELECTOR = keccak256(b"deposit(bytes,bytes,bytes,bytes32)")[:4]
ZERO = b"\x00" * 32


def sha(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def merkleize(chunks: list, depth: int) -> bytes:
    """SSZ merkleization of chunks into a tree of 2**depth leaves (zero-padded)."""
    zero = ZERO
    layer = list(chunks)
    for _ in range(depth):
        if len(layer) % 2:
            layer.append(zero)
        layer = [sha(layer[i] + layer[i + 1]) for i in range(0, len(layer), 2)]
        zero = sha(zero + zero)
    return layer[0] if layer else zero


def bytes_root(value: bytes) -> bytes:
    chunks = [value[i:i + 32].ljust(32, b"\x00") for i in range(0, len(value), 32)]
    depth = max(1, (len(chunks) - 1).bit_length())
    return merkleize(chunks, depth)


def uint64_root(value: int) -> bytes:
    return value.to_bytes(8, "little").ljust(32, b"\x00")


def message_root(pubkey: bytes, credentials: bytes, amount: int) -> bytes:
    return merkleize([bytes_root(pubkey), credentials, uint64_root(amount)], 2)


def data_root(pubkey: bytes, credentials: bytes, amount: int, signature: bytes) -> bytes:
    return merkleize([bytes_root(pubkey), credentials, uint64_root(amount), bytes_root(signature)], 2)


def deposit_signing_root(msg_root: bytes, fork_version: bytes) -> bytes:
    fork_data_root = merkleize([fork_version.ljust(32, b"\x00"), ZERO], 1)
    domain = DOMAIN_DEPOSIT + fork_data_root[:28]
    return merkleize([msg_root, domain], 1)


def deposit_tree_root(leaves: list) -> bytes:
    """get_deposit_root() of the contract after these leaves: tree root mixed with the count."""
    return sha(merkleize(leaves, TREE_DEPTH) + len(leaves).to_bytes(32, "little"))


def credentials_for(address: str) -> bytes:
    return b"\x01" + b"\x00" * 11 + unhex(address)


def bls_verify(pubkey: bytes, message: bytes, signature: bytes) -> bool:
    from py_ecc.bls import G2ProofOfPossession  # only check-deposit-data.sh needs it
    return G2ProofOfPossession.Verify(pubkey, message, signature)


def load_deposits(path: str) -> list:
    entries = json.loads(Path(path).read_text())
    if not isinstance(entries, list):
        raise ValueError(f"{path}: expected a JSON list")
    return entries


def check_entry(entry: dict, fork_version: bytes, credentials: bytes) -> list:
    problems = []
    pubkey, sig = unhex(entry["pubkey"]), unhex(entry["signature"])
    creds, amount = unhex(entry["withdrawal_credentials"]), int(entry["amount"])
    if len(pubkey) != 48 or len(sig) != 96:
        return ["pubkey or signature has the wrong length"]
    if amount != DEPOSIT_GWEI:
        problems.append(f"amount {amount} gwei, expected {DEPOSIT_GWEI}")
    if creds != credentials:
        problems.append("withdrawal credentials are not 0x01 to WITHDRAWAL_ADDRESS")
    if unhex(entry.get("fork_version", "")) != fork_version:
        problems.append(f"fork_version {entry.get('fork_version')} is not {fork_version.hex()}")
    msg_root = message_root(pubkey, creds, amount)
    if unhex(entry["deposit_message_root"]) != msg_root:
        problems.append("deposit_message_root is wrong")
    if unhex(entry["deposit_data_root"]) != data_root(pubkey, creds, amount, sig):
        problems.append("deposit_data_root is wrong")
    if not bls_verify(pubkey, deposit_signing_root(msg_root, fork_version), sig):
        problems.append("BLS signature invalid for the 1912 deposit domain")
    return problems


def cmd_check(args) -> int:
    fork_version, credentials = unhex(args.fork_version), credentials_for(args.withdrawal_address)
    problems, seen = [], set()
    for path in args.files:
        entries = load_deposits(path)
        if len(entries) != args.per_file:
            problems.append(f"{path}: {len(entries)} deposits, expected {args.per_file}")
        for i, entry in enumerate(entries):
            key = entry["pubkey"].lower().removeprefix("0x")
            if key in seen:
                problems.append(f"{path}[{i}]: pubkey {key[:16]}.. appears twice")
            seen.add(key)
            problems += [f"{path}[{i}] {key[:16]}..: {p}" for p in check_entry(entry, fork_version, credentials)]
    for line in problems:
        print(line)
    print(f"{len(seen)} deposits checked in {len(args.files)} file(s): {'OK' if not problems else 'FAILED'}")
    return 1 if problems else 0


def abi_bytes(value: bytes) -> bytes:
    return len(value).to_bytes(32, "big") + value.ljust((len(value) + 31) // 32 * 32, b"\x00")


def deposit_calldata(entry: dict) -> str:
    parts = [unhex(entry["pubkey"]), unhex(entry["withdrawal_credentials"]), unhex(entry["signature"])]
    heads, tails, offset = [], b"", 4 * 32
    for part in parts:
        heads.append(offset.to_bytes(32, "big"))
        encoded = abi_bytes(part)
        tails += encoded
        offset += len(encoded)
    heads.append(unhex(entry["deposit_data_root"]))
    return "0x" + (DEPOSIT_SELECTOR + b"".join(heads) + tails).hex()


def cmd_calldata(args) -> int:
    for path in args.files:
        for entry in load_deposits(path):
            print(deposit_calldata(entry))
    return 0


def decode_event(log: dict) -> dict:
    data = unhex(log["data"])
    pubkey, creds = abi_dynamic_bytes(data, 0), abi_dynamic_bytes(data, 1)
    amount = int.from_bytes(abi_dynamic_bytes(data, 2), "little")
    sig, index = abi_dynamic_bytes(data, 3), int.from_bytes(abi_dynamic_bytes(data, 4), "little")
    return {"pubkey": pubkey, "credentials": creds, "amount": amount, "signature": sig, "index": index,
            "tx": log["transactionHash"].lower()}


def cmd_logs(args) -> int:
    logs = [decode_event(x) for x in json.loads(Path(args.logs).read_text())
            if x["topics"][0].lower() == DEPOSIT_EVENT_TOPIC]
    senders = {k.lower(): v.lower() for k, v in json.loads(Path(args.senders).read_text()).items()}
    funders = {a.lower() for a in args.funders.split()}
    expected = {}
    for path in args.files:
        for entry in load_deposits(path):
            expected[unhex(entry["pubkey"])] = unhex(entry["withdrawal_credentials"])
    problems, seen = [], {}
    logs.sort(key=lambda e: e["index"])
    if [e["index"] for e in logs] != list(range(len(logs))):
        problems.append("deposit indexes are not 0..n-1 in order")
    for e in logs:
        tag = f"deposit {e['index']} {e['pubkey'].hex()[:16]}.."
        seen[e["pubkey"]] = seen.get(e["pubkey"], 0) + 1
        if e["pubkey"] not in expected:
            problems.append(f"{tag}: pubkey not in the expected deposit data")
        elif e["credentials"] != expected[e["pubkey"]]:
            problems.append(f"{tag}: withdrawal credentials differ from the deposit data")
        if e["amount"] != DEPOSIT_GWEI:
            problems.append(f"{tag}: amount {e['amount']} gwei")
        if senders.get(e["tx"]) not in funders:
            problems.append(f"{tag}: sent by {senders.get(e['tx'])}, not a DEPOSIT_FUNDERS account")
    problems += [f"pubkey {k.hex()[:16]}.. deposited {n} times" for k, n in seen.items() if n > 1]
    problems += [f"pubkey {k.hex()[:16]}.. has no deposit" for k in expected if k not in seen]
    if len(logs) != args.count:
        problems.append(f"{len(logs)} deposits in the logs, expected {args.count}")
    leaves = [data_root(e["pubkey"], e["credentials"], e["amount"], e["signature"]) for e in logs]
    if deposit_tree_root(leaves) != unhex(args.root):
        problems.append("deposit tree of the logs does not give get_deposit_root()")
    for line in problems:
        print(line, file=sys.stderr)
    if problems:
        return 1
    for e in logs:
        print(f"0x{e['pubkey'].hex()}:0x{e['credentials'].hex()}:{e['amount']}")
    return 0


def cmd_logged_pubkeys(args) -> int:
    for log in json.loads(Path(args.logs).read_text()):
        if log["topics"][0].lower() == DEPOSIT_EVENT_TOPIC:
            print("0x" + decode_event(log)["pubkey"].hex())
    return 0


def cmd_tree(args) -> int:
    events = sorted((decode_event(x) for x in json.loads(Path(args.logs).read_text())), key=lambda e: e["index"])
    leaves = [data_root(e["pubkey"], e["credentials"], e["amount"], e["signature"]) for e in events]
    print(len(leaves), "0x" + deposit_tree_root(leaves).hex())
    return 0


def cmd_count(args) -> int:
    """get_deposit_count() returns `bytes`: an 8-byte little-endian count."""
    print(int.from_bytes(abi_dynamic_bytes(unhex(args.result), 0), "little"))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    logged = sub.add_parser("logged-pubkeys")
    logged.add_argument("logs")
    tree = sub.add_parser("tree")
    tree.add_argument("logs")
    count = sub.add_parser("count")
    count.add_argument("result")
    check = sub.add_parser("check")
    check.add_argument("--fork-version", required=True)
    check.add_argument("--withdrawal-address", required=True)
    check.add_argument("--per-file", type=int, required=True)
    check.add_argument("files", nargs="+")
    calldata = sub.add_parser("calldata")
    calldata.add_argument("files", nargs="+")
    logs = sub.add_parser("logs")
    for flag in ("--logs", "--senders", "--funders", "--root"):
        logs.add_argument(flag, required=True)
    logs.add_argument("--count", type=int, required=True)
    logs.add_argument("files", nargs="+")
    args = parser.parse_args()
    return {"check": cmd_check, "calldata": cmd_calldata, "logs": cmd_logs, "count": cmd_count,
            "logged-pubkeys": cmd_logged_pubkeys, "tree": cmd_tree}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
