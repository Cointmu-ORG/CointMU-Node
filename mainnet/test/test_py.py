"""Unit tests for mainnet/scripts/py (standard library only). Run: python3 -I mainnet/test/test_py.py

Fixture: fixtures/lighthouse-hoodi-0x01-deposits.json is a public test vector of the Lighthouse
repository (validator_manager/test_vectors, ethstaker-deposit-cli 1.3.0 output for Hoodi).
"""
import argparse
import hashlib
import json
import re
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
MAINNET = HERE.parent
REPO = MAINNET.parent
sys.path.insert(0, str(MAINNET / "scripts" / "py"))

import beacon_state
import chain_config
import deposits
import ethcodec
import slashing_copy

VECTOR = HERE / "fixtures" / "lighthouse-hoodi-0x01-deposits.json"
VECTOR_WITHDRAWAL = "0x0f51bb10119727a7e5eA3538074fb341F56B09Ad"
DEVNET_GENESIS = json.loads((REPO / "devnet" / "chain-config" / "genesis.json").read_text())


class EthCodec(unittest.TestCase):
    def test_keccak_empty(self):
        self.assertEqual(ethcodec.keccak256(b"").hex(),
                         "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")

    def test_eip55_vectors(self):
        for good in ("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed", "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"):
            self.assertTrue(ethcodec.is_checksummed_nonzero(good))
            self.assertFalse(ethcodec.is_checksummed_nonzero(good.lower()))
        self.assertFalse(ethcodec.is_checksummed_nonzero("0x" + "0" * 40))
        self.assertFalse(ethcodec.is_checksummed_nonzero("0x1234"))

    def test_example_addresses_are_valid(self):
        self.assertTrue(ethcodec.is_checksummed_nonzero("0x000000000000000000000000000000000000dEaD"))


class PinnedContracts(unittest.TestCase):
    def test_system_contract_raw_txs(self):
        pinned = json.loads((MAINNET / "contracts" / "system-contracts.json").read_text())["contracts"]
        self.assertEqual(len(pinned), 4)
        for c in pinned:
            raw = ethcodec.unhex(c["raw_tx"])
            self.assertEqual("0x" + ethcodec.keccak256(raw).hex(), c["tx_hash"], c["eip"])
            self.assertEqual(hashlib.sha256(raw).hexdigest(), c["raw_tx_sha256"], c["eip"])
            code = DEVNET_GENESIS["alloc"][c["address"]]["code"]
            self.assertEqual("0x" + ethcodec.keccak256(ethcodec.unhex(code)).hex(), c["code_keccak"], c["eip"])

    def test_deposit_contract(self):
        pinned = json.loads((MAINNET / "contracts" / "deposit-contract.json").read_text())
        runtime = DEVNET_GENESIS["alloc"]["0x00000000219ab540356cBB839Cbe05303d7705Fa"]["code"]
        self.assertEqual("0x" + ethcodec.keccak256(ethcodec.unhex(runtime)).hex(), pinned["runtime_code_keccak"])
        self.assertIn(runtime[2:].lower(), pinned["bytecode"].lower(), "runtime code embedded in the creation code")
        self.assertEqual("0x" + deposits.deposit_tree_root([]).hex(), pinned["empty_deposit_root"])
        self.assertEqual(pinned["empty_deposit_root"],
                         "0xd70a234731285c6804c2a4f56711ddb8c82c99740f207854891028af34e27e5e")


def vector_entries():
    return json.loads(VECTOR.read_text())


def event_log(entry, index, tx):
    parts = [ethcodec.unhex(entry["pubkey"]), ethcodec.unhex(entry["withdrawal_credentials"]),
             int(entry["amount"]).to_bytes(8, "little"), ethcodec.unhex(entry["signature"]),
             index.to_bytes(8, "little")]
    heads, tails, offset = b"", b"", 5 * 32
    for p in parts:
        heads += offset.to_bytes(32, "big")
        enc = deposits.abi_bytes(p)
        tails += enc
        offset += len(enc)
    return {"topics": [deposits.DEPOSIT_EVENT_TOPIC], "data": "0x" + (heads + tails).hex(),
            "transactionHash": tx, "blockNumber": hex(100 + index)}


