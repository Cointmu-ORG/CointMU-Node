"""Renders the 1912 PoS chain config (migration plan 4.4), standard library only.

  chain_config.py config-yaml --template T --out O KEY=VALUE...
      config.yaml from the devnet's generator output: every KEY must already exist in the
      template (a typo fails instead of adding a key nobody reads). The pseudo key
      BLOB_SCHEDULE_EPOCH=E sets the single BLOB_SCHEDULE entry (BPO1 and BPO2 together, so BPO2's
      maximum) at epoch E.
  chain_config.py genesis-json --base B --blob-template D --freeze F --genesis-time T
                               --e-epoch E --deposit-contract A --out O [--e-window START END]
      genesis.json = today's 1912 genesis (same alloc and header, so the same genesis hash) plus the
      fork fields. Asserts every EL time equals its CL epoch time, timestamp(N) < genesis time,
      and, with --e-window, that time(E) lies in the window and at least a day after time(1).
"""
import argparse
import json
import re
import sys
from datetime import datetime
from pathlib import Path

SLOT_SECONDS = 6  # SLOT_DURATION_MS 6000 (config/fork-schedule.env)
SLOTS_PER_EPOCH = 32
SECONDS_PER_EPOCH = SLOT_SECONDS * SLOTS_PER_EPOCH
DAY_SECONDS = 86400
BPO2_MAX_BLOBS = 21


def epoch_time(genesis_time: int, epoch: int) -> int:
    return genesis_time + epoch * SECONDS_PER_EPOCH


def render_config_yaml(template: str, values: dict, blob_epoch) -> str:
    out = template
    for key, value in values.items():
        pattern = re.compile(rf"^{re.escape(key)}:.*$", re.M)
        if len(pattern.findall(out)) != 1:
            raise SystemExit(f"config.yaml template has no single '{key}:' line")
        out = pattern.sub(f"{key}: {value}", out)
    if blob_epoch is not None:
        block = re.compile(r"^BLOB_SCHEDULE:\n(?:  .*\n)+", re.M)
        if len(block.findall(out)) != 1:
            raise SystemExit("config.yaml template has no single BLOB_SCHEDULE block")
        out = block.sub(f"BLOB_SCHEDULE:\n  - EPOCH: {blob_epoch}\n    MAX_BLOBS_PER_BLOCK: {BPO2_MAX_BLOBS}\n", out)
    return out


def cmd_config_yaml(args) -> int:
    values = dict(item.split("=", 1) for item in args.values)
    blob_epoch = values.pop("BLOB_SCHEDULE_EPOCH", None)
    text = render_config_yaml(Path(args.template).read_text(), values, blob_epoch)
    Path(args.out).write_text(text)
    return 0


def render_genesis(base: dict, blob_template: dict, freeze: dict, genesis_time: int, e_epoch: int,
                   deposit_contract: str) -> dict:
    out = json.loads(json.dumps(base))
    time_1, time_e = epoch_time(genesis_time, 1), epoch_time(genesis_time, e_epoch)
    if not int(freeze["timestamp"]) < genesis_time:
        raise SystemExit(f"timestamp(N) {freeze['timestamp']} is not before genesis time {genesis_time}")
    if e_epoch <= 1:
        raise SystemExit("E must be after epoch 1 (Shanghai/Capella)")
    out["config"].update({
        "terminalTotalDifficulty": int(freeze["total_difficulty"]),
        # geth 1.17 decides "post-merge" by TTD == 0, this block or Shanghai, not by total
        # difficulty: without it, blocks before Shanghai are built as PoW and every one is invalid.
        "mergeNetsplitBlock": int(freeze["block"]) + 1,
        "shanghaiTime": time_1,
        "cancunTime": time_e, "pragueTime": time_e, "osakaTime": time_e,
        "bpo1Time": time_e, "bpo2Time": time_e,
        "blobSchedule": blob_template["config"]["blobSchedule"],
        "depositContractAddress": deposit_contract,
    })
    return out


def check_e_window(genesis_time: int, e_epoch: int, start: str, end: str) -> None:
    time_e = epoch_time(genesis_time, e_epoch)
    lo, hi = (int(datetime.fromisoformat(x.replace("Z", "+00:00")).timestamp()) for x in (start, end))
    if not lo <= time_e < hi:
        raise SystemExit(f"time(E) {time_e} is outside the window {start} .. {end}")
    if time_e - epoch_time(genesis_time, 1) < DAY_SECONDS:
        raise SystemExit("time(E) is less than one day after time(1)")


def cmd_genesis_json(args) -> int:
    base = json.loads(Path(args.base).read_text())
    blob_template = json.loads(Path(args.blob_template).read_text())
    freeze = json.loads(Path(args.freeze).read_text())
    if args.e_window:
        check_e_window(args.genesis_time, args.e_epoch, *args.e_window)
    out = render_genesis(base, blob_template, freeze, args.genesis_time, args.e_epoch, args.deposit_contract)
    Path(args.out).write_text(json.dumps(out, indent=2) + "\n")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    cfg = sub.add_parser("config-yaml")
    cfg.add_argument("--template", required=True)
    cfg.add_argument("--out", required=True)
    cfg.add_argument("values", nargs="*")
    gen = sub.add_parser("genesis-json")
    for flag in ("--base", "--blob-template", "--freeze", "--deposit-contract", "--out"):
        gen.add_argument(flag, required=True)
    gen.add_argument("--genesis-time", type=int, required=True)
    gen.add_argument("--e-epoch", type=int, required=True)
    gen.add_argument("--e-window", nargs=2, metavar=("START", "END"))
    args = parser.parse_args()
    return {"config-yaml": cmd_config_yaml, "genesis-json": cmd_genesis_json}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
