"""Unsigned transaction batches for the maintainers' offline signer (offline-sign/sign-batch.mjs),
standard library only. Holds no key and sends nothing.

  tx_batch.py deposit-contract --from A --nonce N --gas G --gas-price W --out FILE CONTRACT_JSON
      The creation of the pinned deposit contract (plan 4.5).
  tx_batch.py deposits --from A --nonce N --gas G --gas-price W --out FILE --contract C --done D FILE...
      deposit() with 32 CMU for every entry of the deposit files (plan 4.6), without the pubkeys
      listed in D (already deposited).
  tx_batch.py fundings --from A --nonce N --gas G --gas-price W --out FILE --value WEI LABEL=ADDRESS...
      A plain transfer of WEI to each address: the keyless senders of the system contracts (plan 4.5).
  tx_batch.py self --from A --nonce N --gas G --gas-price W --out FILE --count C
      C transfers of 0 CMU from A to itself: they only use up nonces (rollback, plan 4.10).
All write FILE and print each transaction with its data hash, and the sha256 of FILE.
"""
import argparse
import hashlib
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from deposits import DEPOSIT_GWEI, deposit_calldata, load_deposits
from ethcodec import keccak256, rlp_encode, to_checksum, unhex

CHAIN_ID = 1912
WEI_PER_GWEI = 10**9


def create_address(sender: str, nonce: int) -> str:
    """The address of the contract that this sender creates with this nonce."""
    return to_checksum(keccak256(rlp_encode([unhex(sender), nonce]))[12:].hex())


def transaction(args: argparse.Namespace, index: int, label: str, to: str | None, value: int, data: str) -> dict:
    return {"label": label, "to": to, "value": str(value), "nonce": args.nonce + index, "gas": args.gas,
            "gasPrice": str(args.gas_price), "data": data.lower()}


def contract_transactions(args: argparse.Namespace) -> list:
    code = json.loads(Path(args.contract_json).read_text())["bytecode"]
    return [transaction(args, 0, "deposit contract creation", None, 0, code)]


def deposit_transactions(args: argparse.Namespace) -> list:
    done = {line.lower().removeprefix("0x") for line in Path(args.done).read_text().split()}
    entries = [e for path in args.files for e in load_deposits(path)
               if e["pubkey"].lower().removeprefix("0x") not in done]
    return [transaction(args, i, f"deposit {i + 1}, pubkey {e['pubkey'].lower().removeprefix('0x')[:16]}..",
                        args.contract, DEPOSIT_GWEI * WEI_PER_GWEI, deposit_calldata(e))
            for i, e in enumerate(entries)]


def funding_transactions(args: argparse.Namespace) -> list:
    pairs = [entry.split("=", 1) for entry in args.targets]
    return [transaction(args, i, f"funding of the {label} sender", to_checksum(address.removeprefix("0x").lower()), args.value, "0x")
            for i, (label, address) in enumerate(pairs)]


def self_transactions(args: argparse.Namespace) -> list:
    return [transaction(args, i, "transfer to itself, uses up a nonce", args.sender, 0, "0x") for i in range(args.count)]


def describe(sender: str, tx: dict) -> str:
    to = tx["to"] or f"contract creation at {create_address(sender, tx['nonce'])}"
    data_hash = "0x" + keccak256(unhex(tx["data"])).hex()
    return (f"nonce {tx['nonce']}: {tx['label']}\n  to {to}\n  value {tx['value']} wei, gas {tx['gas']}, "
            f"gas price {tx['gasPrice']} wei\n  data hash {data_hash}")


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    contract, deposits, fundings, selfs = (sub.add_parser(name) for name in ("deposit-contract", "deposits", "fundings", "self"))
    for command in (contract, deposits, fundings, selfs):
        command.add_argument("--from", dest="sender", required=True)
        for flag in ("--nonce", "--gas", "--gas-price"):
            command.add_argument(flag, type=int, required=True)
        command.add_argument("--out", required=True)
    contract.add_argument("contract_json")
    deposits.add_argument("--contract", required=True)
    deposits.add_argument("--done", required=True)
    deposits.add_argument("files", nargs="+")
    fundings.add_argument("--value", type=int, required=True)
    fundings.add_argument("targets", nargs="+")
    selfs.add_argument("--count", type=int, required=True)
    args = parser.parse_args()
    writers = {"deposit-contract": contract_transactions, "deposits": deposit_transactions, "fundings": funding_transactions,
               "self": self_transactions}
    transactions = writers[args.cmd](args)
    if not transactions:
        print("nothing to sign: every pubkey is deposited already", file=sys.stderr)
        return 1
    text = json.dumps({"chainId": CHAIN_ID, "from": args.sender, "transactions": transactions}, indent=2) + "\n"
    Path(args.out).write_text(text)
    for tx in transactions:
        print(describe(args.sender, tx))
    print(f"{len(transactions)} unsigned transaction(s) from {args.sender} in {args.out}")
    print(f"sha256 {hashlib.sha256(text.encode()).hexdigest()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
