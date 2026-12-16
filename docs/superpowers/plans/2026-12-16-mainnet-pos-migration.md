# Chain 1912: in-place PoW to PoS migration and rehearsals (plan)

Status: **PLAN, for maintainer review (Dec 18–19).** Nothing in this document has been run. No
server was accessed to write it, no transaction was sent, and the devnet was not touched.
Scripts are written Dec 19–21 from the reviewed version of this plan.

## 0. Summary

- Chain 1912 keeps every block and balance. The last PoW block `N` (frozen Jan 5) becomes the
  terminal block: `TTD = TD(N)`, and the beacon genesis state carries `N` as its latest execution
  payload header.
- **Deviation from the brief (needs a maintainer decision):** the EIP-4788, EIP-2935, EIP-7002 and
  EIP-7251 contracts **cannot be deployed on 1912 before the freeze**. Their keyless deployment
  transactions run init code that uses `PUSH0` (Shanghai). 1912 runs London rules, so the
  creation would fail, burn nonce 0 of the keyless sender, and the canonical address could never
  get code. Without code at the 7002/7251 addresses every Prague block is invalid. Only the
  deposit contract can go in before the freeze. The other four go in after relaunch, in a window
  where Shanghai is active and Prague is not yet (section 5, R2).
- So the fork schedule is staged, not "everything at genesis" as on the devnet: beacon genesis at
  Bellatrix on top of `N`, Capella/Deneb (Shanghai/Cancun) one epoch later, Electra/Fulu
  (Prague/Osaka) at a later epoch `E`, after the four contracts are verified (section 4, R3).
- The beacon chain starts privately (maintainers only) around Jan 15–17 so Prague/Osaka can activate
  and finalize before the public relaunch around Jan 24 (R4).
- Rehearsal 1 (Dec 22) answers the open technical questions (database, genesis tool, fork
  staging). Rehearsal 2 (Jan 1–3) runs the final scripts end to end and records step times.

## 1. Server labels and host-only values

This repository is public. Tracked files never hold internal addresses, host names or the
server numbers. The plan and scripts use labels:

| Label | Role today (1912 PoW) | Role after migration |
|---|---|---|
| `srv-a` | bootnode + miner (two geth processes) | validating server |
| `srv-b` | miner, serves P2P and RPC (one geth process) | validating server |
| `srv-c` | node + miner (two geth processes) | rehearsal host until Jan 5; wiped and rejoins as a full node (checkpoint sync) |
| `srv-d` … | do not exist yet | validating servers (count is open question Q1) |

The label-to-host mapping, IPs, ports that differ per host, bootnode/ENR addresses and webhook
URLs live in an untracked `mainnet/config/host.env` per server, as `devnet/config/host.env` does
for the devnet. The CI `hygiene` job keeps rejecting private IPv4 in tracked files.

## 2. Current state (item 1)

Source: the kit README (roles, ports, PM2) and the maintainers' ops notes from Oct–Nov 2026. The
ops notes are not in this repo. **Every row needs a maintainer confirmation (Q-S1…Q-S8 below).**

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

Questions for the maintainers (not written down anywhere the plan could read):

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
| Dec 18–19 | Review of this plan; answers to open questions Q1–Q9 and Q-S1–Q-S8 |
| Dec 19–21 | Scripts written under `mainnet/` (section 13), CI (shellcheck, hygiene) green |
| **Dec 22** | **Rehearsal 1** on `srv-c` (section 11): find problems, answer R1 gates |
| Dec 23–31 | Fixes from R1. Deposit contract deployed on the real 1912 by the deployer (R6). Announcements start |
| **Jan 1–3** | **Rehearsal 2** on `srv-c` with a fresh copy (fallback Jan 3–4, never later) |
| Jan 4–5 | Nonce bump of the deployer on real 1912 confirmed (R5). Final announcement |
| **Jan 5** | Freeze on every server: pick `N`, stop, back up, verify (section 5) |
| Jan 5–14 | EL upgrade on every server, chain config rendered, validator keys created, app pin PR |
| ~Jan 15–17 | Beacon genesis (private). Shanghai/Cancun at epoch 1. Four system contracts deployed and verified |
| Epoch `E` (~1–2 days later) | Prague/Osaka. Finality and request processing verified |
| Jan 18–20 | Verification (section 9); app 2.0 release candidate with final pins |
| **~Jan 24** | Public relaunch: gateways open, app 2.0 released, announcement. **Point of no return** |
| After relaunch | `srv-c` wiped, rejoins via checkpoint sync |

