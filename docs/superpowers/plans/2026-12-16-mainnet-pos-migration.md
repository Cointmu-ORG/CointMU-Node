# Chain 1912: in-place PoW to PoS migration and rehearsals (plan)

Status: **PLAN, revision 2 (maintainer review of Dec 16 applied).** Nothing in this document has
been run. No server was accessed to write it, no transaction was sent, and the devnet was not
touched. Scripts are written Dec 19–21 from the reviewed version of this plan.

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
- Until the freeze, a daily read-only check watches the four keyless senders on 1912 (section 4.5.1).
- **Genesis stake is real:** the maintainers deposit 32 CMU per validator through the deposit
  contract on 1912 before the freeze, and the beacon genesis is built from those deposit logs.
  Total supply does not grow.
- 6 s slots, Lighthouse on every validating server, about 6 validating servers at genesis.
- RPC from Jan 5 to Jan 24 is **read-only**: reads work, `eth_sendRawTransaction` and
  `eth_sendTransaction` are refused.
- The beacon chain starts privately (maintainers only) about Jan 13. `E` lands Jan 15–17. The
  public relaunch is about Jan 24.
- Rehearsal 1 (Dec 22) answers the open technical questions. Rehearsal 2 (Jan 1–3) runs the final
  scripts end to end and records step times.

## 1. Server labels and host-only values

This repository is public. Tracked files never hold internal addresses, host names or the
server numbers. The plan and scripts use labels:

| Label | Role today (1912 PoW) | Role after migration |
|---|---|---|
| `srv-a` | bootnode + miner (two geth processes) | validating server |
| `srv-b` | miner, serves P2P and RPC (one geth process) | validating server |
| `srv-c` | node + miner (two geth processes) | rehearsal host until Jan 5; wiped and rejoins as a full node (checkpoint sync) |
| `srv-d` … `srv-g` | do not exist yet | validating servers (about 6 validating servers at genesis in total) |

The label-to-host mapping, IPs, ports that differ per host, bootnode/ENR addresses and webhook
URLs live in an untracked `mainnet/config/host.env` per server, as `devnet/config/host.env` does
for the devnet, and in repository variables where a build needs them. The CI `hygiene` job keeps
rejecting private IPv4 in tracked files.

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
| From now to Jan 5 | Daily read-only check of the four keyless senders (section 4.5.1) |
| Dec 18–19 | Review of this plan; Q-S1…Q-S8 confirmed in the PR |
| Dec 19–21 | Scripts written under `mainnet/` (section 8), CI (shellcheck, hygiene) green |
| **Dec 22** | **Rehearsal 1** on `srv-c` (section 5): find problems, answer the R1 gates |
| Dec 23–31 | Fixes from R1. `GENESIS_FORK_VERSION` fixed. Deposit contract deployed on the real 1912 by the deployer (R6). New validating servers installed; validator keys created on every validating server (by Jan 1). Announcements start |
| **Jan 1–3** | **Rehearsal 2** on `srv-c` with a fresh copy taken **before** any real deposit (fallback Jan 3–4, never later) |
| Jan 3–4 | After the R2 copy is taken: maintainers make the real deposits; `verify-deposits.sh` passes. Deployer nonce bump confirmed (R5). Final announcement |
| **Jan 5** | Freeze on every server: pick `N`, RPC read-only, stop, back up, verify (section 4.2) |
| Jan 5–12 | EL upgrade on every server; chain config and `genesis.ssz` rendered from the deposit logs; app pin PR prepared |
| ~Jan 13 | Beacon genesis (private). Shanghai at epoch 1. Four system contracts deployed and verified |
| Epoch `E`, ~Jan 15–17 | Cancun + Prague + Osaka. Finality and request processing verified |
| Jan 18–20 | Verification (section 4.9); app 2.0 release candidate with final pins |
| **~Jan 24** | Public relaunch: RPC writes back on, gateways open, app 2.0 released, announcement. **Point of no return** |
| After relaunch | `srv-c` wiped, rejoins via checkpoint sync |

## 4. Steps

Each step is a script in `mainnet/scripts/`, idempotent, with `--dry-run`, run per server, and it
writes a timestamped log line `step=<name> start/end duration_s=` so Rehearsal 2 yields step times.