class Deposits(unittest.TestCase):
    def test_roots_match_lighthouse_vector(self):
        for e in vector_entries():
            pk, wc, sig = (ethcodec.unhex(e[k]) for k in ("pubkey", "withdrawal_credentials", "signature"))
            self.assertEqual(deposits.message_root(pk, wc, e["amount"]).hex(), e["deposit_message_root"])
            self.assertEqual(deposits.data_root(pk, wc, e["amount"], sig).hex(), e["deposit_data_root"])
            self.assertEqual(wc, deposits.credentials_for(VECTOR_WITHDRAWAL))

    def test_calldata_round_trip(self):
        e = vector_entries()[0]
        data = ethcodec.unhex(deposits.deposit_calldata(e))
        self.assertEqual(data[:4], deposits.DEPOSIT_SELECTOR)
        body = data[4:]
        self.assertEqual(ethcodec.abi_dynamic_bytes(body, 0).hex(), e["pubkey"])
        self.assertEqual(ethcodec.abi_dynamic_bytes(body, 2).hex(), e["signature"])
        self.assertEqual(body[96:128].hex(), e["deposit_data_root"])

    def run_logs(self, logs, senders, count, root, funders="0xaaaa000000000000000000000000000000000001"):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "logs.json").write_text(json.dumps(logs))
            (Path(tmp) / "senders.json").write_text(json.dumps(senders))
            return subprocess.run(
                [sys.executable, "-I", str(MAINNET / "scripts/py/deposits.py"), "logs", "--logs", f"{tmp}/logs.json",
                 "--senders", f"{tmp}/senders.json", "--funders", funders, "--count", str(count), "--root", root,
                 str(VECTOR)], capture_output=True, text=True)

    def good_logs(self):
        entries = vector_entries()
        logs = [event_log(e, i, f"0x{i:064x}") for i, e in enumerate(entries)]
        senders = {f"0x{i:064x}": "0xaaaa000000000000000000000000000000000001" for i in range(len(entries))}
        leaves = [ethcodec.unhex(e["deposit_data_root"]) for e in entries]
        return logs, senders, "0x" + deposits.deposit_tree_root(leaves).hex()

    def test_logs_ok_writes_validators_in_order(self):
        logs, senders, root = self.good_logs()
        out = self.run_logs(list(reversed(logs)), senders, 2, root)
        self.assertEqual(out.returncode, 0, out.stderr)
        lines = out.stdout.split()
        self.assertEqual(len(lines), 2)
        self.assertTrue(lines[0].startswith("0x" + vector_entries()[0]["pubkey"]))
        self.assertTrue(lines[0].endswith(":32000000000"))

    def test_logs_wrong_sender_count_and_root(self):
        logs, senders, root = self.good_logs()
        senders[logs[0]["transactionHash"]] = "0xbbbb000000000000000000000000000000000002"
        out = self.run_logs(logs, senders, 3, "0x" + "11" * 32)
        self.assertEqual(out.returncode, 1)
        self.assertIn("not a DEPOSIT_FUNDERS account", out.stderr)
        self.assertIn("expected 3", out.stderr)
        self.assertIn("does not give get_deposit_root()", out.stderr)

    def test_logs_duplicate_pubkey(self):
        logs, senders, _ = self.good_logs()
        logs[1] = event_log(vector_entries()[0], 1, logs[1]["transactionHash"])
        out = self.run_logs(logs, senders, 2, "0x" + "00" * 32)
        self.assertEqual(out.returncode, 1)
        self.assertIn("deposited 2 times", out.stderr)
        self.assertIn("has no deposit", out.stderr)

    def test_count_decoder(self):
        result = "0x" + (32).to_bytes(32, "big").hex() + (8).to_bytes(32, "big").hex() + (63).to_bytes(8, "little").hex().ljust(64, "0")
        out = subprocess.run([sys.executable, "-I", str(MAINNET / "scripts/py/deposits.py"), "count", result],
                             capture_output=True, text=True, check=True)
        self.assertEqual(out.stdout.strip(), "63")