## 4. Steps

Each step is a script in `mainnet/scripts/`, idempotent, with `--dry-run`, run per server, and it
writes a timestamped log line `step=<name> start/end duration_s=` so Rehearsal 2 yields step times.

### 4.1 Preflight (every server, every run)

`preflight.sh` (read-only): NTP synchronized (`timedatectl` `NTPSynchronized=yes`, offset < 100 ms)
or **fail**; free disk ≥ 2.5 × datadir size; geth versions; PM2/systemd state; UPS: the host's NUT
client reports the UPS (`upsc`) and the guest has a shutdown timeout ≥ the measured clean stop time;
P2P firewall rules present; the four keyless sender accounts (section 4.5) still have nonce 0 on
1912.

### 4.2 Freeze and backup (item 2), Jan 5

Order matters. Plain prose because a wrong order loses blocks:

1. Check the deployer's nonce bump from Rehearsal 2 is mined on real 1912 (R5). Stop if not.
2. Close RPC writes: the gateways stop forwarding to 1912 (RPC off, see Q9). This stops user
   transactions from landing in a block after `N`.
3. Close P2P on every server to everything except the other servers (firewall). Outside miners
   can no longer extend the servers' chain.
4. Stop the server miners (`miner.stop()` via IPC, then the PM2 miner apps with the soft-shutdown).
5. Wait 2 minutes. Read the head on every remaining server process. All must report the same
   number and hash. That block is `N`. If they differ, wait for the mesh to agree; never pick a
   block one server lacks.
6. Record, using geth 1.10.26 RPC while it still reports it: `N`, `hash(N)`, `stateRoot(N)`,
   `timestamp(N)`, `totalDifficulty(N)`, `TD(N-1)`. Write them to `freeze.json` and print its sha256.
   `TTD = TD(N)`.
7. Snapshot sample balances at `N` (section 9.2) into `balances-N.json`.
8. Stop every geth with the soft-shutdown and check `Blockchain stopped` in the log.
9. Back up every datadir (both processes on `srv-a` and `srv-c`): `tar` + `zstd`, plus the
   nodekeys, start scripts, ecosystem files and binaries, with a sha256 manifest.
10. Copy each archive off-host (Q-S5). Verify the sha256 on both copies.
11. Restore test: unpack one archive per server into a scratch dir, start geth 1.10.26 on it with
    `--nodiscover --maxpeers 0 --http=false`, and check head = `N`, `hash(N)` and the sample
    balances. Delete the scratch copy.

Cost if a step is skipped: blocks or user transactions after `N` are lost (2–4), or rollback is
impossible (9–11).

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

Servers that run as validators but have no 1912 data yet (`srv-d` …, Q1) get a copy of an
upgraded datadir before genesis (or sync from `srv-a` over P2P; R1 gate G9 decides).

History: the servers keep the full pre-merge history, so a new node (`srv-c` after its wipe, the
app's full mode) can sync it. geth 1.17 has `--history.chain` (chain history retention); R1 checks which value keeps and serves every pre-merge block (gate G8).

### 4.4 The new 1912 chain config (item 4)

Rendered by `render-chain-config.sh` from `freeze.json`, the deposit contract address, the validator
list and the fork schedule. Output: `mainnet/chain-config/` with `genesis.json`, `config.yaml`,
`genesis.ssz`, `boot_enr.yaml`, `bootnodes.txt`, and `pins.txt` (sha256 of each).

`genesis.json` = today's `genesis.json` with the same `alloc`, `extraData` and header fields (so the
genesis block hash `e878d2..dd36ac` does not change), plus in `config`:

| Field | Value |
|---|---|
| `terminalTotalDifficulty` | `TD(N)` |
| `shanghaiTime`, `cancunTime` | beacon genesis time + 1 epoch (Capella/Deneb epoch 1) |
| `pragueTime`, `osakaTime` | genesis time + `E` epochs (Electra/Fulu epoch `E`) |
| `bpo1Time`, `bpo2Time` | same as `osakaTime`, mainnet's BPO1/BPO2 values (as the devnet) |
| `blobSchedule` | as the devnet (cancun, prague, bpo1, bpo2) |
| `depositContractAddress` | the address deployed in section 4.5 |

Epoch-to-time: `time = genesis_time + epoch × 32 × SECONDS_PER_SLOT` (slot duration is Q4). The
script asserts each EL time equals its CL epoch time, and `timestamp(N) < genesis_time`.

`config.yaml`: mainnet preset, `CONFIG_NAME` of our choice, new fork versions (never the devnet's),
`TERMINAL_TOTAL_DIFFICULTY: TD(N)`, `ALTAIR/BELLATRIX_FORK_EPOCH: 0`, `CAPELLA/DENEB_FORK_EPOCH: 1`,
`ELECTRA/FULU_FORK_EPOCH: E`, `GLOAS` and later off, `DEPOSIT_CHAIN_ID`/`DEPOSIT_NETWORK_ID: 1912`,
`DEPOSIT_CONTRACT_ADDRESS`, `MIN_GENESIS_ACTIVE_VALIDATOR_COUNT` = number of genesis validators,
`MIN_GENESIS_TIME` and `GENESIS_DELAY` so that genesis lands in the private window.

`genesis.ssz`: genesis state at Bellatrix whose `latest_execution_payload_header` is block `N`
(`block_hash = hash(N)`, `state_root`, `receipts_root`, `logs_bloom`, `prev_randao = mixHash`,
`block_number`, `gas_limit`, `gas_used`, `timestamp`, `extra_data`, `base_fee_per_gas`,
`transactions_root`), and the validators from the per-server lists (section 4.6). Starting at
Bellatrix keeps the header type equal to a pre-Shanghai block (no withdrawals or blob fields). The
tool is chosen in R1 (gate G3): it must take an explicit execution header and a list of pubkeys
plus withdrawal credentials instead of one mnemonic. Candidates: Lighthouse `lcli`,
`eth-beacon-genesis`. The script then loads `genesis.ssz` in a beacon node and checks
`block_hash == hash(N)` and the validator count.

Pins for the app (as App #228/#238 did for the devnet): the `MAINNET` profile on the App's
`MainPoS` branch already lists five placeholder files (`config.yaml`, `genesis.ssz`,
`boot_enr.yaml`, `genesis.json`, `bootnodes.txt`) with `chainParams: null`. One App PR replaces the
files and pins from `pins.txt` and sets `chainParams` (`genesisValidatorsRoot`, `beaconGenesisTime`,
`slotDurationMs`, `depositContract { address, block }`). Same for the Contracts repo if it pins
mainnet values. That PR merges only after R2 or the real render, never with rehearsal values.

### 4.5 System contracts (item 5)

Canonical addresses (identical to the devnet genesis alloc) and keyless senders (from the EIPs):

| Contract | Address | Init code uses `PUSH0` | Deploy on 1912 | Missing code at activation |
|---|---|---|---|---|
| Deposit contract | deployer-derived (not mainnet's `0x0000…219ab…`) | no (Solidity 0.6.11) | **before freeze** (Dec 23–31) | beacon deposits impossible |
| EIP-4788 beacon roots | `0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02`, sender `0x0B799C86a49DEeb90402691F1041aa3AF2d3C875` | yes | **after Shanghai, before Prague** | call fails silently (Cancun) |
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
   nonce 1; sender nonce 1. Prague time is final only after all four pass.
4. If any fails before `E`: the epoch `E` is moved later in `config.yaml` and `genesis.json` on
   every server before it arrives (and the app pins are not released yet, R4).

Guard until then (R7): the alert job checks every 5 minutes, on real 1912 until the freeze and on
PoS 1912 until the deploy, that the four senders still have nonce 0, and alerts on any balance.
Anyone who funds a sender on 1912 PoW and submits the public keyless transaction burns that
address for good.

### 4.6 Beacon genesis, validator keys, start order, slashing protection (item 6)

Keys (`init-validator-keys.sh`, run **on each validating server**):

1. Generate a fresh mnemonic and keystores for that server's validators (count: Q1) into a
   root-only secrets dir. Nothing secret leaves the server. No key is copied to another server.
2. Withdrawal credentials: per server, type and address from Q6.
3. Output only the public list: pubkeys + withdrawal credentials + amount, as JSON with its sha256.
   The maintainers collect the lists and render the genesis from them (section 4.4).
4. Back up the mnemonic offline (paper or encrypted media, the maintainers' choice); it is the only
   way to rebuild the keys.

Start order on each server (systemd units, not PM2, for the new stack):

1. Preflight (NTP gate).
2. geth 1.17.11 on the upgraded datadir: JWT secret, P2P static peers = the other servers only,
   engine API on localhost. Wait until head = `N`.
3. Beacon node: `config.yaml` + `genesis.ssz`, genesis sync (no checkpoint), peers from
   `boot_enr.yaml`, `--prune-payloads=false` (Lighthouse) or full block history (Nimbus, Q2).
4. Wait until every server's beacon node has ≥ 2 peers and is at genesis.
5. Validator client last, with doppelganger protection on and a new, empty slashing DB.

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
2. **Two independent synced ELs** per network at least: every validating server runs its own
   geth, peered with the others, so a rolled-back geth refills from a peer.
3. **Payload history on the beacon:** Lighthouse `--prune-payloads=false`; Nimbus full block
   history (exact flag checked in R1).
4. **NTP** synchronized on every host: preflight gate plus an alert.
5. **Restart after boot** via a boot unit that, like `devnet/host/nimbus-boot.sh`, starts the
   validator client unless its last exit was the doppelganger exit (Nimbus 129; Lighthouse's code
   checked in R1) or a hold file exists.
6. **Alerts** to the Discord telemetry, every 5 minutes, like `devnet/host/devnet-alert.sh`: EL head
   unchanged for 5 min; finality lag > 4 epochs; any EL/beacon/validator process exited; NTP not
   synchronized; EL peers < 2; free disk < 10 %. Plus the keyless-sender guard (4.5) until the
   deploy.

### 4.8 Gateways, explorer, bot, telemetry (item 8)

- Each public server gets the devnet pattern: a TLS front for JSON-RPC and a read-only beacon API
  proxy (`devnet/nginx/beacon-location.inc`). The certificate key is created on the server; the
  script prints the SPKI pin (base64 SHA-256). Pins and gateway addresses go into the app build
  secrets (`gatewayEndpoints.ts` is generated at build), never into a tracked file.
- The legacy plain-HTTP RPC for 1.x wallets and the CLI stays at the address they use today
  (Q-S2), now served by geth 1.17.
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
   every known contract, and 50 random accounts with activity. At block `N` on 1.17 every balance,
   nonce and code hash equals the 1.10.26 value. At the head the accounts without new
   transactions are unchanged.
3. **1.x compatibility:** against the legacy RPC, replay the JSON-RPC calls the 1.x app and the CLI
   make (balance, nonce, gas price/estimate, `sendRawTransaction` legacy and EIP-1559, receipt,
   logs, block by number/hash). Expected to fail only: mining calls (`eth_mining`, `eth_hashrate`,
   `miner_*`) and any response field geth 1.17 no longer returns (listed by gate G7). The list of
   calls comes from the 1.x app and CLI code, fixed before R2.
4. **App 2.0 light mode** against the TLS gateways with the release-candidate pins: connects, pins
   match, balance and send work, beacon data shows.
5. A deposit through the deposit contract after Electra is processed (EIP-6110), and one partial
   withdrawal request through 7002 is processed (test validator from Q1).

### 4.10 Rollback (item 10)

`rollback.sh <server>`:

1. Stop the validator client, beacon node and geth 1.17 (and disable their units).
2. Move the 1.17 datadir aside (keep it for analysis).
3. Restore the 1.10.26 archives (sha256 checked), binaries, start scripts and PM2 ecosystem files.
4. Start the nodes, then the miners. Keep P2P open to the servers only until the server miners have
   added blocks on top of `N`, then reopen it. Check the 1.10.26 flag that pins `N`'s hash
   (`--eth.requiredblocks`) in R1 and use it.
5. Reopen RPC writes, then announce.

Rollback is lossless until the public relaunch, because until then only maintainer transactions
(system-contract deploys) exist on the PoS chain. **Point of no return: the public relaunch
(~Jan 24)**, when gateways accept user transactions and app 2.0 ships with the pins. After it, a
rollback would drop users' PoS transactions and is not offered. Backups are kept until 30 days
after relaunch.

### 4.11 User communication (item 11)

Through the existing announcement feed, plus the channels the maintainers use:

| When | Message |
|---|---|
| Dec 23 | Date of the freeze; balances are kept; mining ends Jan 5; the 1.x local node stops working |
| Jan 2 | Reminder; do not send transactions after the freeze time; blocks mined after the freeze are discarded |
| Jan 5 (freeze) | Chain paused; RPC off (or read-only, Q9); relaunch planned ~Jan 24 |
| Weekly | Progress |
| ~Jan 24 | Relaunch; update to app 2.0; what works in 1.x |

What 1.x users see Jan 5–24: the app and the CLI cannot reach the RPC (or see balances at `N` if
Q9 picks read-only), sends fail, mining stops. A 1.x local node stays at `N` or follows an
outside PoW fork that is discarded. After relaunch: 1.x RPC wallet and CLI work for balances and
sends; mining and the 1.x local node (geth 1.10.26 cannot follow PoS) do not.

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
5. Validators: one throwaway key set; same staged fork schedule with short epochs between forks.

Deployer and nonce (R5): the rehearsal signs **exactly one** transaction from the deployer: a
transfer to a throwaway rehearsal key. The throwaway key does every other rehearsal transaction
(deposit contract on the copy in R1, the four sender fundings). After each rehearsal the
maintainers send one self-transaction from the deployer on real 1912, so the rehearsal
transaction can never be replayed there. A replayed funding of a keyless sender on PoW 1912 would
let anyone burn a system-contract address (section 4.5).

Rehearsal 1 (Dec 22) gates:

| Gate | Question | If it fails |
|---|---|---|
| G1 | 1.17.11 opens the 1.10 datadir; `hash(N)`, `stateRoot(N)` and samples equal | export/import (G2) |
| G2 | export/import time and result | if > 3 h on `srv-c`, plan Jan 5–14 around it |
| G3 | genesis tool builds a Bellatrix state on `N` from a pubkey list | build the header and state with `lcli` sub-commands or a small script; re-test before R2 |
| G4 | EL accepts the new fork fields on the existing DB (`geth init`) | path B always |
| G5 | first PoS block `N+1` produced; Capella/Deneb at epoch 1; four keyless deploys; Electra/Fulu at `E`; finality | fix config; re-run |
| G6 | clean stop/start under a guest shutdown; doppelganger exit codes | adjust timeouts/units |
| G7 | 1.x RPC call list against 1.17 | list the breaks for the announcement |
| G8 | history flag so pre-merge blocks are served | — |
| G9 | a fresh node syncs the whole chain from the rehearsal node (checkpoint + EL backfill) | ship datadir copies to new servers |

Rehearsal 2 (Jan 1–3, fallback Jan 3–4): fresh copy (it contains the real deposit contract, R6),
final scripts end to end in the production order, every step timed. Output: the step-time table
that fixes the Jan 5–20 schedule, and a go/no-go.

After the migration: `srv-c` is wiped completely (EL data, CL data, keys, slashing DB, rehearsal
dirs and users), reinstalled with the new stack, and joins 1912 by checkpoint sync from a
validating server. Its 1.10.26 backup archives stay off-host until the backup retention ends.

## 6. Rulings in this plan, with the cost if wrong

| # | Ruling | Cost if wrong |
|---|---|---|
| R1 | Tracked files use `srv-a/b/c`; real names only in `host.env` | Reviewers need the mapping; low |
| R2 | 4788/2935/7002/7251 deployed after Shanghai, not before the freeze | If deployed pre-freeze: canonical addresses burnt forever, Prague can never activate on 1912 |
| R3 | Beacon genesis at Bellatrix on `N`; Capella/Deneb at epoch 1; Electra/Fulu at `E` | Chain does not start or forks at epoch 1; found in R1, costs a re-render |
| R4 | Private genesis ~Jan 15–17, public relaunch ~Jan 24, app pins released only after Prague is verified | Less time for the EL upgrade on slow hosts; a Prague problem moves the relaunch |
| R5 | Rehearsal signs exactly one deployer transaction; throwaway key does the rest; one self-tx after each rehearsal | If more deployer txs are signed, one self-tx leaves the rest replayable on 1912 (nonce shift, keyless-sender funding, burn risk) |
| R6 | Deposit contract deployed on real 1912 Dec 23–31, between R1 and R2 | R2 would not start from the production state; deposit address in pins wrong |
| R7 | Keyless-sender guard alert until the deploy | A burn goes unseen until Prague fails |
| R8 | Freeze order: RPC writes off, P2P closed, miners stopped, `N` = head agreed by all servers | Lost user transactions or an `N` some server lacks |
| R9 | Two backup copies, sha256 manifest, restore test on 1.10.26 | No working rollback |
| R10 | Upgrade always on a copy first; rollback only from archives, never a binary downgrade | A changed DB that neither version opens |
| R11 | `srv-c` miner stopped during rehearsals; IO-limited or night-time import | Production node or the host's other containers stall |
| R12 | One validator client per key set, systemd only, boot unit honours the doppelganger exit | Double signing, slashing |
| R13 | Full pre-merge history kept on the servers | New nodes and app full mode cannot sync |
| R14 | Point of no return = public relaunch | Rollback after it would drop user transactions |
| R15 | Scripts under `mainnet/`, same layout and rules as `devnet/` | Rework if the maintainers want another layout |

## 7. Open questions for the maintainers (not decided here)

- **Q1** Number of validating servers on 1912 (6 or 7) and validators per server. Also: are the new
  servers able to hold a copy of the chain data before genesis (G9)?
- **Q2** Consensus client on the servers: Lighthouse (as the devnet), Nimbus, or a mix.
- **Q3** Staking-pool contracts at relaunch or later (they need the external audit first).
- **Q4** Slot duration: 12 s (mainnet) or 6 s (devnet). It fixes epoch times and `E`.
- **Q5** Genesis stake: the genesis validators' balances are created in the beacon state and are
  not backed by CMU on the EL (total supply grows by validators × 32 CMU), unless the validators
  deposit through the deposit contract before the freeze. Which one?
- **Q6** Withdrawal credentials per server: `0x01` or `0x02`, and which address.
- **Q7** Bootnode and ENR addresses for 1912 in the app's pinned `bootnodes.txt` / `boot_enr.yaml`:
  may they be public, or only in the build secrets like the gateways?
- **Q8** Epoch `E` for Prague/Osaka (proposal: about one day after genesis).
- **Q9** RPC from Jan 5 to Jan 24: off (proposal), or a read-only node at `N`.

## 8. Script layout (written Dec 19–21)

```
mainnet/
  config/host.env.example        labels, ports, peers, webhook (fake values)
  config/fork-schedule.env       slot duration, E, genesis delay (from Q4, Q8)
  chain-config/                  rendered output, pinned by sha256
  scripts/preflight.sh           4.1
  scripts/freeze.sh              4.2 steps 1-8
  scripts/backup.sh              4.2 steps 9-11
  scripts/upgrade-el.sh          4.3 (--path direct|import)
  scripts/deploy-deposit.sh      4.5 (before freeze)
  scripts/deploy-system.sh       4.5 (keyless, after Shanghai)
  scripts/init-validator-keys.sh 4.6
  scripts/render-chain-config.sh 4.4
  scripts/start.sh               4.6 order
  scripts/verify.sh              4.9
  scripts/check-services.sh      4.8
  scripts/rollback.sh            4.10
  scripts/rehearsal-setup.sh     5 (isolation, copy, throwaway key)
  scripts/rehearsal-wipe.sh      5 (wipe after each rehearsal)
  host/                          systemd units, boot unit, alert cron, firewall
```
