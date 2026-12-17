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
  It also refuses when the rehearsal could reach a peer outside `srv-c`:
  - a `bootnode` process runs;
  - a `static-nodes.json` or `trusted-nodes.json` is in a rehearsal datadir;
  - a rehearsal container has bootnode or static-peer flags, or a beacon boot node that is not a
    127.0.0.1 multiaddr (ENRs are refused);
  - a rehearsal execution node has any peer;
  - a rehearsal beacon node has a peer other than the other rehearsal beacon node on loopback.
- Tracked files hold no internal addresses. Host-only values go in `config/host.env` and
  `config/deposits.env` (gitignored; copy the `.example` files).

## Host prerequisite: Docker

Every mainnet server needs Docker Engine: `srv-c` before Rehearsal 1, the production servers
before their own steps. Install it with `host/install-docker.sh` (`--dry-run` first, `--check`
later). It installs the versions pinned in `config/docker.env` (docker-ce 29.10.2, containerd.io
2.4.3) from Docker's official apt repository for Ubuntu or Debian, with the apt key checked
against its pinned sha256, and holds the packages.

It writes `/etc/docker/daemon.json` before the first daemon start: `"bridge": "none"`,
`"iptables": false`, `"ip6tables": false`. Docker then creates no bridge and changes no firewall
rule (no `DOCKER` chains, no `FORWARD` policy change), so the host's own rules stay in charge.
Every container these scripts start uses `--network host` or `--network none`; a test checks
that. The script refuses when Docker is already there from another source or at another version.

## Layout

| Path | What |
|---|---|
| `config/host.env.example` | host-only values: label, host name, machine id, production node paths, P2P ports, deployer address, UPS |
| `config/deposits.env.example` | `WITHDRAWAL_ADDRESS`, `DEPOSIT_FUNDERS` (rule R24) |
| `config/rehearsal.env` | the rehearsal user, dirs and loopback ports |
| `config/fork-schedule.env` | slot time, fork epochs, rehearsal fork versions; production fork versions stay empty until fixed (R19) |
| `config/images.env` | pinned images (digests) |
| `config/docker.env` | pinned Docker Engine version and Docker's apt key |
| `config/requirements-bls.txt` | hash-pinned `py_ecc` for the BLS check of deposit data |
| `contracts/` | the canonical deposit contract and the four EIP system-contract deploy transactions, with hashes |
| `host/install-docker.sh` | the Docker host prerequisite |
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
| 0 | `host/install-docker.sh` (once, before Dec 22) | — | — |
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
| 13 | `scripts/start.sh --rehearsal`: two pairs (el117 + bn, el117-b + bn-b) on the two upgraded datadirs; the beacon nodes peer with each other on loopback only | 4.6 | G3, G5 |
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