class ChainConfig(unittest.TestCase):
    def test_config_yaml_values_and_blob_schedule(self):
        template = (REPO / "devnet/chain-config/config.yaml").read_text()
        out = chain_config.render_config_yaml(template, {"DEPOSIT_CHAIN_ID": "1912", "CAPELLA_FORK_EPOCH": "1"}, 12)
        self.assertIn("\nDEPOSIT_CHAIN_ID: 1912\n", out)
        self.assertIn("\nCAPELLA_FORK_EPOCH: 1\n", out)
        self.assertIn("BLOB_SCHEDULE:\n  - EPOCH: 12\n    MAX_BLOBS_PER_BLOCK: 21\n", out)
        with self.assertRaises(SystemExit):
            chain_config.render_config_yaml(template, {"NO_SUCH_KEY": "1"}, None)

    def test_genesis_json_keeps_header_and_sets_times(self):
        base = json.loads((REPO / "genesis.json").read_text())
        freeze = {"timestamp": 1000, "block": 252, "total_difficulty": "123456789012345678901234567890"}
        out = chain_config.render_genesis(base, DEVNET_GENESIS, freeze, 2000, (12, 13, 14), "0x" + "42" * 20)
        self.assertEqual(out["alloc"], base["alloc"])
        self.assertEqual({k: v for k, v in out.items() if k != "config"}, {k: v for k, v in base.items() if k != "config"})
        cfg = out["config"]
        self.assertEqual(cfg["terminalTotalDifficulty"], 123456789012345678901234567890)
        self.assertEqual(cfg["shanghaiTime"], 2000 + 192)
        self.assertEqual(cfg["mergeNetsplitBlock"], 253, "first PoS block, or geth 1.17 builds it as PoW")
        self.assertEqual(cfg["cancunTime"], 2000 + 12 * 192)
        self.assertEqual(cfg["pragueTime"], 2000 + 13 * 192)
        for key in ("osakaTime", "bpo1Time", "bpo2Time"):
            self.assertEqual(cfg[key], 2000 + 14 * 192)
        self.assertEqual(cfg["chainId"], 1912)
        with self.assertRaises(SystemExit):
            chain_config.render_genesis(base, DEVNET_GENESIS, {"timestamp": 3000, "total_difficulty": "1"}, 2000, (12, 13, 14), "0x")

    def test_two_forks_in_one_epoch_refused(self):
        """Nimbus v26.11.2 exits at start on such a config (Rehearsal 1, gate G12)."""
        for epochs in ((12, 12, 12), (12, 13, 13), (12, 12, 13), (13, 12, 14), (1, 2, 3)):
            with self.assertRaises(SystemExit, msg=str(epochs)):
                chain_config.render_genesis({"config": {}}, DEVNET_GENESIS, {"timestamp": 1, "block": 1, "total_difficulty": "1"},
                                            2000, epochs, "0x")

    def test_check_forks_compares_both_rendered_files(self):
        base = json.loads((REPO / "genesis.json").read_text())
        freeze = {"timestamp": 1000, "block": 252, "total_difficulty": "1"}
        genesis = chain_config.render_genesis(base, DEVNET_GENESIS, freeze, 2000, (12, 13, 14), "0x" + "42" * 20)
        template = (REPO / "devnet/chain-config/config.yaml").read_text()
        epochs = {"CAPELLA_FORK_EPOCH": "1", "DENEB_FORK_EPOCH": "12", "ELECTRA_FORK_EPOCH": "13", "FULU_FORK_EPOCH": "14"}
        good = chain_config.render_config_yaml(template, epochs, 14)
        self.assertEqual(chain_config.check_forks(genesis, good, 2000), [])
        for key in epochs:
            bad = chain_config.render_config_yaml(template, dict(epochs, **{key: "9"}), 14)
            self.assertTrue(any(key in p for p in chain_config.check_forks(genesis, bad, 2000)), key)
        self.assertEqual(len(chain_config.check_forks(genesis, chain_config.render_config_yaml(template, epochs, 12), 2000)), 1)
        self.assertEqual(len(chain_config.check_forks(genesis, good, 2001)), 6)

    def test_e_window(self):
        """The planned genesis and E (plan section 3) against the tracked window."""
        env = (MAINNET / "config/fork-schedule.env").read_text()
        window = [re.search(rf"^E_WINDOW_{key}=(\S+)$", env, re.M)[1] for key in ("START", "END")]
        start = datetime.fromisoformat(window[0].replace("Z", "+00:00"))
        genesis = int((start + timedelta(hours=3)).timestamp())  # 10:00 WIB on the first day of the window
        for e_epoch in (451, 480, 1741):
            chain_config.check_e_window(genesis, e_epoch, e_epoch + 2, *window)
        for e_epoch, reason in ((10, "less than one day"), (450, "less than one day"), (1742, "outside the window")):
            with self.assertRaisesRegex(SystemExit, reason, msg=str(e_epoch)):
                chain_config.check_e_window(genesis, e_epoch, e_epoch + 2, *window)
        with self.assertRaisesRegex(SystemExit, "outside the window", msg="E before the window"):
            chain_config.check_e_window(genesis - 3 * chain_config.DAY_SECONDS, 480, 482, *window)


