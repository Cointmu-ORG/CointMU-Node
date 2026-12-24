# mainnet/: chain 1912 PoW → PoS migration scripts

The plan is [`docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md`](../docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md)
(revision 4: 63 validators, 21 on each of `srv-a`, `srv-b`, `srv-c`). This directory holds the
scripts for **Rehearsal 1** (Dec 23 UTC, on `srv-c`). The production modes (Jan 5–24) come with the
Rehearsal 2 scripts; where a script already has one, it says so in its header.

## Rules every script follows

- `--dry-run` prints each command that changes something instead of running it. Reads still run.
  Before an earlier step has run, it says which file is missing and which script writes it, and
  goes on with placeholders or stops there with exit 0. Run it as root: without root it cannot see
  root-only state or the production user's PM2, and says so.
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
  - a rehearsal beacon node has a peer other than the other rehearsal beacon node on loopback;
  - the G12 window is open (only `g12-window.sh` and the wipe run then).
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
| `config/fork-schedule.env` | slot time, fork epochs, rehearsal fork versions; production fork versions, fixed on Dec 23 (R19) |
| `config/images.env` | pinned images (digests) |
| `config/docker.env` | pinned Docker Engine version and Docker's apt key |
| `config/requirements-bls.txt` | hash-pinned `py_ecc` for the BLS check of deposit data |
| `contracts/` | the canonical deposit contract and the four EIP system-contract deploy transactions, with hashes |
| `host/install-docker.sh` | the Docker host prerequisite |
| `host/rehearsal-fw.sh` | iptables/ip6tables isolation of the rehearsal user |
| `scripts/` | the steps below; `lib.sh` is shared |
| `test-machine/g12-nimbus.sh` | gate G12 on the test machine: the outside, keyless Nimbus |
| `offline-sign/` | the maintainers' offline batch signer (Node, `ethers` 6.17.0 with its lockfile); never used on a server |
| `scripts/py/` | standard-library helpers (keccak, RLP, deposits, unsigned batches, chain config, BeaconState patch, balance sample) |
| `test/` | offline tests: `test_py.py` and `test-scripts.sh`, `test-g12.sh`, `test-forks.sh`, `test-rehearsal-steps.sh` (fake RPC, stub docker and iptables) |
| `guard/` | keyless-sender guard (PR #9) |

## Rehearsal 1 runbook (srv-c, Dec 23 UTC)

Run as root on `srv-c`. Each command takes `--dry-run`; run it that way first. The gates are
those of plan section 5.

| # | Command | Plan | Gate |
|---|---|---|---|
| 0 | `host/install-docker.sh` (once, before Rehearsal 1) | — | — |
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
| 14 | `scripts/deploy-system.sh --rehearsal` (after epoch 1, before `E`, the first of the three forks) | 4.5 | G5 |
| 15 | `scripts/verify.sh --rehearsal`, again with `--after-e` once epoch `E`+2 (Osaka) has started: it checks Cancun, Prague and Osaka each at its own epoch | 4.9 | G5 |
| 16 | `scripts/rehearsal-margin.sh` | 4.6.1 | G11 |
| 17 | `scripts/g12-window.sh open`, `test-machine/g12-nimbus.sh` on the test machine, `scripts/g12-window.sh close` (below) | 4.7 | G12 |
| 18 | G6, G7, G9 by hand (see the PR checklist) | 4.6, 4.9 | G6, G7, G9 |
| 19 | `scripts/rehearsal-wipe.sh --yes --restart-prod-miner`, then `scripts/rehearsal-wipe.sh --verify` | 5 | — |

After step 19 the maintainers send one self-transaction from the deployer on real 1912 with the
nonce in `state/deployer-nonce` (archived by the wipe), so the rehearsal transfer can never be
replayed there (R5).

**Rehearsal 2 needs its own self-transaction.** Its transfer is signed with the nonce the deployer has
at that time, so the self-transaction of Rehearsal 1 does not protect against it.

### Step 3: signing the deployer transfer

Step 2 ends with a `TO SIGN` line: recipient (the throwaway address), value (exactly
`R_DEPLOYER_TRANSFER_WEI`, 2,018 CMU, also in hex), nonce (the deployer's, read from the copy) and chain id
1912. The maintainers sign exactly that in their own wallet, **without broadcasting it**, with gas
limit 21000 and a legacy gas price of 3 gwei, and give only the raw signed transaction (`0x…`).
A wallet that can only "send" must not be used: it would send to real 1912.

### Running steps 10 to 17 again

`scripts/rehearsal-wipe.sh --rewind` goes back to the frozen block `N`, for a new chain config on the
same freeze: it archives the results, then removes the PoS containers, their data and the chain
config. The frozen copy, the export, the deposits, the keys and production stay. Then run steps 10 to
13 without a pause: genesis is `R_GENESIS_DELAY_SECONDS` after step 10.

If genesis was missed before step 13 ran, `scripts/render-chain-config.sh --rehearsal --force` and then
steps 11 and 12 again are enough: they give the upgraded datadirs the new fork times. `start.sh`
refuses a datadir upgraded for another `genesis.json`.

### Step 17: the G12 window

1. Set `G12_TEST_MACHINE` in `host.env` to the address `srv-c` sees, read on the day from an SSH
   session of the test machine: `echo "${SSH_CONNECTION%% *}"`. Behind a NAT gateway this is the
   gateway's address, which other machines share: `g12-window.sh check` then still allows only one
   outside peer. Keep the window short.
2. `scripts/g12-window.sh open`. It needs finality past Osaka (`E`+2) and a finalized epoch
   of 256 or later, and refuses less than **14 hours after genesis**: before that, Nimbus refuses the light client
   data Lighthouse serves for the first sync committee period (Rehearsal 1).
3. On the test machine, follow the header of `test-machine/g12-nimbus.sh`. During the sync, run
   `scripts/g12-window.sh check` on `srv-c`.
4. `scripts/g12-window.sh close`, also when the test failed.

## Real 1912: signing in an offline batch

For the deposit contract (plan 4.5) and the 63 deposits (plan 4.6). The scripts and the signer send
nothing. The private key stays on the maintainer's own machine: never type it on a server, and never
put it in a file, an argument or an environment variable.

**Take the nonce and the address from the chain when you sign.** The deposit contract's address follows
from the deployer's nonce, and every deployer transaction raises that nonce, the self-transaction after a
rehearsal included. Never reuse a nonce or an address from an older note or batch. The scripts
refuse a nonce that is not the account's next one, and refuse while a transaction is pending.

1. **Once, online**, on the maintainer's machine: `cd mainnet/offline-sign && npm ci --ignore-scripts`
   (Node 20 or later).
2. Write the batch. Both commands print each transaction with its data hash, and the batch's sha256.
   - Deposit contract. Read the deployer's nonce first (`eth_getTransactionCount`, `latest`):
     `scripts/deploy-deposit.sh --print --nonce <n> --rpc <url> --batch contract.batch.json`
   - Deposits, all from the one `DEPOSIT_FUNDERS` account. It repeats every deposit check and verifies
     the contract first, and leaves out pubkeys that are already deposited:
     `scripts/check-deposit-data.sh <a.json> <b.json> <c.json> --batch deposits.batch.json --contract-env <file> --nonce <n> --rpc <url>`
3. Copy the batch file to the maintainer's machine and turn its network off.
4. `node sign-batch.mjs contract.batch.json contract.signed.json`. If the network is on, it stops and
   names the active interfaces. Compare the sha256, the data hashes and, for the contract, the address
   with step 2. Then enter the key (hidden) and type the confirmation. It refuses a gas price above
   10 gwei; the scripts use 3 gwei.
5. **Sending is a separate maintainer decision, and it cannot be undone.** Before it, check that the
   account's nonce is still the batch's first one; if not, write and sign a new batch. Then send each
   `raw` value of the signed file with `eth_sendRawTransaction`, in nonce order, and stop at the first
   refusal. A signed file is as good as a payment: anyone who has it can send it. Delete it after use.
6. Check the result: `scripts/deploy-deposit.sh --verify <address> --block <block> --rpc <url> --out <file>`
   (take the address and block from the receipt), or `scripts/verify-deposits.sh` for the deposits.

## Tests

```sh
python3 -I mainnet/test/test_py.py
mainnet/test/test-scripts.sh
mainnet/test/test-g12.sh
mainnet/test/test-forks.sh
mainnet/test/test-rehearsal-steps.sh
(cd mainnet/offline-sign && npm ci --ignore-scripts) && node --test mainnet/test/test-signer.mjs
git ls-files -z '*.sh' | xargs -0 shellcheck -x --source-path=SCRIPTDIR --severity=warning
```

No test needs root, Docker or a network beyond 127.0.0.1 (`npm ci` downloads the signer's packages). CI runs all of them.
