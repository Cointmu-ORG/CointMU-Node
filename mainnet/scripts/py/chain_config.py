"""Renders the 1912 PoS chain config (migration plan 4.4), standard library only.

  chain_config.py config-yaml --template T --out O KEY=VALUE...
      config.yaml from the devnet's generator output: every KEY must already exist in the
      template (a typo fails instead of adding a key nobody reads). The pseudo key
      BLOB_SCHEDULE_EPOCH=E sets the single BLOB_SCHEDULE entry (BPO1 and BPO2 together, so BPO2's
      maximum) at epoch E.
  chain_config.py genesis-json --base B --blob-template D --freeze F --genesis-time T
                               --e-epoch E --prague-epoch P --osaka-epoch O --deposit-contract A
                               --out O [--e-window START END]
      genesis.json = today's 1912 genesis (same alloc and header, so the same genesis hash) plus the
      fork fields: Cancun at E, Prague at P, Osaka and BPO1/2 at O. Asserts 1 < E < P < O (Nimbus
      refuses a config with two of these forks in one epoch), timestamp(N) < genesis time, and,
      with --e-window, that E..O lie in the window and E at least a day after time(1).
  chain_config.py check-forks --genesis-json G --config-yaml C --genesis-time T
      Reads both rendered files back: every EL fork time = genesis time + its CL epoch x 192 s, and
      the blob schedule starts with Fulu.
  chain_config.py move-e --dir D --out O --e-epoch E
      Moves Cancun, Prague and Osaka to E, E+1 and E+2 (plan 4.5 step 4): writes genesis.json,
      config.yaml and pins.txt to O. genesis.ssz holds no later fork and stays as it is. The output
      depends only on D and E, so every server gets the same bytes.
  chain_config.py new-versions --old A --new B
      For a second attempt after a rollback: exit 1 unless config.yaml B keeps A's GENESIS_FORK_VERSION
      and shares none of its other scheduled fork versions.
"""
import argparse
import hashlib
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
SCHEDULED_FORKS = ("GENESIS", "ALTAIR", "BELLATRIX", "CAPELLA", "DENEB", "ELECTRA", "FULU")
# Each EL fork time in genesis.json and the config.yaml epoch it must match.
EL_CL_FORKS = {
    "shanghaiTime": "CAPELLA_FORK_EPOCH", "cancunTime": "DENEB_FORK_EPOCH", "pragueTime": "ELECTRA_FORK_EPOCH",
    "osakaTime": "FULU_FORK_EPOCH", "bpo1Time": "FULU_FORK_EPOCH", "bpo2Time": "FULU_FORK_EPOCH",
}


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


def render_genesis(base: dict, blob_template: dict, freeze: dict, genesis_time: int,
                   fork_epochs: tuple[int, int, int], deposit_contract: str) -> dict:
    """fork_epochs: Cancun, Prague, Osaka."""
    out = json.loads(json.dumps(base))
    cancun, prague, osaka = (epoch_time(genesis_time, epoch) for epoch in fork_epochs)
    if not int(freeze["timestamp"]) < genesis_time:
        raise SystemExit(f"timestamp(N) {freeze['timestamp']} is not before genesis time {genesis_time}")
    if not 1 < fork_epochs[0] < fork_epochs[1] < fork_epochs[2]:
        raise SystemExit(f"Cancun, Prague, Osaka epochs {fork_epochs} must rise one by one after epoch 1 (Shanghai)")
    out["config"].update({
        "terminalTotalDifficulty": int(freeze["total_difficulty"]),
        # geth 1.17 decides "post-merge" by TTD == 0, this block or Shanghai, not by total
        # difficulty: without it, blocks before Shanghai are built as PoW and every one is invalid.
        "mergeNetsplitBlock": int(freeze["block"]) + 1,
        "shanghaiTime": epoch_time(genesis_time, 1),
        "cancunTime": cancun, "pragueTime": prague, "osakaTime": osaka,
        "bpo1Time": osaka, "bpo2Time": osaka,
        "blobSchedule": blob_template["config"]["blobSchedule"],
        "depositContractAddress": deposit_contract,
    })
    return out


def check_forks(genesis: dict, config_yaml: str, genesis_time: int) -> list[str]:
    """The mismatches between the rendered EL times and CL epochs; empty when all match."""
    epochs = {k: int(v) for k, v in re.findall(r"^([A-Z]+_FORK_EPOCH): *(\d+)", config_yaml, re.M)}
    problems = [f"{el} {genesis['config'][el]} is not {cl} {epochs[cl]} = {epoch_time(genesis_time, epochs[cl])}"
                for el, cl in EL_CL_FORKS.items() if genesis["config"][el] != epoch_time(genesis_time, epochs[cl])]
    blob_epochs = [int(e) for e in re.findall(r"^  - EPOCH: (\d+)$", config_yaml, re.M)]
    if blob_epochs != [epochs["FULU_FORK_EPOCH"]]:
        problems.append(f"BLOB_SCHEDULE epochs {blob_epochs} are not FULU_FORK_EPOCH {epochs['FULU_FORK_EPOCH']}")
    return problems