class ForkVersions(unittest.TestCase):
    def test_production_versions_are_set_and_unique(self):
        """R19: a deposit signed for one network must not be valid on another."""
        env = (MAINNET / "config/fork-schedule.env").read_text()
        production = re.findall(r"^[A-Z]+_FORK_VERSION=(0x[0-9a-f]{8})$", env, re.M)
        rehearsal = re.findall(r"^R_[A-Z]+_FORK_VERSION=(0x[0-9a-f]{8})$", env, re.M)
        devnet = re.findall(r"^\w+_FORK_VERSION: (0x[0-9a-f]{8})$",
                            (REPO / "devnet/chain-config/config.yaml").read_text(), re.M)
        self.assertEqual((len(production), len(rehearsal)), (7, 7))
        self.assertGreaterEqual(len(devnet), 7)
        everything = production + rehearsal + devnet
        self.assertEqual(len(set(everything)), len(everything))


class BeaconState(unittest.TestCase):
    def test_devnet_genesis_layout(self):
        fields = beacon_state.read_fields((REPO / "devnet/chain-config/genesis.ssz").read_bytes())
        self.assertEqual(len(fields["validators"]), 64)
        self.assertEqual(set(fields["balances"]), {32_000_000_000})
        self.assertEqual(fields["payload_block_hash"], fields["eth1_block_hash"])
        self.assertEqual(fields["payload_block_number"], 0)
        self.assertEqual(fields["eth1_deposit_index"], 0)

    def test_patch_eth1_and_check(self):
        data = bytearray((REPO / "devnet/chain-config/genesis.ssz").read_bytes())
        before = beacon_state.read_fields(data)
        beacon_state.patch_eth1(data, "0x" + "ab" * 32, 64)
        after = beacon_state.read_fields(data)
        self.assertEqual(after["eth1_deposit_root"], "0x" + "ab" * 32)
        self.assertEqual((after["eth1_deposit_count"], after["eth1_deposit_index"]), (64, 64))
        self.assertEqual(after["validators"], before["validators"])
        freeze = {"hash": after["payload_block_hash"], "block": 0, "state_root": after["payload_state_root"],
                  "deposit_root": "0x" + "ab" * 32, "deposit_count": 64}
        lines = [f"{p}:{c}:32000000000" for p, c in after["validators"]]
        self.assertEqual(beacon_state.check(after, freeze, lines, after["genesis_time"], after["fork_current_version"]), [])
        problems = beacon_state.check(after, dict(freeze, deposit_count=63), lines[:-1], 1, "0x00000000")
        self.assertTrue(any("eth1_deposit_count" in p for p in problems))
        self.assertTrue(any("validators differ" in p for p in problems))
        self.assertTrue(any("genesis_time" in p for p in problems))


