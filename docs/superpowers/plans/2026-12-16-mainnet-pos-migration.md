# Chain 1912: in-place PoW to PoS migration and rehearsals (plan)

Status: **PLAN, revision 3 (maintainer answers of Dec 16 applied).** Nothing in this document has
been run. No server was accessed to write it, no transaction was sent, and the devnet was not
touched. Scripts are written Dec 19–21 from the reviewed version of this plan. The keyless-sender
guard is in its own PR (#9) so it can be installed now.

## 0. Summary

- Chain 1912 keeps every block and balance. The last PoW block `N` (frozen Jan 5) becomes the
  terminal block: `TTD = TD(N)`, and the beacon genesis state carries `N` as its latest execution
  payload header.
- The EIP-4788, EIP-2935, EIP-7002 and EIP-7251 contracts **cannot be deployed on 1912 before the
  freeze**. Their keyless deployment transactions run init code that uses `PUSH0` (Shanghai). 1912
  runs London rules, so the creation would fail, burn nonce 0 of the keyless sender, and the
  canonical address could never get code. Only the deposit contract can go in before the freeze.
- Fork order (maintainer decision): beacon genesis at Bellatrix on top of `N`; **Shanghai alone at
  epoch 1** (Capella); the four system contracts are deployed and verified; then **Cancun, Prague
  and Osaka together at epoch `E`** (Deneb, Electra, Fulu), around Jan 15–17.
- Until the freeze, an automated read-only guard watches the four keyless senders and posts to
  the Discord telemetry channel (section 4.5.1, PR #9).
- **Genesis validators: 63 on the three existing servers**, 21 each (`srv-a`, `srv-b`, and `srv-c`
  after its rehearsal wipe). The maintainers deposit
  63 × 32 = **2,016 CMU** from the genesis allocation through the deposit contract before the
  freeze, and the beacon genesis is built from those deposit logs. Total supply does not grow.
  More servers join after relaunch through normal deposits.
- **Finality margin is thin with three servers** (section 4.6.1). With any one server down, 42 of
  63 remain: exactly 2/3, so finality holds with no spare. One server down plus a single missed
  attestation stops finality. UPS/NUT shutdown and the alerts are therefore required on all three.
  A fourth validating server after the relaunch is the first follow-up.
- 6 s slots, Lighthouse on every validating server.
- RPC from Jan 5 to Jan 24 is **read-only**. It is served by an isolated geth 1.10.26 frozen at `N`
  and thrown away at relaunch. That node refuses sends through its own `--rpc.txfeecap`. No nginx
  filter (njs not approved).
- The beacon chain starts privately (maintainers only) about Jan 13. `E` lands Jan 15–17. The
  public relaunch is about Jan 24.
- Rehearsal 1 (Dec 22) answers the open technical questions. Rehearsal 2 (Jan 1–3) runs the final
  scripts end to end and records step times.

## 1. Server labels and host-only values

This repository is public. Tracked files never hold internal addresses, host names or the
server numbers. The plan and scripts use labels:

| Label | Role today (1912 PoW) | Role after migration |
|---|---|---|
| `srv-a` | bootnode + miner (two geth processes) | validating server, 21 genesis validators |
| `srv-b` | miner, serves P2P and RPC (one geth process) | validating server, 21 genesis validators |
| `srv-c` | node + miner (two geth processes); rehearsal host until R2 | validating server after its rehearsal wipe, 21 genesis validators |

No new server is needed before the relaunch. Later servers join through normal deposits.

The label-to-host mapping, IPs, ports that differ per host, bootnode/ENR addresses and webhook
URLs live in an untracked `mainnet/config/host.env` per server, as `devnet/config/host.env` does
for the devnet. For builds they live in repository variables (`BOOTNODE_ENODE`, `BOOTNODE_ENR`).
The CI `hygiene` job keeps rejecting private IPv4 in tracked files.

## 2. Current state (item 1)

Source: the kit README (roles, ports, PM2) and the maintainers' ops notes from Oct–Nov 2026. The
ops notes are not in this repo. **The maintainers confirm or correct this table in the PR
(Q-S1…Q-S8).**

| | `srv-a` | `srv-b` | `srv-c` |
|---|---|---|---|
| Machine | VM | LXC container | VM, on the host whose single HDD also carries ~60 containers |
| geth | 1.10.26, self-built binary | 1.10.26, official binary | 1.10.26, official binary |
| PM2 apps | `cointmu-node` (bootnode, no mining) + `cointmu-miner` | one miner process | `cointmu-node` + `cointmu-miner` |
| Datadirs | `node-data`, `miner-data-v2` | `miner-data` | `node-data`, `miner-data` |
| P2P | 30303 (node), 30304 (miner) | 30303 | 30303 (node), 30304 (miner) |
| RPC | 127.0.0.1:8545 behind nginx :8585 | geth on :8585 | node :8585 (kit role `node` puts nginx in front) |
| Mining | miner only | yes | miner only |
| Clean stop | `pm2-<user>.service` + soft-shutdown drop-in | same | same |
| Telemetry | Alloy + chain-metrics collector | same | same |

All datadirs sit under `~/cointmu-network` of the service user. Each miner has its own etherbase.
Peering is a static mesh (`static-nodes.json`, `sync-peers.sh`). Outside peers (1.x app users'
local nodes, some of which mine) connect too.

To confirm in the PR:

- **Q-S1** Is the table above still true (processes, datadir names, binaries, RPC exposure)?
- **Q-S2** Which hosts run `nginx` for RPC today, and which gateway address(es) do the 1.x app,
  CLI, explorer and bot use?
- **Q-S3** Current head height and chain-data size per datadir (for backup space and timing).
- **Q-S4** Do outside miners (1.x app users) still produce blocks? Share of blocks by
  non-server etherbases over the last week.
- **Q-S5** Free disk per server, and an off-host location for a second backup copy.
- **Q-S6** Which Proxmox host carries each server, and the NUT shutdown timeouts per guest.
- **Q-S7** Where do the explorer, the bot and the telemetry collector read the chain from?
- **Q-S8** The deployer account to use (public address only), and its current nonce and balance.

## 3. Timeline

| Date | Step |
|---|---|
| Now | Maintainers install the keyless-sender guard (PR #9) on the telemetry VM |
| Dec 18–19 | Review of this plan; Q-S1…Q-S8 confirmed in the PR |
| Dec 19–21 | Scripts written under `mainnet/` (section 8), CI (shellcheck, hygiene) green |
| **Dec 22** | **Rehearsal 1** on `srv-c` (section 5): find problems, answer the R1 gates |
| Dec 23–31 | Fixes from R1. `GENESIS_FORK_VERSION` fixed. Deposit contract deployed on the real 1912 by the deployer (R6). Announcements start |
| **By Jan 1** | Maintainers supply the deposit parameters (withdrawal address, funding accounts). Validator keys created on `srv-a` (21) and `srv-b` (21) |
| **Jan 1–3** | **Rehearsal 2** on `srv-c` with a fresh copy taken **before** any real deposit (fallback Jan 3–4, never later). Then the rehearsal wipe, checked |
| After the wipe (Jan 3, at the latest Jan 4) | Validator keys created on `srv-c` (21) |
| Jan 3–4 | After the R2 copy is taken: the 63 real deposits from the genesis allocation; `verify-deposits.sh` passes. Deployer nonce bump confirmed (R5). Final announcement |
| **Jan 5** | Freeze on every server: guard removed, pick `N`, RPC read-only, stop, back up, verify (section 4.2) |
| Jan 5–12 | EL upgrade on the three servers; chain config and `genesis.ssz` rendered from the deposit logs; app pin PR prepared |
| ~Jan 13 | Beacon genesis (private). Shanghai at epoch 1. Four system contracts deployed and verified |
| Epoch `E`, ~Jan 15–17 | Cancun + Prague + Osaka. Finality and request processing verified |
| Jan 18–20 | Verification (section 4.9); app 2.0 release candidate with final pins |
| **~Jan 24** | Public relaunch: the read-only node retired, RPC served by 1.17 with writes, gateways open, app 2.0 released, announcement. **Point of no return** |
| After relaunch | Further servers join through normal deposits |

## 4. Steps

Each step is a script in `mainnet/scripts/`, idempotent, with `--dry-run`, run per server, and it
writes a timestamped log line `step=<name> start/end duration_s=` so Rehearsal 2 yields step times.

### 4.1 Preflight (every server, every run)

`preflight.sh` (read-only) **fails** unless all of these hold:

- NTP synchronized (`timedatectl` `NTPSynchronized=yes`, offset < 100 ms);
- free disk ≥ 2.5 × datadir size;
- the expected geth versions, and PM2/systemd state;
- UPS: the host's NUT client reports the UPS (`upsc`), and the guest has a shutdown timeout ≥ the
  measured clean stop time. Required on all three servers (section 4.6.1);
- the alert cron of section 4.7 installed and its last run fresh (after genesis);
- P2P firewall rules present;
- the keyless-sender guard reports OK (section 4.5.1), until the freeze.

### 4.2 Freeze and backup (item 2), Jan 5

Order matters. Plain prose because a wrong order loses blocks:

1. Run the keyless-sender guard once more by hand (`--no-post`) and require OK. Then remove its
   cron from the telemetry VM, because from relaunch on the deployer funds those accounts on
   purpose. Check the deployer's nonce bump from Rehearsal 2 is mined on real 1912 (R5), and
   `verify-deposits.sh` reports all 63 deposits. Stop if any check fails.
2. Stop RPC: the gateways stop forwarding to the 1912 nodes. They answer a fixed "migration"
   error, which plain nginx can do. From here on no user transaction can enter a server's txpool.
3. Close P2P on every server to everything except the other servers (firewall). Outside miners
   can no longer extend the servers' chain.
4. Stop the server miners (`miner.stop()` via IPC, then the PM2 miner apps with the soft-shutdown).
5. Wait 2 minutes. Read the head on every remaining server process (local IPC). All must report
   the same number and hash. That block is `N`. If they differ, wait for the mesh to agree; never
   pick a block one server lacks.
6. Record, using geth 1.10.26 while it still reports it: `N`, `hash(N)`, `stateRoot(N)`,
   `timestamp(N)`, `totalDifficulty(N)`, `TD(N-1)`. From the deposit contract at `N`, record
   `get_deposit_count()` (must be 63), `get_deposit_root()` and its balance (must be 2,016 CMU).
   Write them to `freeze.json` and print its sha256. `TTD = TD(N)`.
7. Snapshot sample balances at `N` (section 4.9) into `balances-N.json`.
8. Stop every geth with the soft-shutdown and check `Blockchain stopped` in the log.
9. Copy `srv-a`'s stopped node datadir to the read-only node's own directory. Start the read-only
   node (section 4.2.1) and point the gateways at it. Reads are back; they were down from step 2
   (expected under an hour; R2 measures it).
10. Back up every datadir (both processes on `srv-a` and `srv-c`): `tar` + `zstd`, plus the
    nodekeys, start scripts, ecosystem files and binaries, with a sha256 manifest.
11. Copy each archive off-host (Q-S5). Verify the sha256 on both copies.
12. Restore test: unpack one archive per server into a scratch dir, start geth 1.10.26 on it with
    `--nodiscover --maxpeers 0 --http=false`, and check head = `N`, `hash(N)` and the sample
    balances. Delete the scratch copy.

Cost if a step is skipped: blocks or user transactions after `N` are lost (2–4), or rollback is
impossible (10–12).

#### 4.2.1 Read-only RPC, Jan 5–24 (maintainer decision)

The nginx method filter is dropped: it would need the njs module, which is not approved. The guard
is the read-only node itself:

- geth 1.10.26 started from a copy of a datadir at `N`, with `--nodiscover --maxpeers 0`, no
  static peers, P2P ports firewalled, no mining, no unlocked accounts, `--http.api eth,net,web3`.
  It never peers with anything, so a transaction in its pool is never mined anywhere. Its datadir
  is deleted at relaunch.
- In the same node, without a new package, `--rpc.txfeecap 1e-18`. In the geth v1.10.26 source
  (`internal/ethapi/api.go`), `SubmitTransaction` runs `checkTxFee` before it hands a transaction
  to the pool. `eth_sendRawTransaction` calls it directly, and `eth_sendTransaction` calls it after
  signing. `checkTxFee` refuses any transaction whose `gasPrice × gas` exceeds the cap, and every
  transaction with a non-zero fee does. A zero-fee transaction passes the cap. It can still only
  sit in this isolated pool, and London blocks need a fee cap at or above the base fee anyway.
  `eth_sendTransaction` fails even earlier, at the account lookup, because the node holds no
  accounts. The refusal reads `tx fee (0.00 ether) exceeds the configured cap (0.00 ether)`.
  The announcement explains it (R18).

`check-readonly.sh` runs at R1, R2 and freeze step 9:

- Each listed read answers at `N`.
- `eth_sendRawTransaction` with a transaction signed by an **unfunded** throwaway key is refused.
  So even a bug could not move funds.
- `eth_sendTransaction` is refused.
- `admin_peers` is empty.

The explorer, the bot and the telemetry read from the same node during the window.

### 4.3 geth 1.10.26 → 1.17.11 on the existing data (item 3)

Facts checked in the geth v1.17.11 source (commit `8f1cb155`):

- `node/database.go` still opens an existing **leveldb** database, and `core/rawdb` still reads
  the legacy freezer location and hash-scheme trie nodes. So 1.17 is **expected** to open the 1.10
  datadir directly. This is not proven for our data: R1 gate G1.
- `consensus/beacon` decides PoW vs PoS per header by `difficulty > 0` vs `== 0` and no longer
  checks TTD. Pre-merge headers go to the ethash engine. So pre-merge history stays valid.

Path A (direct open), tried first in R1 on a copy:

1. On a copy, start geth 1.17.11 with the new `genesis.json` applied by `geth init` (same genesis
   block hash, new fork fields). Check: head = `N`, `hash(N)`, `stateRoot(N)`, sample balances at
   `N`, `eth_getBlockByNumber` for blocks 1, `N/2`, `N`.
2. A database opened by 1.17 may be changed in a way 1.10 cannot read back. Rollback therefore
   always uses the backup archives, never a downgrade on the same datadir.

Path B (export/import), only if path A fails:

1. `geth export` with 1.10.26 (blocks 0…`N`) to an RLP file, sha256 recorded.
2. `geth init` (new genesis.json) + `geth import` with 1.17.11 into a new datadir: every block is
   re-executed.
3. Same checks as path A. `hash(N)` and `stateRoot(N)` equal to `freeze.json` prove the import.

Time estimate for ~500k blocks: the ops notes record a 1.10.26 full sync of 282k blocks in about
7 minutes (≈ 670 blocks/s, mostly empty blocks). Export plus import should be in the same order:
**15–60 min on SSD-backed hosts; budget up to 3 h on `srv-c`** (shared HDD). R1 measures it
(gate G2).

Run the upgrade on one server first (`srv-a`), compare `hash(N)`/`stateRoot(N)`, then on `srv-b`
and `srv-c`. A server whose result differs is rebuilt from `srv-a`'s copy.

History: the servers keep the full pre-merge history, so a later node (new servers, the app's full
mode) can sync it. geth 1.17 has `--history.chain` (chain history retention); R1 checks which value
keeps and serves every pre-merge block (gate G8).

### 4.4 The new 1912 chain config (item 4)

Rendered by `render-chain-config.sh` from `freeze.json`, the deposit logs, the deposit contract
address and the fork schedule. Output: `mainnet/chain-config/` with `genesis.json`, `config.yaml`,
`genesis.ssz`, and `pins.txt` (sha256 of each). `bootnodes.txt` and `boot_enr.yaml` are rendered
from `host.env` and the repository variables `BOOTNODE_ENODE` / `BOOTNODE_ENR` and are **not**
committed (bootnode addresses are not public).

Times: 6 s slots, so one epoch is 192 s and `time(epoch) = genesis_time + epoch × 192`.

`genesis.json` = today's `genesis.json` with the same `alloc`, `extraData` and header fields (so the
genesis block hash `e878d2..dd36ac` does not change), plus in `config`:

| Field | Value |
|---|---|
| `terminalTotalDifficulty` | `TD(N)` |
| `shanghaiTime` | `time(1)` (Capella epoch 1) |
| `cancunTime`, `pragueTime`, `osakaTime` | `time(E)` (Deneb, Electra and Fulu at epoch `E`) |
| `bpo1Time`, `bpo2Time` | `time(E)`, mainnet's BPO1/BPO2 values (as the devnet) |
| `blobSchedule` | as the devnet (cancun, prague, bpo1, bpo2) |
| `depositContractAddress` | the address deployed in section 4.5 |

The script asserts each EL time equals its CL epoch time, `timestamp(N) < genesis_time`, and
`time(E)` lies in the Jan 15–17 window with at least one day after `time(1)`.

`config.yaml`: mainnet preset, `SLOT_DURATION_MS: 6000`, `CONFIG_NAME` of our choice,
`GENESIS_FORK_VERSION` and the later fork versions new (never the devnet's), fixed **before** any
validator key is created because every deposit signature commits to it (R19),
`TERMINAL_TOTAL_DIFFICULTY: TD(N)`, `ALTAIR/BELLATRIX_FORK_EPOCH: 0`, `CAPELLA_FORK_EPOCH: 1`,
`DENEB/ELECTRA/FULU_FORK_EPOCH: E`, `GLOAS` and later off, `DEPOSIT_CHAIN_ID`/`DEPOSIT_NETWORK_ID:
1912`, `DEPOSIT_CONTRACT_ADDRESS`, `MIN_GENESIS_ACTIVE_VALIDATOR_COUNT: 63`, `MIN_GENESIS_TIME` and
`GENESIS_DELAY` so that genesis lands about Jan 13.

`genesis.ssz`: genesis state at Bellatrix whose `latest_execution_payload_header` is block `N`
(`block_hash = hash(N)`, `state_root`, `receipts_root`, `logs_bloom`, `prev_randao = mixHash`,
`block_number`, `gas_limit`, `gas_used`, `timestamp`, `extra_data`, `base_fee_per_gas`,
`transactions_root`). Starting at Bellatrix keeps the header type equal to a pre-Shanghai block (no
withdrawals or blob fields). The validators come from the `DepositEvent` logs of the deposit
contract up to `N`, processed as the spec's genesis deposits: `eth1_data = { deposit_root,
deposit_count, block_hash = hash(N) }` and `eth1_deposit_index = deposit_count`, so the first
deposit after genesis continues the same tree. The tool is chosen in R1 (gate G3): it must build
the state from deposit logs (or a verified deposit list) and an explicit execution header.
Candidates: Lighthouse `lcli`, `eth-beacon-genesis`, or a small script around a spec
implementation. The script then loads `genesis.ssz` in a Lighthouse beacon node and checks:
`block_hash == hash(N)`, 63 validators, the deposit root, and every genesis balance at 32 CMU.

Pins for the app (as App #228/#238 did for the devnet): the `MAINNET` profile on the App's
`MainPoS` branch lists five placeholder files (`config.yaml`, `genesis.ssz`, `boot_enr.yaml`,
`genesis.json`, `bootnodes.txt`) with `chainParams: null`. One App PR does the following:

- replaces `config.yaml`, `genesis.ssz` and `genesis.json` with their pins from `pins.txt`;
- sets `chainParams`: `genesisValidatorsRoot`, `beaconGenesisTime`, `slotDurationMs: 6000` and
  `depositContract { address, block }`;
- takes the bootnodes from the repository variables `BOOTNODE_ENODE` / `BOOTNODE_ENR` at build,
  as on the devnet.

Same for the Contracts repo if it pins mainnet values. The PR merges only after the real render,
never with rehearsal values.

### 4.5 System contracts (item 5)

Canonical addresses (identical to the devnet genesis alloc) and keyless senders (from the EIPs):

| Contract | Address | Init code uses `PUSH0` | Deploy on 1912 | Missing code at activation |
|---|---|---|---|---|
| Deposit contract | deployer-derived (not mainnet's `0x0000…219ab…`) | no (Solidity 0.6.11) | **before freeze** (Dec 23–31) | beacon deposits impossible |
| EIP-4788 beacon roots | `0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02`, sender `0x0B799C86a49DEeb90402691F1041aa3AF2d3C875` | yes | **after epoch 1, before `E`** | no-op in geth 1.17.11 (R16); not relied on |
| EIP-2935 history | `0x0000F90827F1C53a10cb7A02335B175320002935`, sender `0x3462413Af4609098e1E27A490f554f260213D685` | yes | same | call fails silently |
| EIP-7002 withdrawals | `0x00000961Ef480Eb55e80D19ad83579A64c007002`, sender `0x8646861A7cF453dDD086874d622b0696dE5b9674` | yes | same | **every Prague block invalid** |
| EIP-7251 consolidations | `0x0000BBdDc7CE488642fb579F8B00f3a590007251`, sender `0x13d1913d623E6a9D8811736359E50fD31Fe54fCA` | yes | same | **every Prague block invalid** |

Each keyless transaction is legacy, nonce 0, no chain ID (pre-EIP-155), gas `0x3d090` (250,000),
gas price 1000 gwei. Its sender needs exactly 0.25 CMU.

Deposit contract (before freeze, real 1912):

1. The deployer account (Q-S8) deploys the canonical deposit-contract creation code from the
   consensus-specs release. Who pays: the deployer (gas only).
2. Verify: `keccak(eth_getCode)` equals the keccak of the runtime code in the devnet
   `genesis.json` alloc; `get_deposit_count()` = 0; `get_deposit_root()` = the empty-tree root;
   record the address and the deploy block (both go into `chainParams.depositContract`).

The four keyless contracts (after relaunch, private window between epoch 1 and `E`):

1. The deployer sends 0.25 CMU to each of the four senders. Who pays: the deployer (1 CMU + gas).
2. Submit the four raw transactions (copied from the EIPs, sha256 of each pinned in the script)
   to one server's local RPC, started for this step with `--rpc.allow-unprotected-txs`.
3. Verify each: contract code keccak equals the devnet alloc code at the same address; contract
   nonce 1; sender nonce 1. `E` stands only after all four pass.
4. If any fails or is late: `E` is moved later in `config.yaml` and `genesis.json` on every server
   before it arrives (all nodes are the maintainers' at that point, and the app pins are not
   released yet, R4).

#### 4.5.1 Keyless-sender guard, from now until the freeze (PR #9)

The presigned deploy transactions are public. If anyone funds one of the four senders on 1912
and broadcasts its transaction while 1912 still runs London rules, the creation fails, nonce 0 is
spent and that contract address is lost for good.

`mainnet/guard/guard-keyless.sh` (PR #9) is read-only and sends no transaction. For each of the
four senders it reads, on 1912:

- the balance;
- the nonce at `latest` and at `pending`;
- the code at the contract address.

It uses the first RPC in `RPC_URLS` that answers `eth_chainId` `0x778`; at least two servers are
configured.

The maintainers install it on the telemetry VM with `cointmu-guard-keyless.cron`, as the
unprivileged user `cointmu-guard`. The webhook is the Discord telemetry channel's, in a 0600 file.
Install steps are in `mainnet/guard/README.md`. The cron schedule:

- every 5 minutes: CRITICAL and LOST post **at once** and repeat every hour while they last; WARN
  posts when it appears or changes; ERROR (no RPC answers as 1912) posts after one hour; "resolved"
  posts when the level is back to OK;
- daily at 06:00: a report at any level, as a heartbeat.

CI tests it against a fake RPC (`mainnet/guard/test/`). Until it is installed, a maintainer runs
this by hand once a day against any 1912 node (`RPC_URL` from `host.env`, never committed):

```bash
# Read-only. Every result must be "0x0".
for a in 0x0B799C86a49DEeb90402691F1041aa3AF2d3C875 0x3462413Af4609098e1E27A490f554f260213D685 \
         0x8646861A7cF453dDD086874d622b0696dE5b9674 0x13d1913d623E6a9D8811736359E50fD31Fe54fCA; do
  for q in "eth_getBalance latest" "eth_getTransactionCount latest" "eth_getTransactionCount pending"; do
    read -r method tag <<< "$q"
    printf '%s %s %s: ' "$a" "$method" "$tag"
    curl -s -H 'Content-Type: application/json' \
      --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":[\"$a\",\"$tag\"]}" \
      "$RPC_URL"
    echo
  done
done
```

What a level means and what happens (R17):

| Level | Seen | Meaning | Action |
|---|---|---|---|
| OK | balance 0, both nonces 0 | nothing to do | none |
| WARN | 0 < balance < 0.25 CMU, nonces 0 | the deploy transaction cannot pay 250,000 gas × 1000 gwei, so no miner can include it | maintainers watch the channel; a top-up to 0.25 CMU turns it CRITICAL within 5 minutes |
| CRITICAL | balance ≥ 0.25 CMU, or `pending` nonce > 0 | the deploy transaction can land in any next block | the maintainers decide within the hour. Option 1: an **emergency freeze now** (section 4.2 steps 2–4 at once, `N` = the agreed head before the transaction is mined); any deposits and R2 not yet done move into the migration window, or the schedule slips. Option 2: accept the risk until Jan 5 |
| LOST | `latest` nonce > 0 and no code at the contract address | the creation failed on London rules; the address is lost on this chain | the maintainers choose. **(a)** A terminal block before the burn: `N` = the block before the failed creation, and every server is set back to it (`debug_setHead` on 1.10.26) before the backup. All later blocks are dropped, including user transactions and any deposits after it; these must be repeated and announced. **(b)** Keep the chain. For 7002 or 7251, Prague/Osaka can never activate with stock clients, so 1912 stays at Shanghai. For 4788 or 2935, the forks still activate (the calls are no-ops), but the contract is missing for good |

Option (a) is the only way to keep Prague on 1912 after a 7002/7251 burn. The 5-minute check is
there to catch CRITICAL before it becomes LOST.

### 4.6 Validator keys, deposits, beacon genesis, start order, slashing protection (item 6)

Client: **Lighthouse** beacon node and validator client on every validating server, as on the
devnet. Genesis validators: **63** = `srv-a` 21 + `srv-b` 21 + `srv-c` 21 (the devnet has 64; the
mainnet count is chosen for the finality margin, section 4.6.1).

Parameters (maintainers supply them before Jan 1; they go into the untracked
`mainnet/config/deposits.env`):

- `WITHDRAWAL_ADDRESS`: the maintainer address for `0x01` credentials (no Safe exists on 1912 yet);
- `DEPOSIT_FUNDERS`: the account(s) of the genesis allocation that send the 63 deposits
  (2,016 CMU + gas).

`init-validator-keys.sh`, `check-deposit-data.sh` and `verify-deposits.sh` refuse to run if either
parameter is missing, not a valid checksummed address, or the zero address (R24).

Keys (`init-validator-keys.sh --count 21`, run **on each validating server**):

1. Generate a fresh mnemonic and keystores for that server's validators into a root-only secrets
   dir, signed for the 1912 `GENESIS_FORK_VERSION`. Nothing secret leaves the server. No key is
   copied to another server.
2. Withdrawal credentials: `0x01` + 11 zero bytes + `WITHDRAWAL_ADDRESS`.
3. Output only the public deposit data (pubkey, withdrawal credentials, amount 32 CMU, signature,
   `deposit_data_root`), as JSON with its sha256.
4. Back up the mnemonic offline (paper or encrypted media, the maintainers' choice); it is the only
   way to rebuild the keys.

On `srv-c`, keys are created only after the Rehearsal 2 wipe. `rehearsal-wipe.sh --verify` must
pass first: no rehearsal keystore, slashing DB, beacon or EL data, user or firewall rule left. The
production keys go to a different path than the rehearsal ever used (R23). The production 1912
datadirs of `srv-c` are not part of the wipe; they go through the freeze like the others.

Deposits (real 1912, **Jan 3–4, after the R2 copy is taken**, before the freeze):

1. `check-deposit-data.sh` checks each entry before any CMU moves:
   - the BLS signature is valid for the 1912 deposit domain;
   - the amount is 32 CMU;
   - the credentials match `WITHDRAWAL_ADDRESS`;
   - `deposit_data_root` is correct;
   - no pubkey appears twice;
   - per server, the count is 21 / 21 / 21.

   A deposit with a bad signature is ignored at genesis, and its 32 CMU stay locked in the
   contract.
2. The maintainers send `deposit()` with 32 CMU per validator from `DEPOSIT_FUNDERS`. The script
   prints the calldata; the maintainers sign in their own wallets. No server key signs it.
3. `verify-deposits.sh` (read-only) reads the `DepositEvent` logs and checks:
   - every expected pubkey appears once, with amount 32 CMU;
   - each deposit was sent by a `DEPOSIT_FUNDERS` account;
   - `get_deposit_count()` = 63;
   - the contract balance = 2,016 CMU.

Beacon genesis: built from those deposit logs at `N` (section 4.4). Total supply does not grow:
the genesis stake is the 2,016 CMU locked in the deposit contract.

Start order on each server (systemd units, not PM2, for the new stack):

1. Preflight (NTP, UPS/NUT gates).
2. geth 1.17.11 on the upgraded datadir: JWT secret, P2P static peers = the other servers only,
   engine API on localhost. Wait until head = `N`.
3. Lighthouse beacon node: `config.yaml` + `genesis.ssz`, genesis sync (no checkpoint), peers from
   `boot_enr.yaml`, `--prune-payloads=false`, `--supernode` and the P2P flags of section 4.7
   item 7.
4. Wait until every server's beacon node has 2 peers (the other two servers) and is at genesis.
5. Lighthouse validator client last, with doppelganger protection on and a new, empty slashing DB.

Across servers: all EL + beacon nodes run before `genesis_time`; validator clients start before
it. Slashing protection:

- One validator client per key set, started only by its systemd unit (R12).
- The slashing DB is backed up with the keys after the first finalized epoch and daily.
- Before any move or reinstall: stop the client, export the EIP-3076 interchange, import it on the
  target, delete the keys on the source, then start the target.

#### 4.6.1 Finality margin with three servers

Justification needs at least 2/3 of the active balance to attest to the target. The consensus
spec (`weigh_justification_and_finalization`) checks `attesting × 3 ≥ total × 2`, with `≥`, so
exactly 2/3 is enough. With 63 equal validators that means 42 attesting validators: one server's
share. Gate G11 tests this on Lighthouse in Rehearsal 1.

| Down | Online | Share | Spare | Result |
|---|---|---|---|---|
| none | 63 | 100 % | 21 | finality with room for one server's outage |
| any one server (21) | 42 | 66.7 % (exactly 2/3) | **0** | finality only if every one of the 42 attests to the correct target in time, every epoch |
| one server + one missed attestation | ≤ 41 | < 2/3 | — | **no finality** for that epoch |
| any two | 21 | 33.3 % | — | no finality; blocks still come in the online server's slots |

**Risk, stated plainly:** with one server down, a single missed or wrong-target attestation from
the other 42 stops finality for that epoch. A late block, a short network hiccup, a validator
client restart or one slow disk on the remaining two servers is enough. If finality is missing
for 4 epochs (about 13 minutes at 6 s slots), the inactivity leak starts. It drains the offline
validators until the online share passes 2/3 again. A long outage (days) can push them to the
ejection balance (16 CMU) and exit them. With one server down, its share of slots (a third) also
stays empty.

Why 63 and not 64: with 64 (22/21/21), the server holding 22 leaves 42 of 64 (65.6 %) when it is
down, and finality stops at once. With 63 (21/21/21), every server is equal, and any single outage
leaves exactly 2/3.

Consequences in this plan (R22):

- UPS/NUT clean shutdown and the alerts of section 4.7 are **required on all three servers**.
  `preflight.sh` refuses to start the stack without them.
- Each server carries 21 validators, so no server is special. `srv-c` sits on the host with the
  shared HDD and is the most likely to be slow; its disk alerts matter as much as the others'.
- Maintenance runs on one server at a time, only while the other two are healthy (all their
  validators live, finality lag ≤ 2 epochs). It is kept short, because during it finality has no
  spare. It never runs in the private window before `E` is verified.
- **First follow-up after the relaunch: a fourth validating server**, joining through normal
  deposits. With four servers of about equal stake, one server down leaves about 75 %, so a single
  missed attestation no longer stops finality.

### 4.7 Lessons from the devnet stall, applied to every 1912 server (item 7)

Required on `srv-a`, `srv-b` and `srv-c` (section 4.6.1):

1. **Clean stop on power loss.** Each Proxmox host's NUT client already shuts guests down. The plan
   adds: guest shutdown timeout ≥ measured clean-stop time of EL + beacon node (R1 measures it);
   `TimeoutStopSec` on the units ≥ that; VMs have the guest agent. R1 tests a `shutdown` of the
   rehearsal stack and checks that geth logs a clean stop and restarts at its head.
2. **Two independent synced ELs** at least: every validating server runs its own geth, peered with
   the others, so a rolled-back geth refills from a peer.
3. **Payload history on the beacon:** Lighthouse `--prune-payloads=false` on every server.
4. **NTP** synchronized on every host: preflight gate plus an alert.
5. **Restart after boot** via a boot unit that, like `devnet/host/nimbus-boot.sh`, starts the
   validator client unless its last exit was Lighthouse's doppelganger exit (code checked in R1) or
   a hold file exists.
6. **Alerts** to the Discord telemetry, every 5 minutes, like `devnet/host/devnet-alert.sh`:
   - EL head unchanged for 5 minutes;
   - finality lag > 2 epochs (the margin is thin);
   - fewer validators live on a server than it carries;
   - any EL, beacon or validator process exited;
   - NTP not synchronized;
   - EL peers < 2;
   - free disk < 10 %.

   Until the freeze, the keyless-sender guard (4.5.1) runs as well.
7. **Serving new full nodes from the app.** Each server's Lighthouse beacon node:
   - custodies every data column from genesis: `--supernode` (Lighthouse 8.3.3; not
     `--semi-supernode`, which custodies half). After Osaka (Fulu) an outside Nimbus range-syncs
     only from a peer that can serve the column sidecars of the whole range, and drops a peer
     that cannot (score falls to `PeerScoreLow`). On the devnet (App plan D13) a Nimbus that
     custodied 8 groups from a late `earliest_available_slot` could not serve one, and outside
     nodes stalled; the Lighthouse supernode could.
   - exposes its P2P port with a correct ENR: `--port`, `--enr-address=<host IP>` (TCP and UDP
     ports default to `--port`), QUIC either published too or `--disable-quic`, and the same port
     on the host as in the ENR. The port is open for TCP and UDP in the server firewall from the
     public relaunch (not in the private window, see 4.2 step 3).
   - keeps its network key (`--network-dir` on a path that is backed up and survives a
     reinstall), so the ENR in `BOOTNODE_ENR` does not change.

   Check per server: `/eth/v1/node/identity` lists `/ip4/<host IP>/tcp/<port>` and
   `/ip4/<host IP>/udp/<port>`, and `/lighthouse/custody/info` shows `custody_group_count` 128
   and `earliest_custodied_data_column_slot` 0. `BOOTNODE_ENR` lists all three beacon ENRs.

### 4.8 Gateways, explorer, bot, telemetry (item 8)

- Each public server gets the devnet pattern: a TLS front for JSON-RPC and a read-only beacon API
  proxy (`devnet/nginx/beacon-location.inc`). The certificate key is created on the server; the
  script prints the SPKI pin (base64 SHA-256). Pins and gateway addresses go into the app build
  secrets (`gatewayEndpoints.ts` is generated at build), never into a tracked file.
- The legacy plain-HTTP RPC for 1.x wallets and the CLI stays at the address they use today
  (Q-S2). It is read-only from the isolated node (section 4.2.1) from Jan 5 to the relaunch, then
  served by geth 1.17 with writes back on.
- Checks (`check-services.sh`):
  - TLS handshake and SPKI pin per gateway;
  - `eth_chainId = 0x778`;
  - beacon `/eth/v1/beacon/genesis` = pinned genesis root and time;
  - the explorer indexes across `N` without a reorg error, and shows proposers (fee recipients)
    instead of miners;
  - the bot reads the head and has no mining feature left on;
  - the telemetry collector points at the new RPC ports (the miner ports disappear), and Alloy
    reads the new unit logs.

### 4.9 Verification after relaunch (item 9)

`verify.sh`, run in the private window and again after the public relaunch:

1. **Finality:** the finalized epoch advances, with lag ≤ 2 epochs. All 63 validators are live, and
   every beacon node has the same finalized root.
2. **Balances:** `balances-N.json` holds a fixed sample:
   - the 20 largest holders;
   - the deployer;
   - every deposit funder;
   - every known contract;
   - 50 random accounts with activity.

   At block `N` on 1.17, every balance, nonce and code hash equals the 1.10.26 value. At the head,
   the accounts without new transactions are unchanged.
3. **Supply:** the deposit contract balance at `N` = 2,016 CMU = the sum of genesis balances in
   `genesis.ssz`. All 63 genesis validators are active at epoch 0.
4. **1.x compatibility:** against the legacy RPC, replay the JSON-RPC calls the 1.x app and the CLI
   make: balance, nonce, gas price/estimate, `sendRawTransaction` (legacy and EIP-1559), receipt,
   logs, block by number/hash. Expected to fail only:
   - mining calls (`eth_mining`, `eth_hashrate`, `miner_*`);
   - any response field geth 1.17 no longer returns (listed by gate G7).

   The list of calls comes from the 1.x app and CLI code, fixed before R2.
5. **App 2.0 light mode** against the TLS gateways with the release-candidate pins: connects, pins
   match, balance and send work, beacon data shows.
6. After `E`: one new deposit through the deposit contract is processed (EIP-6110), and one
   partial withdrawal request through 7002 is processed (a maintainer validator).

### 4.10 Rollback (item 10)

`rollback.sh <server>`:

1. Stop the validator client, beacon node and geth 1.17 (and disable their units).
2. Move the 1.17 datadir aside (keep it for analysis).
3. Restore the 1.10.26 archives (sha256 checked), binaries, start scripts and PM2 ecosystem files.
4. Start the nodes, then the miners. Keep P2P open to the servers only until the server miners have
   added blocks on top of `N`, then reopen it. Check the 1.10.26 flag that pins `N`'s hash
   (`--eth.requiredblocks`) in R1 and use it.
5. Point the gateways back at the restored nodes, stop and delete the isolated read node, then
   announce.

Rollback is lossless for users until the public relaunch, because until then only maintainer
transactions (system-contract deploys) exist on the PoS chain. One cost stays: the 2,016 CMU of
genesis deposits remain locked in the deposit contract on the PoW chain, which has no withdrawal
path (R21). **Point of no return: the public relaunch (~Jan 24)**, when RPC writes come back,
gateways accept user transactions and app 2.0 ships with the pins. After it, a rollback would drop
users' PoS transactions and is not offered. Backups are kept until 30 days after relaunch.

### 4.11 User communication (item 11)

Through the existing announcement feed, plus the channels the maintainers use:

| When | Message |
|---|---|
| Dec 23 | Date of the freeze; balances are kept; mining ends Jan 5; the 1.x local node stops working |
| Jan 2 | Reminder; transactions are refused after the freeze time; blocks mined after the freeze are discarded |
| Jan 5 (freeze) | Chain paused at block `N`; balances stay visible; sends are refused until relaunch (the error reads "tx fee … exceeds the configured cap"); relaunch planned ~Jan 24 |
| Weekly | Progress |
| ~Jan 24 | Relaunch; update to app 2.0; what works in 1.x |

What 1.x users see Jan 5–24:

- The app and the CLI still show balances and history at `N` through the read-only RPC. Reads are
  briefly down during freeze steps 2–9.
- A send fails with the fee-cap error.
- Mining stops.
- A 1.x local node stays at `N`, or follows an outside PoW fork that is discarded.

After relaunch: the 1.x RPC wallet and the CLI work for balances and sends. Mining and the 1.x
local node do not, because geth 1.10.26 cannot follow PoS.

## 5. Rehearsals on `srv-c`

Rules (decided): chain ID 1912; no bootnodes; P2P firewalled from all other servers and never
peered with `srv-a`/`srv-b`; maintainers only; no transactions from any user account; throwaway
validator keys deleted afterwards.

Setup:

1. Stop the production miner on `srv-c` for the rehearsal; its production node keeps running
   (R11).
2. Take the copy: soft-stop the production node, copy `node-data`, start it again (a few minutes).
3. The rehearsal stack runs as its own user, with its own dirs and ports. It uses
   `--nodiscover --maxpeers 0` for 1.10.26, no static peers, and a firewall rule that drops its P2P
   ports for every source.
4. The host's IO caps exempt this VM. Run the export/import with a temporary IO limit or at
   night (R11).
5. Validators: 63 throwaway keys in three Lighthouse validator clients of 21 each, so the
   rehearsal mirrors production and the finality margin can be measured (gate G11). Same fork order
   as production (Shanghai at epoch 1, Cancun/Prague/Osaka at a short `E`), 6 s slots.

Deployer and nonce (R5): the rehearsal signs **exactly one** transaction from the deployer. It is
a transfer to a throwaway rehearsal key of 63 × 32 + 2 = 2,018 CMU. That transfer exists on the
copy only, but the deployer must hold that balance on 1912 when the copy is taken. The throwaway
key does every other rehearsal transaction: the deposit contract on the copy in R1, the rehearsal
deposits, and the four sender fundings. After each rehearsal the maintainers send one
self-transaction from the deployer on real 1912, so the rehearsal transaction can never be
replayed there. A replayed funding of a keyless sender on PoW 1912 would let anyone burn a
system-contract address (section 4.5.1).

Deposits: R1 and R2 build their genesis from the throwaway deposits on the copy, with the same
scripts as production. The R2 copy is taken **before** any real deposit (R20). A copy holding real
deposits would put the production validators into the rehearsal genesis, offline, and the
rehearsal chain could not finalize.

Rehearsal 1 (Dec 22) gates:

| Gate | Question | If it fails |
|---|---|---|
| G1 | 1.17.11 opens the 1.10 datadir; `hash(N)`, `stateRoot(N)` and samples equal | export/import (G2) |
| G2 | export/import time and result | if > 3 h on `srv-c`, plan Jan 5–12 around it |
| G3 | genesis tool builds a Bellatrix state on `N` from deposit logs | build it with `lcli` sub-commands or a small spec-based script; re-test before R2 |
| G4 | EL accepts the new fork fields on the existing DB (`geth init`) | path B always |
| G5 | first PoS block `N+1` produced; Shanghai at epoch 1; four keyless deploys; Cancun/Prague/Osaka at `E`; finality | fix config; re-run |
| G6 | clean stop/start under a guest shutdown; Lighthouse doppelganger exit code | adjust timeouts/units |
| G7 | 1.x RPC call list against 1.17 | list the breaks for the announcement |
| G8 | history flag so pre-merge blocks are served | — |
| G9 | a fresh node syncs the whole chain from the rehearsal node (checkpoint + EL backfill), as later servers will | ship datadir copies to new servers |
| G10 | read-only node: reads answer at `N`; sends refused by `--rpc.txfeecap`; no peers | fix the node flags before Jan 5 |
| G11 | stop one 21-validator client: finality holds with the other 42 attesting (exactly 2/3); then disable one more validator in a running client (Lighthouse VC API, `enabled: false`): finality stops; re-enable and restart: finality resumes | if finality does not hold at 42/63, the margin of section 4.6.1 is wrong: stop and re-plan the count before any real deposit |
| G12 | after `E` (Osaka): an outside keyless Nimbus (no validator keys, the rehearsal `config.yaml` and `genesis.ssz`) syncs to the head from a recent finalized checkpoint (`--external-beacon-api-url` + `--trusted-block-root`, as the app does), peering only through the rehearsal beacon nodes' ENRs. The rehearsal beacons run with the section 4.7 item 7 flags; `/lighthouse/custody/info` shows 128 groups from slot 0. For this gate only, the rehearsal P2P firewall lets in the one maintainer test machine, never `srv-a`/`srv-b`; the rule is removed afterwards and checked by `rehearsal-wipe.sh --verify` | fix the beacon flags or firewall and re-run before R2; production must not relaunch with app full mode unable to sync |

Rehearsal 2 (Jan 1–3, fallback Jan 3–4) runs the final scripts end to end in the production order,
every step timed. Its fresh copy contains the real deposit contract (R6) and no real deposit.
Output: the step-time table that fixes the Jan 5–20 schedule, and a go/no-go.

The rehearsal wipe follows directly: EL data, CL data, keys, slashing DB, rehearsal dirs, users and
firewall rules of the rehearsal, checked by `rehearsal-wipe.sh --verify`. `srv-c` then creates its
21 production keys (section 4.6). If R2 runs on the fallback date, keys and `srv-c`'s deposits move
to Jan 4, leaving under a day before the freeze (R23).

## 6. Rulings in this plan, with the cost if wrong

| # | Ruling | Cost if wrong |
|---|---|---|
| R1 | Tracked files use `srv-a`…`srv-c`; real names only in `host.env` and repository variables | Reviewers need the mapping; low |
| R2 | 4788/2935/7002/7251 deployed after Shanghai, not before the freeze | If deployed pre-freeze: canonical addresses burnt forever, Prague can never activate on 1912 |
| R3 | Beacon genesis at Bellatrix on `N`; Shanghai alone at epoch 1; Cancun, Prague and Osaka together at `E` | Chain does not start or forks at a fork epoch; found in R1, costs a re-render |
| R4 | Private genesis ~Jan 13, `E` ~Jan 15–17, public relaunch ~Jan 24, app pins released only after `E` is verified | Less time for the EL upgrade on slow hosts; a late contract moves `E` and maybe the relaunch |
| R5 | Rehearsal signs exactly one deployer transaction; throwaway key does the rest; one self-tx after each rehearsal | If more deployer txs are signed, one self-tx leaves the rest replayable on 1912 (nonce shift, keyless-sender funding, burn risk) |
| R6 | Deposit contract deployed on real 1912 Dec 23–31, between R1 and R2 | R2 would not start from the production state; deposit address in pins wrong |
| R7 | Keyless-sender guard every 5 minutes plus a daily report, from install to the freeze (PR #9) | A burn goes unseen until Prague fails |
| R8 | Freeze order: RPC stopped, P2P closed, miners stopped, `N` = head agreed by all servers | Lost user transactions or an `N` some server lacks |
| R9 | Two backup copies, sha256 manifest, restore test on 1.10.26 | No working rollback |
| R10 | Upgrade always on a copy first; rollback only from archives, never a binary downgrade | A changed DB that neither version opens |
| R11 | `srv-c` miner stopped during rehearsals; IO-limited or night-time import | Production node or the host's other containers stall |
| R12 | One validator client per key set, systemd only, boot unit honours the doppelganger exit | Double signing, slashing |
| R13 | Full pre-merge history kept on the servers | Later nodes and app full mode cannot sync |
| R14 | Point of no return = public relaunch | Rollback after it would drop user transactions |
| R15 | Scripts under `mainnet/`, same layout and rules as `devnet/` | Rework if the maintainers want another layout |
| R16 | **Proven, not relied on.** A Cancun block with no code at the 4788 address is a no-op in geth 1.17.11. `core/state_processor.go` `ProcessBeaconBlockRoot` ignores the call's result ("Unchecked system call (EIP-4788), failures are ignored as spec"). `core/vm/evm.go` `Call` returns at once, without creating the account, when the target does not exist, the value is 0 and EIP-158 is active. EIP-4788 says: "if no code exists at `BEACON_ROOTS_ADDRESS`, the call must fail silently". The plan still deploys 4788 before Cancun (maintainer decision) | None for the chain; the order costs nothing extra |
| R17 | Keyless-sender levels: WARN < 0.25 CMU; CRITICAL ≥ 0.25 CMU or a pending nonce; LOST = nonce spent. Options: emergency freeze, a terminal block before a burn, or no Prague | A burn of 7002/7251 found too late leaves 1912 without Prague |
| R18 | Read-only RPC = isolated, throwaway 1.10.26 node at `N`, with `--rpc.txfeecap 1e-18` (checked in the v1.10.26 source). The nginx method filter is dropped (njs not approved) | A zero-fee transaction can still enter the isolated pool, but it is never mined; users see a fee-cap error instead of a clear message, so the announcement must explain it |
| R19 | `GENESIS_FORK_VERSION` fixed before key generation and never changed after the first deposit | A change invalidates every deposit signature: deposits ignored, 32 CMU each locked |
| R20 | Real deposits only after the R2 copy is taken; deposit data checked before any CMU moves | Rehearsal genesis with offline production validators (no finality); a bad deposit locks 32 CMU |
| R21 | A rollback leaves the 2,016 CMU of genesis deposits locked in the PoW deposit contract | Maintainer funds unusable on the PoW chain |
| R22 | 63 validators as 21/21/21; UPS/NUT and alerts required on all three; one-server-at-a-time maintenance; a fourth validating server is the first follow-up after relaunch. Relies on the spec's `≥` in the 2/3 check (G11 tests it) | With any one server down, finality holds with no spare: one missed attestation stops it, and 4 epochs without finality start the inactivity leak. If the `≥` reading were wrong, one server down would stop finality, as with 64 |
| R23 | `srv-c` production keys only after the verified rehearsal wipe, in a new path | A leftover rehearsal key or slashing DB mixed with production; on the fallback date, under a day of margin before the freeze |
| R24 | `WITHDRAWAL_ADDRESS` and `DEPOSIT_FUNDERS` are required parameters; the key and deposit scripts refuse to run without valid values | Wrong credentials are fixed in the deposit for good (withdrawals go to that address) |

## 7. Decisions and open items

Maintainer decisions (Dec 16):

| # | Decision |
|---|---|
| D1 | Shanghai at epoch 1; Cancun, Prague and Osaka together at `E` after the four contracts are deployed and verified |
| D2 | Keyless-sender guard automated: read-only script, cron on the telemetry VM, WARN/CRITICAL/LOST to the Discord telemetry channel, CRITICAL/LOST at once (PR #9) |
| D3 | RPC read-only Jan 5–24 from the isolated 1.10.26 node at `N`; the nginx filter dropped (njs not approved) |
| D4 | 63 genesis validators on the three existing servers, 21 each (`srv-c` after its rehearsal wipe); further servers join after relaunch through deposits; a fourth validating server is the first follow-up after relaunch |
| D5 | Lighthouse on every validating server |
| D6 | Staking-pool contracts not at relaunch; after the external audit |
| D7 | 6 s slots |
| D8 | Real deposits of 32 CMU per validator before the freeze (2,016 CMU from the genesis allocation); genesis from the deposit logs |
| D9 | Withdrawal credentials `0x01` to a maintainer address; the address and the funding account(s) are parameters supplied before Jan 1 |
| D10 | Bootnode addresses not public: `host.env` and repository variables (`BOOTNODE_ENODE`, `BOOTNODE_ENR`), also for the app |
| D11 | `E` after the contracts are verified, ~Jan 15–17 |
| D12 | UPS/NUT shutdown and the alerts required on all three servers |

Still open:

- **O1** `WITHDRAWAL_ADDRESS` and `DEPOSIT_FUNDERS`, due before Jan 1.
- **O2** Q-S1…Q-S8, to be confirmed in the PR.
- **O3** First follow-up after the relaunch: a fourth validating server (host, date, funding of
  its deposits), so one server down no longer leaves the chain without a spare.

## 8. Script layout (written Dec 19–21)

```
mainnet/
  guard/                         4.5.1 keyless-sender guard (PR #9): script, cron, tests
  config/host.env.example        labels, ports, peers, webhook (fake values)
  config/deposits.env.example    WITHDRAWAL_ADDRESS, DEPOSIT_FUNDERS (fake values)
  config/fork-schedule.env       slot duration, E, genesis delay, fork versions
  chain-config/                  rendered public output, pinned by sha256
  scripts/preflight.sh           4.1
  scripts/freeze.sh              4.2 steps 1-8
  scripts/readonly-node.sh       4.2 step 9, 4.2.1
  scripts/check-readonly.sh      4.2.1
  scripts/backup.sh              4.2 steps 10-12
  scripts/upgrade-el.sh          4.3 (--path direct|import)
  scripts/deploy-deposit.sh      4.5 (before freeze)
  scripts/deploy-system.sh       4.5 (keyless, after Shanghai)
  scripts/init-validator-keys.sh 4.6
  scripts/check-deposit-data.sh  4.6 (before any deposit)
  scripts/verify-deposits.sh     4.6 (read-only)
  scripts/render-chain-config.sh 4.4
  scripts/start.sh               4.6 order
  scripts/verify.sh              4.9
  scripts/check-services.sh      4.8
  scripts/rollback.sh            4.10
  scripts/rehearsal-setup.sh     5 (isolation, copy, throwaway key)
  scripts/rehearsal-wipe.sh      5 (wipe after each rehearsal, --verify)
  host/                          systemd units, boot unit, alert cron, firewall
```
