# mainnet/: chain 1912 PoW → PoS migration scripts

The plan is [`docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md`](../docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md)
(revision 4: 63 validators, 21 on each of `srv-a`, `srv-b`, `srv-c`). This directory holds the
scripts for **Rehearsal 1** (Dec 22, on `srv-c`). The production modes (Jan 5–24) come with the
Rehearsal 2 scripts; where a script already has one, it says so in its header.

## Rules every script follows

- `--dry-run` prints each command that changes something instead of running it. Reads still run.
- A script refuses to start without its required inputs (host settings, addresses, earlier steps).
- Each step logs `step=<name> start` and `step=<name> end status=ok|fail duration_s=N` with a UTC
  timestamp, to stderr and to `$REHEARSAL_LOG_DIR/<script>-<stamp>.log`. These lines are the
  duration records for the Rehearsal 2 step-time table.
- Idempotent where the plan needs a re-run: a step that is already done is checked, not redone.
- **Rehearsal-only scripts refuse on any host other than `srv-c`.** `lib.sh`
  `require_rehearsal_host` checks the label, host name and `/etc/machine-id` against `host.env`.
  It also refuses when `srv-c` could reach 1912 peers: a `bootnode` process runs, a
  `static-nodes.json` or `trusted-nodes.json` is in a rehearsal datadir, a rehearsal container
  has bootnode or static-peer flags, or a running rehearsal node has a peer.
- Tracked files hold no internal addresses. Host-only values go in `config/host.env` and
  `config/deposits.env` (gitignored; copy the `.example` files).

## Layout

| Path | What |
|---|---|
| `config/host.env.example` | host-only values: label, host name, machine id, production node paths, P2P ports, deployer address, UPS |
| `config/deposits.env.example` | `WITHDRAWAL_ADDRESS`, `DEPOSIT_FUNDERS` (rule R24) |
| `config/rehearsal.env` | the rehearsal user, dirs and loopback ports |
| `config/fork-schedule.env` | slot time, fork epochs, rehearsal fork versions; production fork versions stay empty until fixed (R19) |
| `config/images.env` | pinned images (digests) |
| `config/requirements-bls.txt` | hash-pinned `py_ecc` for the BLS check of deposit data |
| `contracts/` | the canonical deposit contract and the four EIP system-contract deploy transactions, with hashes |
| `host/rehearsal-fw.sh` | iptables/ip6tables isolation of the rehearsal user |
| `scripts/` | the steps below; `lib.sh` is shared |
| `scripts/py/` | standard-library helpers (keccak, RLP, deposits, chain config, BeaconState patch, balance sample) |
| `test/` | offline tests: `test_py.py` and `test-scripts.sh` (fake RPC, stub docker) |
| `guard/` | keyless-sender guard (PR #9) |

## Rehearsal 1 runbook (srv-c, Dec 22)

Run as root on `srv-c`. Each command takes `--dry-run`; run it that way first. The gates are
those of plan section 5.

| # | Command | Plan | Gate |
|---|---|---|---|
| 1 | `scripts/preflight.sh --rehearsal` | 4.1 | — |
| 2 | `scripts/rehearsal-setup.sh` (images, user and dirs, firewall, stop the production miner, copy, throwaway key, start 1.10.26 on the copy) | 5 setup | — |
| 3 | `scripts/rehearsal-setup.sh --deployer-tx FILE` (the one signed deployer transfer, R5) | 5 | — |
| 4 | `scripts/deploy-deposit.sh --rehearsal` | 4.6 | — |
| 5 | `scripts/init-validator-keys.sh --rehearsal` (3 × 21 throwaway keys) | 4.6 | — |
| 6 | `scripts/check-deposit-data.sh --rehearsal` | 4.6 | — |
| 7 | `scripts/rehearsal-deposits.sh` (63 deposits from the throwaway key, then `verify-deposits.sh`) | 4.6 | — |
| 8 | `scripts/freeze.sh --rehearsal` (block `N`, `freeze.json`, balance sample) | 4.2 | — |
| 9 | `scripts/readonly-node.sh --rehearsal` (runs `check-readonly.sh`) | 4.2.1 | G10 |
| 10 | `scripts/render-chain-config.sh --rehearsal` | 4.4, 4.6 | G3 |
| 11 | `scripts/upgrade-el.sh --rehearsal --path direct` | 4.3 | G1, G4, G8 |
| 12 | `scripts/upgrade-el.sh --rehearsal --path import` | 4.3 | G2 |
| 13 | `scripts/start.sh --rehearsal` | 4.6 | G3, G5 |
| 14 | `scripts/deploy-system.sh --rehearsal` (after epoch 1, before `E`) | 4.5 | G5 |
| 15 | `scripts/verify.sh --rehearsal`, again with `--after-e` after epoch `E` | 4.9 | G5 |
| 16 | `scripts/rehearsal-margin.sh` | 4.6.1 | G11 |
| 17 | G6, G7, G9 by hand (see the PR checklist) | 4.6, 4.9 | G6, G7, G9 |
| 18 | `scripts/rehearsal-wipe.sh --yes --restart-prod-miner`, then `scripts/rehearsal-wipe.sh --verify` | 5 | — |

After step 18 the maintainers send one self-transaction from the deployer on real 1912 with the
nonce in `state/deployer-nonce` (archived by the wipe), so the rehearsal transfer can never be
replayed there (R5).

## Tests

```sh
python3 -I mainnet/test/test_py.py
mainnet/test/test-scripts.sh
git ls-files -z '*.sh' | xargs -0 shellcheck -x --source-path=SCRIPTDIR --severity=warning
```

No test needs root, Docker or a network beyond 127.0.0.1. CI runs all three.