class MoveE(unittest.TestCase):
    def test_only_the_three_forks_move_and_pins_follow(self):
        devnet = REPO / "devnet" / "chain-config"
        with tempfile.TemporaryDirectory() as tmp:
            source, out = Path(tmp) / "in", Path(tmp) / "out"
            source.mkdir()
            out.mkdir()
            genesis = json.loads((devnet / "genesis.json").read_text())
            genesis["config"]["shanghaiTime"] = 1000 + 192
            config = re.sub(r"^CAPELLA_FORK_EPOCH:.*$", "CAPELLA_FORK_EPOCH: 1", (devnet / "config.yaml").read_text(), flags=re.M)
            (source / "genesis.json").write_text(json.dumps(genesis))
            (source / "config.yaml").write_text(config)
            zero = "0" * 64
            (source / "pins.txt").write_text(
                f"{zero}  genesis.json\n{zero}  config.yaml\n{'1' * 64}  genesis.ssz\n"
                "genesis_time=1000\ne_epoch=5\nprague_epoch=6\nosaka_epoch=7\ngenesis_validators_root=0xaa\n")
            chain_config.cmd_move_e(argparse.Namespace(dir=str(source), out=str(out), e_epoch=500))
            moved = json.loads((out / "genesis.json").read_text())
            changed = {k for k in moved["config"] if moved["config"][k] != genesis["config"].get(k)}
            self.assertLessEqual({"cancunTime", "pragueTime", "osakaTime"}, changed)
            self.assertLessEqual(changed, {"cancunTime", "pragueTime", "osakaTime", "bpo1Time", "bpo2Time"})
            self.assertEqual(moved["config"]["pragueTime"], 1000 + 501 * 192)
            without_config = [{k: v for k, v in g.items() if k != "config"} for g in (moved, genesis)]
            self.assertEqual(*without_config)
            pins = (out / "pins.txt").read_text()
            self.assertIn(f"{hashlib.sha256((out / 'config.yaml').read_bytes()).hexdigest()}  config.yaml", pins)
            self.assertIn(f"{'1' * 64}  genesis.ssz", pins)
            self.assertIn("e_epoch=500\nprague_epoch=501\nosaka_epoch=502\ngenesis_validators_root=0xaa\n", pins)


class SlashingCopy(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.source, self.target = (Path(self.tmp.name) / n for n in ("source.sqlite", "copy.sqlite"))
        self.client = sqlite3.connect(self.source)
        self.addCleanup(self.client.close)
        self.client.execute("PRAGMA locking_mode=EXCLUSIVE")  # as Lighthouse
        for table in ("signed_blocks", "signed_attestations"):
            self.client.execute(f"CREATE TABLE {table} (validator_id INTEGER)")
        self.client.execute("INSERT INTO signed_attestations VALUES (1)")
        self.client.commit()

    def test_copies_a_database_that_its_client_keeps_locked(self):
        with self.assertRaises(sqlite3.OperationalError):
            sqlite3.connect(self.source, timeout=0).execute("SELECT 1 FROM signed_blocks").fetchall()
        self.assertEqual(slashing_copy.copy_once(self.source, self.target), 1)

    def test_a_copy_during_a_write_does_not_count(self):
        states = iter([(1, 1), (2, 1)])
        with mock.patch.object(slashing_copy, "state", lambda _: next(states)):
            self.assertIsNone(slashing_copy.copy_once(self.source, self.target))

    def test_a_damaged_copy_does_not_count(self):
        self.client.close()
        self.source.write_bytes(self.source.read_bytes()[:4096] + b"x" * 4096)
        self.assertIsNone(slashing_copy.copy_once(self.source, self.target))


if __name__ == "__main__":
    unittest.main(verbosity=1)