### 4.1 Preflight (every server, every run)

`preflight.sh` (read-only): NTP synchronized (`timedatectl` `NTPSynchronized=yes`, offset < 100 ms)
or **fail**; free disk ≥ 2.5 × datadir size; geth versions; PM2/systemd state; UPS: the host's NUT
client reports the UPS (`upsc`) and the guest has a shutdown timeout ≥ the measured clean stop time;
P2P firewall rules present; the keyless-sender check of section 4.5.1 passes.

### 4.2 Freeze and backup (item 2), Jan 5

Order matters. Plain prose because a wrong order loses blocks:

1. Check the deployer's nonce bump from Rehearsal 2 is mined on real 1912 (R5), the keyless-sender
   check passes, and `verify-deposits.sh` reports every expected deposit. Stop if any fails.
2. Make RPC read-only: switch the gateways to the method filter of section 4.2.1. From here on no
   user transaction can enter a server's txpool.
3. Close P2P on every server to everything except the other servers (firewall). Outside miners
   can no longer extend the servers' chain.
4. Stop the server miners (`miner.stop()` via IPC, then the PM2 miner apps with the soft-shutdown).
5. Wait 2 minutes. Read the head on every remaining server process. All must report the same
   number and hash. That block is `N`. If they differ, wait for the mesh to agree; never pick a
   block one server lacks.
6. Record, using geth 1.10.26 RPC while it still reports it: `N`, `hash(N)`, `stateRoot(N)`,
   `timestamp(N)`, `totalDifficulty(N)`, `TD(N-1)`, and from the deposit contract at `N`:
   `get_deposit_count()`, `get_deposit_root()` and its balance. Write them to `freeze.json` and
   print its sha256. `TTD = TD(N)`.
7. Snapshot sample balances at `N` (section 4.9) into `balances-N.json`.
8. Stop every geth with the soft-shutdown and check `Blockchain stopped` in the log.
9. Back up every datadir (both processes on `srv-a` and `srv-c`): `tar` + `zstd`, plus the
   nodekeys, start scripts, ecosystem files and binaries, with a sha256 manifest.
10. Copy each archive off-host (Q-S5). Verify the sha256 on both copies.
11. Restore test: unpack one archive per server into a scratch dir, start geth 1.10.26 on it with
    `--nodiscover --maxpeers 0 --http=false`, and check head = `N`, `hash(N)` and the sample
    balances. Delete the scratch copy.
12. Start the read-only RPC node of section 4.2.1. Reads are down from step 8 to here (expected
    under an hour; R2 measures it).

Cost if a step is skipped: blocks or user transactions after `N` are lost (2–4), or rollback is
impossible (9–11).

#### 4.2.1 Read-only RPC, Jan 5–24 (item 11, maintainer decision)

Two independent guards, so no user transaction waits in a txpool and lands in the private PoS
phase:

1. **Method filter in nginx.** Core nginx cannot read JSON-RPC bodies, so the filter uses the njs
   module (`js_content`). It parses the body, handles batches, and forwards only methods on an
   allowlist in `mainnet/nginx/rpc-read-methods.txt` (for example `eth_chainId`, `net_version`,
   `web3_clientVersion`, `eth_blockNumber`, `eth_getBalance`, `eth_getTransactionCount`,
   `eth_getCode`, `eth_getStorageAt`, `eth_call`, `eth_estimateGas`, `eth_gasPrice`,
   `eth_getBlockBy*`, `eth_getTransactionBy*`, `eth_getTransactionReceipt`, `eth_getLogs`,
   `eth_syncing`). Everything else, and explicitly `eth_sendRawTransaction` and
   `eth_sendTransaction`, gets a JSON-RPC error with the same `id` and the message "1912 is being
   migrated; transactions are refused until relaunch, see the announcement". A batch that contains
   one refused method is refused whole. njs is a new package on the gateway hosts: it needs the
   maintainers' approval (R18).
2. **An isolated read node.** Reads are served by a geth 1.10.26 started from a backup copy at `N`,
   with `--nodiscover --maxpeers 0`, no mining, no static peers, P2P firewalled. It never peers with
   the PoS chain and its datadir is deleted at relaunch. Even a transaction that got past the
   filter could only sit in this node's pool and is never mined anywhere.

