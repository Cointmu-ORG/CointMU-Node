"""Reads and patches a Bellatrix genesis BeaconState (genesis.ssz), standard library only
(migration plan 4.4, gate G3).

Why the patch: eth-beacon-genesis puts the validators straight into the registry and leaves
eth1_data at an empty deposit tree with eth1_deposit_index 0. The contract on 1912 already holds
the 63 genesis deposits, so the state must say so (deposit_root and deposit_count from the contract
at N, eth1_deposit_index = deposit_count); otherwise the chain would process those deposits again
as top-ups. The validators, and so genesis_validators_root, do not change.

  beacon_state.py show GENESIS_SSZ                    prints the checked fields as JSON
  beacon_state.py patch-eth1 GENESIS_SSZ --deposit-root R --deposit-count C
  beacon_state.py check GENESIS_SSZ --freeze F --validators V --genesis-time T --fork-version X
      exit 1 with one line per mismatch
Layout: the Bellatrix BeaconState of the consensus specs, mainnet preset. Gate G3 also checks the
result as Lighthouse loads it (start.sh), so a layout error here cannot pass unnoticed.
"""
import argparse
import json
import struct
import sys
from pathlib import Path

GENESIS_TIME = 0
FORK = 48                  # previous_version (4), current_version (4), epoch (8)
ETH1_DATA = 524468         # deposit_root (32), deposit_count (8), block_hash (32)
ETH1_DEPOSIT_INDEX = 524544
VALIDATORS_OFFSET = 524552
BALANCES_OFFSET = 524556
PREVIOUS_PARTICIPATION_OFFSET = 2687248
PAYLOAD_HEADER_OFFSET = 2736629
FIXED_SIZE = 2736633
VALIDATOR_SIZE = 121       # pubkey 48, credentials 32, effective balance 8, slashed 1, 4 epochs
HEADER_BLOCK_NUMBER = 404
HEADER_BLOCK_HASH = 472
HEADER_STATE_ROOT = 52
GWEI_32 = 32_000_000_000


def u32(data: bytes, at: int) -> int:
    return struct.unpack_from("<I", data, at)[0]


def u64(data: bytes, at: int) -> int:
    return struct.unpack_from("<Q", data, at)[0]


def read_fields(data: bytes) -> dict:
    if len(data) < FIXED_SIZE:
        raise SystemExit(f"genesis.ssz is {len(data)} bytes, shorter than a Bellatrix state")
    vals, bals, parts = u32(data, VALIDATORS_OFFSET), u32(data, BALANCES_OFFSET), u32(data, PREVIOUS_PARTICIPATION_OFFSET)
    header = u32(data, PAYLOAD_HEADER_OFFSET)
    validators = [data[i:i + VALIDATOR_SIZE] for i in range(vals, bals, VALIDATOR_SIZE)]
    return {
        "genesis_time": u64(data, GENESIS_TIME),
        "fork_current_version": "0x" + data[FORK + 4:FORK + 8].hex(),
        "eth1_deposit_root": "0x" + data[ETH1_DATA:ETH1_DATA + 32].hex(),
        "eth1_deposit_count": u64(data, ETH1_DATA + 32),
        "eth1_block_hash": "0x" + data[ETH1_DATA + 40:ETH1_DATA + 72].hex(),
        "eth1_deposit_index": u64(data, ETH1_DEPOSIT_INDEX),
        "validators": [("0x" + v[:48].hex(), "0x" + v[48:80].hex()) for v in validators],
        "balances": [u64(data, i) for i in range(bals, parts, 8)],
        "payload_block_hash": "0x" + data[header + HEADER_BLOCK_HASH:header + HEADER_BLOCK_HASH + 32].hex(),
        "payload_block_number": u64(data, header + HEADER_BLOCK_NUMBER),
        "payload_state_root": "0x" + data[header + HEADER_STATE_ROOT:header + HEADER_STATE_ROOT + 32].hex(),
    }


def patch_eth1(data: bytearray, deposit_root: str, deposit_count: int) -> None:
    root = bytes.fromhex(deposit_root.removeprefix("0x"))
    if len(root) != 32:
        raise SystemExit("deposit root must be 32 bytes")
    data[ETH1_DATA:ETH1_DATA + 32] = root
    struct.pack_into("<Q", data, ETH1_DATA + 32, deposit_count)
    struct.pack_into("<Q", data, ETH1_DEPOSIT_INDEX, deposit_count)


def check(fields: dict, freeze: dict, validators: list, genesis_time: int, fork_version: str) -> list:
    problems = []
    expect = {
        "payload_block_hash": freeze["hash"], "eth1_block_hash": freeze["hash"],
        "payload_block_number": freeze["block"], "payload_state_root": freeze["state_root"],
        "eth1_deposit_root": freeze["deposit_root"], "eth1_deposit_count": freeze["deposit_count"],
        "eth1_deposit_index": freeze["deposit_count"], "genesis_time": genesis_time,
        "fork_current_version": fork_version.lower(),
    }
    for key, want in expect.items():
        have = fields[key]
        if (have.lower() if isinstance(have, str) else have) != (want.lower() if isinstance(want, str) else want):
            problems.append(f"{key} is {have}, expected {want}")
    wanted = [tuple(x.lower() for x in line.split(":")[:2]) for line in validators]
    if fields["validators"] != wanted:
        problems.append(f"validators differ from validators.txt ({len(fields['validators'])} vs {len(wanted)}, or order)")
    if any(b != GWEI_32 for b in fields["balances"]) or len(fields["balances"]) != len(wanted):
        problems.append("not every genesis balance is 32 CMU")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    show = sub.add_parser("show")
    show.add_argument("state")
    patch = sub.add_parser("patch-eth1")
    patch.add_argument("state")
    patch.add_argument("--deposit-root", required=True)
    patch.add_argument("--deposit-count", type=int, required=True)
    chk = sub.add_parser("check")
    chk.add_argument("state")
    chk.add_argument("--freeze", required=True)
    chk.add_argument("--validators", required=True)
    chk.add_argument("--genesis-time", type=int, required=True)
    chk.add_argument("--fork-version", required=True)
    args = parser.parse_args()
    data = bytearray(Path(args.state).read_bytes())
    if args.cmd == "show":
        fields = read_fields(data)
        fields["validators"] = len(fields["validators"])
        fields["balances"] = sorted(set(fields["balances"]))
        print(json.dumps(fields, indent=2))
        return 0
    if args.cmd == "patch-eth1":
        patch_eth1(data, args.deposit_root, args.deposit_count)
        Path(args.state).write_bytes(data)
        return 0
    lines = [x for x in Path(args.validators).read_text().splitlines() if x.strip()]
    problems = check(read_fields(data), json.loads(Path(args.freeze).read_text()), lines,
                     args.genesis_time, args.fork_version)
    for line in problems:
        print(line)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