def cmd_check_forks(args) -> int:
    problems = check_forks(json.loads(Path(args.genesis_json).read_text()), Path(args.config_yaml).read_text(), args.genesis_time)
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


def moved_pins(pins: str, files: dict[str, str], epochs: dict[str, int]) -> str:
    for name, text in files.items():
        pins = re.sub(rf"^[0-9a-f]{{64}}  {re.escape(name)}$", f"{hashlib.sha256(text.encode()).hexdigest()}  {name}", pins, flags=re.M)
    for key, epoch in epochs.items():
        pins = re.sub(rf"^{key}=\d+$", f"{key}={epoch}", pins, flags=re.M)
    return pins


def cmd_move_e(args) -> int:
    source, out = Path(args.dir), Path(args.out)
    pins = (source / "pins.txt").read_text()
    genesis_time = int(re.search(r"^genesis_time=(\d+)$", pins, re.M)[1])
    cancun, prague, osaka = args.e_epoch, args.e_epoch + 1, args.e_epoch + 2
    genesis = json.loads((source / "genesis.json").read_text())
    genesis["config"].update({
        "cancunTime": epoch_time(genesis_time, cancun), "pragueTime": epoch_time(genesis_time, prague),
        **{fork: epoch_time(genesis_time, osaka) for fork in ("osakaTime", "bpo1Time", "bpo2Time")}})
    config_yaml = render_config_yaml((source / "config.yaml").read_text(), {
        "DENEB_FORK_EPOCH": cancun, "ELECTRA_FORK_EPOCH": prague, "FULU_FORK_EPOCH": osaka}, osaka)
    problems = check_forks(genesis, config_yaml, genesis_time)
    if problems:
        raise SystemExit("; ".join(problems))
    files = {"genesis.json": json.dumps(genesis, indent=2) + "\n", "config.yaml": config_yaml}
    files["pins.txt"] = moved_pins(pins, files, {"e_epoch": cancun, "prague_epoch": prague, "osaka_epoch": osaka})
    for name, text in files.items():
        (out / name).write_text(text)
    return 0


def fork_versions(config_yaml: str) -> dict[str, str]:
    """The versions of the forks this chain schedules (Gloas and later are off)."""
    found = {k: v.lower() for k, v in re.findall(r"^([A-Z]+)_FORK_VERSION: *[\"']?(0x[0-9a-fA-F]{8})\b", config_yaml, re.M)}
    return {name: found[name] for name in SCHEDULED_FORKS}


def version_problems(old_yaml: str, new_yaml: str) -> list[str]:
    old, new = fork_versions(old_yaml), fork_versions(new_yaml)
    problems = [] if old["GENESIS"] == new["GENESIS"] else ["GENESIS_FORK_VERSION changed: the deposits are signed with the old one"]
    return problems + [f"{name}_FORK_VERSION {version} was used before" for name, version in new.items()
                       if name != "GENESIS" and version in old.values()]


def cmd_new_versions(args) -> int:
    problems = version_problems(Path(args.old).read_text(), Path(args.new).read_text())
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


def check_e_window(genesis_time: int, e_epoch: int, last_epoch: int, start: str, end: str) -> None:
    time_e, time_last = epoch_time(genesis_time, e_epoch), epoch_time(genesis_time, last_epoch)
    lo, hi = (int(datetime.fromisoformat(x.replace("Z", "+00:00")).timestamp()) for x in (start, end))
    if not lo <= time_e <= time_last < hi:
        raise SystemExit(f"fork times {time_e} .. {time_last} are outside the window {start} .. {end}")
    if time_e - epoch_time(genesis_time, 1) < DAY_SECONDS:
        raise SystemExit("time(E) is less than one day after time(1)")


def cmd_genesis_json(args) -> int:
    base = json.loads(Path(args.base).read_text())
    blob_template = json.loads(Path(args.blob_template).read_text())
    freeze = json.loads(Path(args.freeze).read_text())
    if args.e_window:
        check_e_window(args.genesis_time, args.e_epoch, args.osaka_epoch, *args.e_window)
    fork_epochs = (args.e_epoch, args.prague_epoch, args.osaka_epoch)
    out = render_genesis(base, blob_template, freeze, args.genesis_time, fork_epochs, args.deposit_contract)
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
    for flag in ("--genesis-time", "--e-epoch", "--prague-epoch", "--osaka-epoch"):
        gen.add_argument(flag, type=int, required=True)
    gen.add_argument("--e-window", nargs=2, metavar=("START", "END"))
    chk = sub.add_parser("check-forks")
    chk.add_argument("--genesis-json", required=True)
    chk.add_argument("--config-yaml", required=True)
    chk.add_argument("--genesis-time", type=int, required=True)
    move = sub.add_parser("move-e")
    for flag in ("--dir", "--out"):
        move.add_argument(flag, required=True)
    move.add_argument("--e-epoch", type=int, required=True)
    versions = sub.add_parser("new-versions")
    versions.add_argument("--old", required=True)
    versions.add_argument("--new", required=True)
    args = parser.parse_args()
    commands = {"new-versions": cmd_new_versions, "move-e": cmd_move_e, "config-yaml": cmd_config_yaml, "genesis-json": cmd_genesis_json, "check-forks": cmd_check_forks}
    return commands[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