`check-readonly.sh` sends each refused method (single and in a batch) and expects the refusal, and
sends each allowed read and expects a result at `N`. The explorer, the bot and the telemetry read
from the same endpoint during the window.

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

Run the upgrade on one server first (`srv-a`), compare `hash(N)`/`stateRoot(N)`, then on the
others. A server whose result differs is rebuilt from `srv-a`'s copy.

The new validating servers (`srv-d` … `srv-g`) have no 1912 data. They get a copy of an upgraded
datadir before genesis, or sync from `srv-a` over P2P; R1 gate G9 decides.

History: the servers keep the full pre-merge history, so a new node (`srv-c` after its wipe, the
app's full mode) can sync it. geth 1.17 has `--history.chain` (chain history retention); R1 checks
which value keeps and serves every pre-merge block (gate G8).

### 4.4 The new 1912 chain config (item 4)

Rendered by `render-chain-config.sh` from `freeze.json`, the deposit logs, the deposit contract
address and the fork schedule. Output: `mainnet/chain-config/` with `genesis.json`, `config.yaml`,
`genesis.ssz`, and `pins.txt` (sha256 of each). `bootnodes.txt` and `boot_enr.yaml` are rendered
from `host.env` / repository variables and are **not** committed (bootnode addresses are not
public, maintainer decision).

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
1912`, `DEPOSIT_CONTRACT_ADDRESS`, `MIN_GENESIS_ACTIVE_VALIDATOR_COUNT` = the number of genesis
deposits, `MIN_GENESIS_TIME` and `GENESIS_DELAY` so that genesis lands about Jan 13.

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
implementation. The script then loads `genesis.ssz` in a Lighthouse beacon node and checks
`block_hash == hash(N)`, the validator count, the deposit root and that every genesis balance is
32 CMU.

Pins for the app (as App #228/#238 did for the devnet): the `MAINNET` profile on the App's
`MainPoS` branch lists five placeholder files (`config.yaml`, `genesis.ssz`, `boot_enr.yaml`,
`genesis.json`, `bootnodes.txt`) with `chainParams: null`. One App PR replaces `config.yaml`,
`genesis.ssz` and `genesis.json` with their pins from `pins.txt` and sets `chainParams`
(`genesisValidatorsRoot`, `beaconGenesisTime`, `slotDurationMs: 6000`, `depositContract { address,
block }`). Because bootnode addresses are not public, `bootnodes.txt` and `boot_enr.yaml` must come
from repository variables at build time; that App PR changes how those two files are pinned (App
decision). Same for the Contracts repo if it pins mainnet values. The PR merges only after the real
render, never with rehearsal values.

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

#### 4.5.1 Keyless-sender guard, from now until the freeze (maintainer decision)

The presigned deploy transactions are public. If anyone funds one of the four senders on 1912
and broadcasts its transaction while 1912 still runs London rules, the creation fails, nonce 0 is
spent and that contract address is lost for good.

Check, **read-only, once a day from now until Jan 5** (and in `preflight.sh`), for each sender:
`eth_getBalance` at `latest`, `eth_getTransactionCount` at `latest` and at `pending`. Until
`mainnet/scripts/guard-keyless.sh` and its daily cron (Discord alert) are merged, a maintainer runs
this by hand against any 1912 node (`RPC_URL` from `host.env`, never committed):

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

What a result means and what happens (R17):

| Level | Seen | Meaning | Action |
|---|---|---|---|
| OK | balance 0, both nonces 0 | nothing to do | none |
| WARN | 0 < balance < 0.25 CMU, nonces 0 | the deploy transaction cannot pay 250,000 gas × 1000 gwei, so no miner can include it | alert; the check runs every 5 minutes (alert cron) until the freeze; a top-up to 0.25 CMU is the next step to watch for |
| CRITICAL | balance ≥ 0.25 CMU, or `pending` nonce > 0 | the deploy transaction can land in any next block | alert at once; the maintainers decide within the hour between an **emergency freeze now** (section 4.2 steps 2–4 immediately, `N` = the agreed head before the transaction is mined; deposits and R2 not yet done move into the migration window or the schedule slips) and accepting the risk until Jan 5 |
| LOST | `latest` nonce > 0 and no code at the target | the creation failed on London rules; the address is lost on this chain | the maintainers choose: **(a)** a terminal block before the burn: `N` = the block before the failed creation, every server is set back to it (`debug_setHead` on 1.10.26) before the backup; all later blocks are dropped, including user transactions and any deposits after it, which must be repeated and announced; or **(b)** keep the chain: for 7002 or 7251, Prague/Osaka can never activate with stock clients, so 1912 stays at Shanghai/Cancun; for 4788 or 2935, the forks still activate (the calls are no-ops) but the contract is missing for good |

Option (a) is the only way to keep Prague on 1912 after a 7002/7251 burn, so the daily check (and
the 5-minute check after any WARN) aims to catch CRITICAL before LOST.

### 4.6 Validator keys, deposits, beacon genesis, start order, slashing protection (item 6)

Client: **Lighthouse** beacon node and validator client on every validating server, as on the
devnet. Validators: about 6 validating servers at genesis, `n` validators each (`n` still open);
more servers and validators can join after relaunch through normal deposits.

Keys (`init-validator-keys.sh`, run **on each validating server**, by Jan 1):

1. Generate a fresh mnemonic and keystores for that server's validators into a root-only secrets
   dir, signed for the 1912 `GENESIS_FORK_VERSION`. Nothing secret leaves the server. No key is
   copied to another server.
2. Withdrawal credentials: `0x01` to the maintainers' withdrawal address (no Safe exists on 1912
   yet). The address is public and recorded in the deposit list.
3. Output only the public deposit data (pubkey, withdrawal credentials, amount 32 CMU, signature,
   `deposit_data_root`), as JSON with its sha256.
4. Back up the mnemonic offline (paper or encrypted media, the maintainers' choice); it is the only
   way to rebuild the keys.

Deposits (real 1912, **Jan 3–4, after the R2 copy is taken**, before the freeze):

1. `check-deposit-data.sh` checks each entry before any CMU moves: BLS signature valid for the 1912
   deposit domain, amount 32 CMU, credentials `0x01` + the agreed address, `deposit_data_root`
   correct, no duplicate pubkey. A deposit with a bad signature is ignored at genesis and its 32 CMU
   stay locked in the contract.
2. The maintainers send `deposit()` with 32 CMU per validator from their own balances. The script
   prints the calldata; the maintainers sign in their own wallets. No server key signs it.
3. `verify-deposits.sh` (read-only) reads the `DepositEvent` logs: every expected pubkey once,
   amount 32 CMU, `get_deposit_count()` = number of validators, contract balance = 32 CMU × number
   of validators.

Beacon genesis: built from those deposit logs at `N` (section 4.4). Total supply does not grow:
the genesis stake is the CMU locked in the deposit contract.

Start order on each server (systemd units, not PM2, for the new stack):

1. Preflight (NTP gate).
2. geth 1.17.11 on the upgraded datadir: JWT secret, P2P static peers = the other servers only,
   engine API on localhost. Wait until head = `N`.
3. Lighthouse beacon node: `config.yaml` + `genesis.ssz`, genesis sync (no checkpoint), peers from
   `boot_enr.yaml`, `--prune-payloads=false`.
4. Wait until every server's beacon node has ≥ 2 peers and is at genesis.
5. Lighthouse validator client last, with doppelganger protection on and a new, empty slashing DB.

Across servers: all EL + beacon nodes run before `genesis_time`; validator clients start before
it. Slashing protection:

- One validator client per key set, started only by its systemd unit (R12).
- The slashing DB is backed up with the keys after the first finalized epoch and daily.
- Before any move or reinstall: stop the client, export the EIP-3076 interchange, import it on the
  target, delete the keys on the source, then start the target.

### 4.7 Lessons from the devnet stall, applied to every 1912 server (item 7)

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
6. **Alerts** to the Discord telemetry, every 5 minutes, like `devnet/host/devnet-alert.sh`: EL head
   unchanged for 5 min; finality lag > 4 epochs; any EL/beacon/validator process exited; NTP not
   synchronized; EL peers < 2; free disk < 10 %. Plus the keyless-sender guard (4.5.1) until the
   freeze.

### 4.8 Gateways, explorer, bot, telemetry (item 8)

- Each public server gets the devnet pattern: a TLS front for JSON-RPC and a read-only beacon API
  proxy (`devnet/nginx/beacon-location.inc`). The certificate key is created on the server; the
  script prints the SPKI pin (base64 SHA-256). Pins and gateway addresses go into the app build
  secrets (`gatewayEndpoints.ts` is generated at build), never into a tracked file.
- The legacy plain-HTTP RPC for 1.x wallets and the CLI stays at the address they use today
  (Q-S2): read-only (section 4.2.1) from Jan 5 to the relaunch, then served by geth 1.17 with writes
  back on.
- Checks (`check-services.sh`): TLS handshake and SPKI pin per gateway; `eth_chainId = 0x778`;
  beacon `/eth/v1/beacon/genesis` = pinned genesis root and time; explorer indexes across `N`
  without a reorg error and shows proposers (fee recipients) instead of miners; the bot reads the
  head and has no mining feature left on; the telemetry collector points at the new RPC ports
  (the miner ports disappear) and Alloy reads the new unit logs.

### 4.9 Verification after relaunch (item 9)

`verify.sh`, run in the private window and again after the public relaunch:

1. **Finality:** finalized epoch advances, lag ≤ 3 epochs, ≥ 95 % of validators live, on every
   beacon node the same finalized root.
2. **Balances:** `balances-N.json` holds a fixed sample: the 20 largest holders, the deployer,
   every maintainer depositor, every known contract, and 50 random accounts with activity. At block
   `N` on 1.17 every balance, nonce and code hash equals the 1.10.26 value. At the head the accounts
   without new transactions are unchanged.
3. **Supply:** deposit contract balance at `N` = 32 CMU × genesis validators = sum of genesis
   balances in `genesis.ssz`; every genesis validator is active at epoch 0.
4. **1.x compatibility:** against the legacy RPC, replay the JSON-RPC calls the 1.x app and the CLI
   make (balance, nonce, gas price/estimate, `sendRawTransaction` legacy and EIP-1559, receipt,
   logs, block by number/hash). Expected to fail only: mining calls (`eth_mining`, `eth_hashrate`,
   `miner_*`) and any response field geth 1.17 no longer returns (listed by gate G7). The list of
   calls comes from the 1.x app and CLI code, fixed before R2.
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
5. Switch RPC back from read-only to read-write, stop the isolated read node, then announce.

Rollback is lossless for users until the public relaunch, because until then only maintainer
transactions (system-contract deploys) exist on the PoS chain. One cost stays: the genesis
deposits (32 CMU × validators) remain locked in the deposit contract on the PoW chain, which has no
withdrawal path (R21). **Point of no return: the public relaunch (~Jan 24)**, when RPC writes come
back, gateways accept user transactions and app 2.0 ships with the pins. After it, a rollback would
drop users' PoS transactions and is not offered. Backups are kept until 30 days after relaunch.

### 4.11 User communication (item 11)

Through the existing announcement feed, plus the channels the maintainers use:

| When | Message |
|---|---|
| Dec 23 | Date of the freeze; balances are kept; mining ends Jan 5; the 1.x local node stops working |
| Jan 2 | Reminder; transactions are refused after the freeze time; blocks mined after the freeze are discarded |
| Jan 5 (freeze) | Chain paused at block `N`; balances stay visible; sends are refused until relaunch; relaunch planned ~Jan 24 |
| Weekly | Progress |
| ~Jan 24 | Relaunch; update to app 2.0; what works in 1.x |

What 1.x users see Jan 5–24: the app and the CLI still show balances and history at `N` through the
read-only RPC; a send fails with the migration error message; mining stops. A 1.x local node stays
at `N` or follows an outside PoW fork that is discarded. After relaunch: 1.x RPC wallet and CLI work
for balances and sends; mining and the 1.x local node (geth 1.10.26 cannot follow PoS) do not.

## 5. Rehearsals on `srv-c`

Rules (decided): chain ID 1912; no bootnodes; P2P firewalled from all other servers and never
peered with `srv-a`/`srv-b`; maintainers only; no transactions from any user account; throwaway
validator keys deleted afterwards.

Setup:

1. Stop the production miner on `srv-c` for the rehearsal; its production node keeps running
   (R11).
2. Take the copy: soft-stop the production node, copy `node-data`, start it again (a few minutes).
3. The rehearsal stack runs as its own user, own dirs, own ports, `--nodiscover --maxpeers 0`
   for 1.10.26, no static peers, and a firewall rule that drops its P2P ports for every source.
4. The host's IO caps exempt this VM. Run the export/import with a temporary IO limit or at
   night (R11).
5. Validators: a small throwaway key set (for example 8) on Lighthouse; same fork order as
   production (Shanghai at epoch 1, Cancun/Prague/Osaka at a short `E`); 6 s slots.

Deployer and nonce (R5): the rehearsal signs **exactly one** transaction from the deployer: a
transfer to a throwaway rehearsal key of 32 CMU × rehearsal validators + 2 CMU (on the copy only;
the deployer must hold that balance on 1912 when the copy is taken). The throwaway key does every
other rehearsal transaction: the deposit contract on the copy in R1, the rehearsal deposits, the
four sender fundings. After each rehearsal the maintainers send one self-transaction from the
deployer on real 1912, so the rehearsal transaction can never be replayed there. A replayed
funding of a keyless sender on PoW 1912 would let anyone burn a system-contract address (section
4.5.1).

Deposits: R1 and R2 build their genesis from the throwaway deposits on the copy, with the same
scripts as production. The R2 copy is taken **before** any real deposit (R20): a copy holding real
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
| G9 | a fresh node syncs the whole chain from the rehearsal node (checkpoint + EL backfill) | ship datadir copies to new servers |
| G10 | read-only filter: refused methods (single and batch) refused, reads answered | fix the njs filter before Jan 5 |

Rehearsal 2 (Jan 1–3, fallback Jan 3–4): fresh copy (it contains the real deposit contract, R6, and
no real deposit), final scripts end to end in the production order, every step timed. Output: the
step-time table that fixes the Jan 5–20 schedule, and a go/no-go.

After the migration: `srv-c` is wiped completely (EL data, CL data, keys, slashing DB, rehearsal
dirs and users), reinstalled with the new stack, and joins 1912 by checkpoint sync from a
validating server. Its 1.10.26 backup archives stay off-host until the backup retention ends.

## 6. Rulings in this plan, with the cost if wrong

| # | Ruling | Cost if wrong |
|---|---|---|
| R1 | Tracked files use `srv-a`…`srv-g`; real names only in `host.env` and repository variables | Reviewers need the mapping; low |
| R2 | 4788/2935/7002/7251 deployed after Shanghai, not before the freeze | If deployed pre-freeze: canonical addresses burnt forever, Prague can never activate on 1912 |
| R3 | Beacon genesis at Bellatrix on `N`; Shanghai alone at epoch 1; Cancun, Prague and Osaka together at `E` | Chain does not start or forks at a fork epoch; found in R1, costs a re-render |
| R4 | Private genesis ~Jan 13, `E` ~Jan 15–17, public relaunch ~Jan 24, app pins released only after `E` is verified | Less time for the EL upgrade on slow hosts; a late contract moves `E` and maybe the relaunch |
| R5 | Rehearsal signs exactly one deployer transaction; throwaway key does the rest; one self-tx after each rehearsal | If more deployer txs are signed, one self-tx leaves the rest replayable on 1912 (nonce shift, keyless-sender funding, burn risk) |
| R6 | Deposit contract deployed on real 1912 Dec 23–31, between R1 and R2 | R2 would not start from the production state; deposit address in pins wrong |
| R7 | Keyless-sender check daily from now to Jan 5, every 5 minutes after any WARN | A burn goes unseen until Prague fails |
| R8 | Freeze order: RPC read-only, P2P closed, miners stopped, `N` = head agreed by all servers | Lost user transactions or an `N` some server lacks |
| R9 | Two backup copies, sha256 manifest, restore test on 1.10.26 | No working rollback |
| R10 | Upgrade always on a copy first; rollback only from archives, never a binary downgrade | A changed DB that neither version opens |
| R11 | `srv-c` miner stopped during rehearsals; IO-limited or night-time import | Production node or the host's other containers stall |
| R12 | One validator client per key set, systemd only, boot unit honours the doppelganger exit | Double signing, slashing |
| R13 | Full pre-merge history kept on the servers | New nodes and app full mode cannot sync |
| R14 | Point of no return = public relaunch | Rollback after it would drop user transactions |
| R15 | Scripts under `mainnet/`, same layout and rules as `devnet/` | Rework if the maintainers want another layout |
| R16 | **Proven, not relied on:** a Cancun block with no code at the 4788 address is a no-op in geth 1.17.11. `core/state_processor.go` `ProcessBeaconBlockRoot` ignores the call's result ("Unchecked system call (EIP-4788), failures are ignored as spec"), and `core/vm/evm.go` `Call` returns at once without creating the account when the target does not exist, the value is 0 and EIP-158 is active. EIP-4788: "if no code exists at `BEACON_ROOTS_ADDRESS`, the call must fail silently". The plan still deploys 4788 before Cancun (maintainer decision) | None for the chain; the order costs nothing extra |
| R17 | Keyless-sender response levels (WARN < 0.25 CMU, CRITICAL ≥ 0.25 CMU or pending nonce, LOST = nonce spent) and options (emergency freeze; terminal block before a burn; or no Prague) | A burn of 7002/7251 found too late leaves 1912 without Prague |
| R18 | Read-only RPC: njs allowlist filter in nginx **plus** an isolated, throwaway 1.10.26 read node at `N`. njs is a new package on the gateway hosts and needs approval | Without njs a body filter needs another proxy; without the isolated node one filter bug could let a transaction wait for the PoS phase |
| R19 | `GENESIS_FORK_VERSION` fixed before key generation and never changed after the first deposit | A change invalidates every deposit signature: deposits ignored, 32 CMU each locked |
| R20 | Real deposits only after the R2 copy is taken; deposit data checked before any CMU moves | Rehearsal genesis with offline production validators (no finality); a bad deposit locks 32 CMU |
| R21 | A rollback leaves the genesis deposits locked in the PoW deposit contract | 32 CMU × validators of maintainer funds unusable on the PoW chain |

## 7. Decisions and open items

Maintainer decisions (review of Dec 16):

| # | Decision |
|---|---|
| D1 | Shanghai at epoch 1; Cancun, Prague and Osaka together at `E` after the four contracts are deployed and verified |
| D2 | Daily read-only keyless-sender check until the freeze (section 4.5.1) |
| D3 | RPC read-only Jan 5–24; `eth_sendRawTransaction` and `eth_sendTransaction` refused |
| D4 | About 6 validating servers at genesis; more may join later |
| D5 | Lighthouse on every validating server |
| D6 | Staking-pool contracts not at relaunch; after the external audit |
| D7 | 6 s slots |
| D8 | Real deposits of 32 CMU per validator before the freeze; genesis from the deposit logs |
| D9 | Withdrawal credentials `0x01` to a maintainer address |
| D10 | Bootnode addresses not public: `host.env` and repository variables only |
| D11 | `E` after the contracts are verified, ~Jan 15–17 |

Still open:

- **O1** Validators per server (`n`), and the final server count before the keys are created
  (Jan 1). The deposit total is 32 CMU × 6 × `n`.
- **O2** The maintainer withdrawal address, and which maintainer accounts fund the deposits.
- **O3** Approval of the njs module on the gateway hosts (R18).
- **O4** Q-S1…Q-S8, to be confirmed in the PR.
- **O5** App: how `bootnodes.txt` and `boot_enr.yaml` are supplied and pinned when they come from
  repository variables (App decision).

## 8. Script layout (written Dec 19–21)

```
mainnet/
  config/host.env.example        labels, ports, peers, webhook (fake values)
  config/fork-schedule.env       slot duration, E, genesis delay, fork versions
  chain-config/                  rendered public output, pinned by sha256
  nginx/rpc-readonly.js          4.2.1 njs filter
  nginx/rpc-read-methods.txt     4.2.1 allowlist
  scripts/guard-keyless.sh       4.5.1 (read-only, daily cron)
  scripts/preflight.sh           4.1
  scripts/freeze.sh              4.2 steps 1-8
  scripts/backup.sh              4.2 steps 9-11
  scripts/readonly-node.sh       4.2.1 isolated read node
  scripts/check-readonly.sh      4.2.1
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
  scripts/rehearsal-wipe.sh      5 (wipe after each rehearsal)
  host/                          systemd units, boot unit, alert cron, firewall
```
