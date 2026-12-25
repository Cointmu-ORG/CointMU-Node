# Chain 1912: in-place PoW to PoS migration and rehearsals (plan)

Status: **PLAN, revision 6 (Dec 23: Cancun, Prague and Osaka in three epochs, see D1).** Revision 5
(Dec 17) checked the current state and answered Q-S1…Q-S8. Section 2
comes from read-only SSH checks on Dec 17 (no restart, no PM2 or config change, no transaction).
Nothing else in this document has been run, and the devnet was not touched. The keyless-sender
guard is in its own PR (#9) so it can be installed now.

## 0. Summary

- **The target for the freeze moved from Jan 5 to Dec 30** (maintainer decision D20, Dec 25), and the dates after it moved with it
  (D22): genesis on Jan 2, `E` on Jan 3, public relaunch about Jan 6. The time without writes falls from about 19 to about 7
  days. If app 2.0 is not ready or the verification does not pass, only the relaunch moves.
- Chain 1912 keeps every block and balance. The last PoW block `N` (frozen Dec 30) becomes the
  terminal block: `TTD = TD(N)`, and the beacon genesis state carries `N` as its latest execution
  payload header.
- The EIP-4788, EIP-2935, EIP-7002 and EIP-7251 contracts **cannot be deployed on 1912 before the
  freeze**. Their keyless deployment transactions run init code that uses `PUSH0` (Shanghai). 1912
  runs London rules, so the creation would fail, burn nonce 0 of the keyless sender, and the
  canonical address could never get code. Only the deposit contract can go in before the freeze.
- Fork order (maintainer decision): beacon genesis at Bellatrix on top of `N`; **Shanghai alone at
  epoch 1** (Capella); the four system contracts are deployed and verified; then **Cancun at
  epoch `E`, Prague at `E`+1 and Osaka at `E`+2** (Deneb, Electra, Fulu), on Jan 3. One epoch
  per fork, because Nimbus refuses to start on a shared one (Rehearsal 1, gate G12).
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
- RPC from Dec 30 to the relaunch (~Jan 6) is **read-only**. It is served by an isolated geth 1.10.26 frozen at `N`
  and thrown away at relaunch. That node refuses sends through its own `--rpc.txfeecap`. No nginx
  filter (njs not approved).
- The beacon chain starts privately (maintainers only) on Jan 2. `E` lands on Jan 3. The
  public relaunch is about Jan 6.
- Rehearsal 1 (Dec 23–24) answered the open technical questions. Rehearsal 2 (Dec 25–26) runs the final
  scripts end to end and records step times.

## 1. Server labels and host-only values

This repository is public. Tracked files never hold internal addresses, host names or the
server numbers. The plan and scripts use labels:

| Label | Role today (1912 PoW) | Role after migration |
|---|---|---|
| `srv-a` | bootnode + miner (two geth processes) | validating server, 21 genesis validators |
| `srv-b` | node + miner (two geth processes), serves P2P and RPC | validating server, 21 genesis validators |
| `srv-c` | node + miner (two geth processes); rehearsal host until R2 | validating server after its rehearsal wipe, 21 genesis validators |

No new server is needed before the relaunch. Later servers join through normal deposits.

The label-to-host mapping, IPs, ports that differ per host, bootnode/ENR addresses and webhook
URLs live in an untracked `mainnet/config/host.env` per server, as `devnet/config/host.env` does
for the devnet. For builds they live in repository variables (`BOOTNODE_ENODE`, `BOOTNODE_ENR`).
The CI `hygiene` job keeps rejecting private IPv4 in tracked files.

## 2. Current state (item 1)

Checked on **Dec 17, about 15:15 UTC**, with read-only commands over SSH on `srv-a`, `srv-b`,
`srv-c`, their Proxmox hosts and the telemetry VM (maintainer approval of Dec 17): process lists,
config files, `df`, `du`, `free`, `timedatectl`, Proxmox guest configs, and `eth_*` reads on each
node's loopback RPC. Nothing was restarted, no PM2 app or config was changed, and no transaction
was sent. The PM2 apps were read from each `~/.pm2/dump.pm2`, not with the `pm2` command.
**Bold** marks a correction to revision 4.

Proxmox hosts carry labels too: `pve-a` carries `srv-a`; `pve-b` carries `srv-b` and the telemetry
VM; `pve-c` carries `srv-c` and about 60 containers. The real names are in `host.env` and the
maintainers' notes.

| | `srv-a` | `srv-b` | `srv-c` |
|---|---|---|---|
| Machine | VM on `pve-a` | LXC container on `pve-b` | VM on `pve-c` |
| Service user | `netadmin` | `cointmu` | `cointmu` |
| geth | 1.10.26 (`e5eb32ac`), self-built with go1.22.2, `/usr/local/bin/geth` | 1.10.26 (`e5eb32ac`), official binary (go1.18.5), `~/cointmu-network/bin/geth` | same binary as `srv-b` (same sha256) |
| PM2 apps | **`cointmu-bootnode`** (no mining) + `cointmu-miner` | **`cointmu-node` + `cointmu-miner`** (split on Nov 5) | `cointmu-node` + `cointmu-miner` |
| Datadirs | `node-data`, `miner-data-v2` (and two unused `*.broken-20261023-1351` dirs, 313 MB) | **`node-data`, `miner-data`** | `node-data`, `miner-data` |
| P2P | 30303 (node), 30304 (miner) | **30303 (node), 30304 (miner)** | 30303 (node), 30304 (miner) |
| RPC | node on loopback :8545, miner on loopback :8546; nginx :8585 → node :8545, private ranges only | **same as `srv-a`** (geth is not on :8585) | **same as `srv-a`** |
| Mining | miner only, etherbase `0x3c9b…cd85` | **miner only**, etherbase `0x8df4…1e7e` | miner only, etherbase `0xa1dd…1eef` |
| Clean stop | `pm2-netadmin.service` + soft-shutdown drop-in (miner, then bootnode; 60 s each); `TimeoutStopSec=180` | `pm2-cointmu.service` + drop-in (miner, then node); 180 s | same as `srv-b` |
| Telemetry | Alloy + `cointmu-chain-metrics.timer` (both local RPCs, loopback) | same | same |
| RAM / CPUs | 16 GiB / 16 | **6 GiB** (+6 GiB swap) / 8 | 16 GiB / 4 |
| Disk | 97 GB root, 80 GB free; NVMe SSD on `pve-a` | 98 GB root, 86 GB free; **HDD RAID** on `pve-b`, shared with the telemetry VM | 97 GB root, 77 GB free; single HDD on `pve-c`, shared with ~60 containers |
| Chain data (node + miner) | 393 MB + 381 MB | 437 MB + 570 MB | 884 MB + 909 MB |
| NTP | synchronized (timesyncd), offset −26 ms; time zone Asia/Jakarta (the others UTC) | **synchronized through `pve-b`'s clock** (LXC: no timesyncd, `NTP=no`) | synchronized (timesyncd), offset −25 ms |
| UPS/NUT on the Proxmox host (changed Dec 24: 4.7.1) | **none on `pve-a`** | NUT standalone on `pve-b`, UPS online, ~37 min on battery (estimate) | **none on `pve-c`** |
| Guest shutdown timeout (Proxmox `down`) | 240 s | 240 s | **not set** (Proxmox default 180 s) |
| Guest agent / start at boot | **agent off** / yes | (LXC) / yes | agent on / **no** (`onboot` not set) |

All datadirs sit under `~/cointmu-network` of the service user. Each miner has its own etherbase.
Peering is a static mesh (`static-nodes.json`, `sync-peers.sh`). Outside peers (1.x app users'
local nodes, some of which mine) connect too.

Answers (Dec 17):

- **Q-S1** Is the table still true? **Mostly; corrected above.** `srv-b` runs two geth processes
  like `srv-c` (node on 30303/:8545, miner on 30304/:8546). On every server geth listens on
  loopback only, and nginx :8585 fronts the node process. `srv-a`'s node app is named
  `cointmu-bootnode`. All six processes reported head 650,461 with the same hash,
  `eth_syncing` false, and 5 peers each.
- **Q-S2** nginx for RPC runs on **all three servers**: :8585 to the local node :8545, private
  ranges only. Who uses which address:
  - 1.x desktop app: **no server RPC.** It runs its own geth 1.10.26 (RPC on its loopback :8585),
    which peers with the three server nodes on 30303 (bootnode enodes built into the app). Its
    Explorer page indexes that local node.
  - CLI: default network `local` = `http://127.0.0.1:8585`, i.e. the app's local node. A user may
    have saved a server URL instead.
  - Browser extension: a network the user sets; `localhost` means loopback :8545.
  - Mobile app: the three servers' :8585 (`EXPO_PUBLIC_RPC_URLS`).
  - Bot: `srv-c` :8585 (`RPC_URL`).
  - App 2.0: the TLS gateways of section 4.8.

  So the read-only RPC (4.2.1) reaches the mobile app, the bot and CLI users with a saved server
  URL. It does **not** reach the 1.x desktop app (section 4.11).
- **Q-S3** Head **650,461** (`0x890c…e193`) on all six processes. Average block time over the last
  week: 12.64 s (about 6,800 blocks a day), so `N` on Dec 30 is **about 737,000** (block 703,545 on Dec 25). Chain data per
  datadir is in the table: 3.6 GB in all, plus `srv-a`'s 313 MB of unused dirs. The archives of
  every server at `N` are expected below 5 GB before compression.
- **Q-S4** **Yes, until Dec 29 (maintainer decision).** Outside miners (1.x app users) may mine
  until Dec 29. Then the maintainers announce the end of mining (section 4.11), and only the server
  miners run until the Dec 30 freeze. For the record, the last 7 days (blocks 602,626–650,473,
  47,848 blocks): `srv-a` 53.18 %, `srv-c` 26.62 %, `srv-b` 20.18 %, **non-server etherbases
  10 blocks (0.02 %)**, all from one address (`0x8573…82a1`).
- **Q-S5** Free disk: `srv-a` 80 GB, `srv-b` 86 GB, `srv-c` 77 GB, each far above 2.5 × its
  datadirs (the preflight factor). Second copy (maintainer decision): **the telemetry VM**, with
  176 GB free. That is **enough**, more than 30 times the expected archives of all servers. One
  gap: the telemetry VM shares `pve-b` and its disks with `srv-b`, so for `srv-b` that copy is not
  off-host. `srv-b`'s archive therefore also goes to a second host (section 2.2).
- **Q-S6** `srv-a` on `pve-a`, `srv-b` and the telemetry VM on `pve-b`, `srv-c` on `pve-c`.
  **Only `pve-b` runs NUT** (standalone, `upsd` on localhost only). Correction of Dec 24: it only
  monitored and would not have shut `pve-b` down. `pve-a` and `pve-c` had no NUT at all, so on power
  loss all three servers would have stopped uncleanly. Fixed on Dec 24 (section 4.7.1). Guest shutdown timeouts: `srv-a`
  240 s, `srv-b` 240 s, telemetry VM 180 s, `srv-c` not set (180 s default, equal to its in-guest
  `TimeoutStopSec`, so no margin). The guests have no `upsc`, so the preflight UPS check could not
  pass on any server (fixed in `preflight.sh`, section 4.1; maintainer actions in section 2.2).
- **Q-S7** The bot reads **`srv-c` :8585** (`srv-c`'s production node). The telemetry collector
  (`cointmu-chain-metrics`) runs on each server and reads that server's two geth on loopback;
  Alloy ships metrics and logs to the telemetry VM. The explorer is the 1.x app's Explorer page
  over the app's local node; no separate explorer service runs on the servers or the telemetry VM.
  Effects: the rehearsal copy stops `srv-c`'s node for a few minutes, so the bot loses its RPC
  (section 5); freeze step 9 points the bot at the read-only node; chain-metrics reports every node
  down from freeze step 8 until the new stack runs (section 4.2).
- **Q-S8** **Two new accounts**, section 2.1: a deployer funded with 2,020 CMU before Dec 22, and an
  offline treasury. Both start with nonce 0 and no balance. The maintainers supply the public
  addresses.

Also checked:

- **NTP:** synchronized on every server and on `pve-a`, `pve-b` and `pve-c` (chrony, offsets under
  2 ms; `pve-c` now uses the internal gateway, so the DNS problem seen on the devnet host is gone).
  **No NTP fix is needed.** `preflight.sh` found no offset source on `srv-b` (an LXC has neither
  `chronyc` nor `timesync-status`); it now takes `pve-b`'s state from `HOST_NTP` (section 4.1).
- **Resources against the plan:** free disk passes the 2.5 × datadir gate on all three by far.
  The plan had no RAM figure. `srv-b` has the least (6 GiB) and will run geth 1.17, a Lighthouse
  `--supernode` (every data column) and a validator client. **`srv-b` gets at least 8 GiB before
  Dec 30** (maintainer decision D16); Rehearsal 1 records the peak memory of that stack (G2) to
  confirm it. Disk type: `srv-b` (HDD RAID) and `srv-c` (single shared HDD) are the slow hosts
  for the upgrade (section 4.3).

### 2.1 Accounts

| Account | Public address | Key held by | Used for | Funding | Signs in this plan |
|---|---|---|---|---|---|
| **Deployer** (new) | supplied by the maintainers (`DEPLOYER_ADDRESS` in `host.env`) | the maintainers' own wallet; never on a server or in a script | the one rehearsal transfer per rehearsal (R5, on the copy only); one self-transaction after each rehearsal; the deposit contract (Dec 23–31); the four keyless-sender fundings (private window) | **2,020 CMU** from the genesis allocation, **on chain by Dec 21**, before the R1 copy | yes, only from the maintainers' wallet |
| **Treasury** (new) | supplied by the maintainers | the maintainers, created and kept **offline** | holds about 100,000 CMU of the genesis allocation | one transfer from the genesis allocation, Dec 23–31 | **never** |
| `WITHDRAWAL_ADDRESS` | supplied Dec 25, only in `deposits.env` | the maintainers | `0x01` withdrawal credentials of the 63 validators | none | no |
| `DEPOSIT_FUNDERS` | supplied Dec 25, only in `deposits.env` | the maintainers' wallets | the 63 deposits (2,016 CMU + gas) | genesis allocation | yes, from the maintainers' wallets (4.6) |
| Rehearsal throwaway key | created by `rehearsal-setup.sh` | root-only on `srv-c`, deleted by the wipe | every other rehearsal transaction, on the copy only | 2,018 CMU from the deployer, on the copy only | on the copy only |

Deployer amount, exactly:

- **2,018 CMU** must be on the deployer when each rehearsal copy is taken (Dec 23 and Dec 25).
  The rehearsal transfer exists on the copy only, so on real 1912 this is held, not spent.
- **1 CMU**: 4 × 0.25 CMU to the keyless senders in the private window (section 4.5).
- **Gas**: deposit-contract creation 2,146,480 (`eth_estimateGas` on Dec 17), two self-transactions,
  two rehearsal transfers and four fundings at 21,000 each: 2,314,480 gas. At today's fees (base
  fee 7 wei, tip 1 gwei) that is about 0.0024 CMU.
- Need: 2,019 CMU + gas. **Fund 2,020 CMU**; the ~1 CMU margin covers the gas up to about
  400 gwei.

After the last deployer transaction (after the relaunch), about 2,019 CMU remain on the deployer;
the maintainers move them to the treasury. The plan never signs with the treasury.

### 2.2 Maintainer actions

| Due | Action | Why |
|---|---|---|
| Dec 18–19 | Supply the deployer and treasury public addresses; set `DEPLOYER_ADDRESS` in `srv-c`'s `mainnet/config/host.env` | R1 setup checks its one deployer transaction against it |
| **By Dec 21** | **Fund the deployer with 2,020 CMU** from the genesis allocation; read its balance on two servers | the Dec 22 R1 copy must hold it (R5, R25) |
| Before Dec 22 | On `srv-c`'s `host.env`, set `UPS_OVERRIDE` (reason) because `pve-c` has no NUT yet. `preflight.sh` prints it as a WARN for Rehearsal 1 on `srv-c` only and refuses it after Dec 23 | R1 runs before NUT is on `pve-c`; R2 and the migration may not skip the UPS check (4.1) |
| Dec 22 | Tell the bot's users, or point the bot at another server's :8585, while the R1 copy is taken | the bot reads `srv-c`'s node, which stops for the copy (Q-S7) |
| Dec 23–31 | **Treasury transfer**, about 100,000 CMU, from the genesis allocation | before the R2 copy, so R2 rehearses the final balances; never after the freeze |
| ~~Before Jan 1~~ **done Dec 24** | **NUT on all three Proxmox hosts**, as built in section 4.7.1: one UPS and one `upsd`, on `pve-b`. Each guest has the NUT client only (`nut-client`) and `UPS_NAME=<ups>@<pve-b>` in `host.env`. `srv-c`'s `UPS_OVERRIDE` is removed | UPS clean shutdown is required on all three (4.6.1); preflight reads the UPS over the network (4.1) |
| Before the freeze | `srv-c`: Proxmox shutdown timeout 240 s (as `srv-a`, `srv-b`) and start at boot. `srv-a`: enable the guest agent | clean stop and restart after boot (4.7 items 1 and 5) |
| Before Dec 30 | Choose a second host for `srv-b`'s archive (for example `srv-a`) | the telemetry VM shares `srv-b`'s Proxmox host (Q-S5) |
| ~~Before the freeze~~ **done Dec 25** | `srv-b`'s memory raised to 12 GiB (Proxmox container memory) | Lighthouse `--supernode` on 6 GiB is too tight (D16) |
| **Dec 29** | **Announce the end of outside mining** (section 4.11) | maintainer decision (D13) |
| Before each preflight on `srv-b` | Read `chronyc -c tracking` on `pve-b` and set `HOST_NTP="yes <offset_s> <UTC time>"` in `srv-b`'s `host.env` (counts 24 h) | an LXC cannot read its own offset (4.1) |
| After relaunch | Move the deployer's remaining ~2,019 CMU to the treasury | the deployer's job is done |

## 3. Timeline

| Date | Step |
|---|---|
| Now | Maintainers install the keyless-sender guard (PR #9) on the telemetry VM |
| Dec 17–19 | Q-S1…Q-S8 answered (section 2); review of this plan; deployer and treasury addresses supplied |
| Dec 19–21 | Scripts written under `mainnet/` (section 8), CI (shellcheck, hygiene) green |
| **By Dec 21** | **Deployer funded with 2,020 CMU** from the genesis allocation (section 2.1); prerequisite of R1 |
| **Dec 22** | **Rehearsal 1** on `srv-c` (section 5): find problems, answer the R1 gates |
| Dec 23–31 | Fixes from R1. `GENESIS_FORK_VERSION` fixed. Deposit contract deployed on the real 1912 by the deployer (R6). Treasury transfer (~100,000 CMU). NUT and guest fixes (section 2.2). Announcements start |
| ~~By Jan 1~~ **done Dec 25** | Deposit parameters supplied. The real deposit contract is on chain 1912, verified |
| **Dec 25–26** | **Rehearsal 2** on `srv-c` with a fresh copy taken **before** any real deposit. Then the rehearsal wipe, checked, and the deployer's self-transaction (R5) |
| After the wipe, Dec 26–27 | Validator keys created on `srv-a`, `srv-b` and `srv-c` (21 each) |
| Dec 27–28 | The 63 real deposits; `verify-deposits.sh` passes. Final announcement |
| **Dec 29** | End of outside mining announced; only the server miners run until the freeze (D13) |
| Dec 29 | Dry runs on the three servers, go/no-go against every freeze precondition. If one is open, there is no freeze on Dec 30, and the fallback rule below applies |
| **Dec 30** | Freeze on every server: guard removed, pick `N`, RPC read-only, stop, back up, verify (section 4.2) |
| Dec 30–Jan 1 | Backup copies and restore test finished; chain config and `genesis.ssz` rendered from the deposit logs; EL upgrade on the three servers; nodes, peers and validator clients started. All of it is done by the evening of Jan 1; app pin PR prepared |
| **Jan 2, 10:00 WIB** | Beacon genesis (private). Shanghai at epoch 1, 10:03:12. The maintainers sign the funding batch offline; the four system contracts are deployed and verified |
| Jan 2, evening | Contracts verified, or decide to move `E`. `move-e.sh` must start on the last server by Jan 3, 09:36 WIB (2 hours before `E`) |
| Before Jan 3, 10:00 WIB | Latest start of the 48-hour app soak (section 3.1). Planned start: Dec 29 |
| **Jan 3, 11:36 WIB** | Epochs `E` = 480 to `E`+2: Cancun, Prague 11:39:12, Osaka 11:42:24. `verify.sh --after-e`, then the request test (section 4.9 item 6). Final app pins |
| Jan 4–5 | Verification (section 4.9); app 2.0 release candidate with final pins. The 48-hour app soak has passed before the go/no-go (section 3.1) |
| Jan 5, 10:00 WIB | Go/no-go for the relaunch |
| **~Jan 6** | Public relaunch: the read-only node retired, RPC served by 1.17 with writes, gateways open, app 2.0 released, announcement. **Point of no return** |
| After relaunch | Further servers join through normal deposits |

**Fallback.** If the freeze slips by some days, genesis, `E` and the window move by the same number of days: add
86,400 s per day to the genesis time, move `E_WINDOW_START` and `E_WINDOW_END`, and keep `E` = 480. If only the
genesis slips, the same hour on Jan 3 or Jan 4 still fits the window with `E` = 480, and Jan 5 does not.

### 3.1 Conditions for the relaunch (D22, D23)

If one of these is open on Jan 5, only the relaunch moves. The private chain and the read-only RPC keep running, and a
rollback stays possible (section 4.10).

- Section 4.9 passed after `E`+2.
- App 2.0 is ready: phase 19 done, the review of phase 3 closed, and the final 1912 chain config, pins and gateway list built in.
- The app's **48-hour soak** has passed (D24): one validator, run by the app in full mode on an Ubuntu machine, against the devnet.
  - The clock starts when the validator attests, not when it is deposited. **Latest start: Jan 3, 10:00 WIB**, for the go/no-go on
    Jan 5, 10:00 WIB. That leaves no room for a restart. The planned start on Dec 29 does.
  - A change to node or validator code after the start restarts the 48 hours. New versions of the pinned geth or Nimbus count as
    such a change. The version number, the 1912 chain config, pins and the gateway list do not (O12).
  - The soak keeps running after the 48 hours, and findings are fixed as they come. A fix in node or validator code that goes
    into the release restarts the 48 hours. Otherwise it ships in the next release.
- In app 2.0, running a validator is marked **beta**, with a warning (D24).
- App phase 18 (delegation) is **not** a condition: the staking pool comes after the relaunch (D6).

## 4. Steps

Each step is a script in `mainnet/scripts/`, idempotent, with `--dry-run`, run per server, and it
writes a timestamped log line `step=<name> start/end duration_s=` so Rehearsal 2 yields step times.

### 4.1 Preflight (every server, every run)

`preflight.sh` (read-only) **fails** unless all of these hold:

- NTP synchronized, offset < 100 ms. On a VM: `timedatectl` `NTPSynchronized=yes` and the offset
  from `chronyc` or `timesyncd`. In a container that has neither (`srv-b`): the Proxmox host's
  state from `HOST_NTP` in `host.env`, read there by a maintainer less than 24 h before;
- free disk ≥ 2.5 × datadir size;
- the expected geth versions, and PM2/systemd state;
- UPS: `upsc <ups>@<pve-b>` (`UPS_NAME`, the same on all three servers) reads the one NUT server over
  the network (section 4.7.1) and reports on line; the guest needs only the NUT client. The guest has a shutdown timeout ≥ the
  measured clean stop time. Required on all three servers (section 4.6.1). The one exception is
  `UPS_OVERRIDE` in `host.env`: printed as a WARN, accepted only on `srv-c` for Rehearsal 1 (until
  Dec 23), refused for Rehearsal 2 and the migration;
- the alert cron of section 4.7 installed and its last run fresh (after genesis);
- P2P firewall rules present;
- the keyless-sender guard reports OK (section 4.5.1), until the freeze.

### 4.2 Freeze and backup (item 2), Dec 30

Order matters. Plain prose because a wrong order loses blocks. The commands are in the production
freeze runbook of `mainnet/README.md`; the maintainers' offline backup of the key files is its first
step, and the freeze does not go on without it:

1. Run the keyless-sender guard once more by hand (`--no-post`) and require OK. Then remove its
   cron from the telemetry VM, because from relaunch on the deployer funds those accounts on
   purpose. Check the deployer's nonce bump from Rehearsal 2 is mined on real 1912 (R5), and
   `verify-deposits.sh` reports all 63 deposits. Stop if any check fails.
2. Stop RPC: the gateways stop forwarding to the 1912 nodes. They answer a fixed "migration"
   error, which plain nginx can do. From here on no user transaction can enter a server's txpool.
3. Block all P2P from outside the three servers, on `srv-a`, `srv-b` and `srv-c` (firewall,
   inbound and outbound, TCP and UDP, every geth P2P port). Outside 1.x nodes peer with the
   servers, and some mine (Q-S4). Then drop the outside peers that are still connected and check,
   on every geth process (local IPC, `admin.peers`), that each peer is another server process.
   Record the head `H3` at this moment. From here outside miners cannot extend the servers' chain.
4. Stop the server miners (`miner.stop()` via IPC, then the PM2 miner apps with the soft-shutdown).
   Record the head `H4` at this moment.
5. Wait 2 minutes. Read the head on every remaining server process (local IPC). All must report
   the same number and hash. That block is `N`. If they differ, wait for the mesh to agree; never
   pick a block one server lacks. Then check the etherbases: every block from `H3 + 1` to `N` has
   a server etherbase, and `N = H4` (no block after the miners stopped). If a block after `H3`
   comes from a non-server etherbase, an outside path is still open: stop, find and close it. Then
   the maintainers set every server back to the last block before it (`debug_setHead`, as in
   4.5.1 LOST option (a)), and repeat steps 3–5.
6. Record, using geth 1.10.26 while it still reports it: `N`, `hash(N)`, `stateRoot(N)`,
   `timestamp(N)`, `totalDifficulty(N)`, `TD(N-1)`. From the deposit contract at `N`, record
   `get_deposit_count()` (must be 63), `get_deposit_root()` and its balance (must be 2,016 CMU).
   Write them to `freeze.json` and print its sha256. `TTD = TD(N)`.
7. Snapshot sample balances at `N` (section 4.9) into `balances-N.json`.
8. Stop every geth with the soft-shutdown and check `Blockchain stopped` in the log. From here the
   chain-metrics collector reports every node down: silence its alerts until the new stack runs.
9. Copy `srv-a`'s stopped node datadir to the read-only node's own directory. Start the read-only
   node (section 4.2.1) and point at it the nginx :8585 front on all three servers (Q-S2) and the
   bot's `RPC_URL` (Q-S7). Reads are back; they were down from step 2 (expected under an hour; R2
   measures it).
10. Back up every datadir (both processes on every server): `tar` + `zstd`, plus the start
    scripts, ecosystem files and binaries, with a sha256 manifest. Key files (node keys, keystores)
    are never in these archives: the maintainers back them up offline before step 1.
11. Copy each archive to the telemetry VM (Q-S5), and `srv-b`'s also to a second host, because the
    telemetry VM shares `srv-b`'s Proxmox host. Verify the sha256 on every copy.
12. Restore test: unpack each server's archives into a scratch dir, start the archived geth 1.10.26
    on both datadirs without P2P in an empty network namespace, and check head = `N`, `hash(N)` and the sample
    balances. Delete the scratch copy.

Cost if a step is skipped: blocks or user transactions after `N` are lost (2–4), or rollback is
impossible (10–12).

#### 4.2.1 Read-only RPC, Dec 30 to the relaunch (maintainer decision)

The nginx method filter is dropped: it would need the njs module, which is not approved. The guard
is the read-only node itself:

- geth 1.10.26 started from a copy of a datadir at `N`, with `--nodiscover --maxpeers 0`, no
  static peers, no P2P listener at all (`ListenAddr = ""`, `NoDial`), no mining, no unlocked accounts, `--http.api eth,net,web3`.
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

- First: `admin.peers` is empty, and the node has no P2P listener and no discovery. If not, the check
  stops there and sends nothing.
- Each listed read answers at `N`.
- `eth_sendRawTransaction` is refused for a transaction that **nobody** can own: its signature is
  random, so no private key exists. So even a bug could not move funds.
- `eth_sendTransaction` is refused.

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

Time estimate for about 776,000 blocks (`N`, Q-S3): the ops notes record a 1.10.26 full sync of
282k blocks in about 7 minutes (≈ 670 blocks/s, mostly empty blocks). Export plus import should be
in the same order: **15–60 min on `srv-a` (NVMe SSD); budget up to 3 h on `srv-b` (HDD RAID) and
`srv-c` (single shared HDD)**. R1 measures it (gate G2).

Run the upgrade on one server first (`srv-a`), compare `hash(N)`/`stateRoot(N)`, then on `srv-b`
and `srv-c`. A server whose result differs is rebuilt from `srv-a`'s copy.

Production (`upgrade-el.sh --production`) uses path A, which passed in Rehearsal 1 (G1). It copies the frozen data to
the new stack's directory and only reads the original.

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
| `cancunTime`, `pragueTime`, `osakaTime` | `time(E)`, `time(E+1)`, `time(E+2)` (Deneb, Electra, Fulu) |
| `bpo1Time`, `bpo2Time` | `time(E+2)`, mainnet's BPO1/BPO2 values (as the devnet) |
| `blobSchedule` | as the devnet (cancun, prague, bpo1, bpo2) |
| `depositContractAddress` | the address deployed in section 4.5 |

The script reads both rendered files back and asserts that each EL time equals its CL epoch time and
that `BLOB_SCHEDULE` starts at `E`+2. It also asserts 1 < `E` < `E`+1 < `E`+2 (no shared epoch),
`timestamp(N) < genesis_time`, and that `time(E)` to `time(E+2)` lie in the window of
`fork-schedule.env` (Jan 2 to Jan 5, UTC) with at least one day between `time(1)` and `time(E)`.

Planned values (D22), checked with `check_e_window`: `--genesis-time 1798858800` (Jan 2, 03:00:00 UTC, 10:00 WIB) and
`--e-epoch 480` (Jan 3, 04:36:00 UTC, 11:36 WIB). For that genesis the check accepts `E` from 451 to 1741.

`config.yaml`: mainnet preset, `SLOT_DURATION_MS: 6000`, `CONFIG_NAME` of our choice,
`GENESIS_FORK_VERSION` and the later fork versions new (never the devnet's), fixed **before** any
validator key is created because every deposit signature commits to it (R19),
`TERMINAL_TOTAL_DIFFICULTY: TD(N)`, `ALTAIR/BELLATRIX_FORK_EPOCH: 0`, `CAPELLA_FORK_EPOCH: 1`,
`DENEB_FORK_EPOCH: E`, `ELECTRA_FORK_EPOCH: E+1`, `FULU_FORK_EPOCH: E+2`, `GLOAS` and later off, `DEPOSIT_CHAIN_ID`/`DEPOSIT_NETWORK_ID:
1912`, `DEPOSIT_CONTRACT_ADDRESS`, `MIN_GENESIS_ACTIVE_VALIDATOR_COUNT: 63`, `MIN_GENESIS_TIME` and
`GENESIS_DELAY` so that genesis lands on Jan 2 (`GENESIS_DELAY` only sets `MIN_GENESIS_TIME`, one day earlier; nothing waits for it).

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

1. The deployer account (section 2.1) deploys the canonical deposit-contract creation code from
   the consensus-specs release. Who pays: the deployer (gas only; 2,146,480 gas by
   `eth_estimateGas` on Dec 17, sent with a fixed limit of 2,500,000). `deploy-deposit.sh --print`
   writes the unsigned transaction and the maintainers sign it with the offline batch signer
   (`mainnet/offline-sign/`, runbook in `mainnet/README.md`). The nonce, and the contract address that
   follows from it, are taken from the chain at signing time.
2. Verify with `deploy-deposit.sh --verify`: the deploy block holds a successful creation
   transaction with exactly the pinned creation code, which proves that the contract started empty;
   `keccak(eth_getCode)` equals the keccak of the runtime code in the devnet `genesis.json` alloc;
   `get_deposit_count()` and `get_deposit_root()` at the head match the `DepositEvent` logs since the
   deploy block. It reads no old state, which a non-archive node drops after 128 blocks. `--out`
   records the address and the deploy block (both go into `chainParams.depositContract`) and
   requires 0 deposits.

The four keyless contracts (after relaunch, private window between epoch 1 and `E`):

1. The deployer sends 0.25 CMU to each of the four senders. Who pays: the deployer (1 CMU + gas).
   `deploy-system.sh --production fund` writes the unsigned batch; the maintainers sign it offline and send it.
   **In a rehearsal the throwaway key signs these four, never the deployer** (chain id 1912, R5).
2. Submit the four raw transactions (copied from the EIPs, sha256 of each pinned in the script)
   to one server's local RPC, started for this step with `--rpc.allow-unprotected-txs`.
3. Verify each: contract code keccak equals the devnet alloc code at the same address; contract
   nonce 1; sender nonce 1. `E` stands only after all four pass: 4788 is first used at `E`, the
   other three at `E`+1 (Prague), so the one deadline `E` covers them all.
4. If any fails or is late: `E` is moved later in `config.yaml` and `genesis.json` on every server
   before it arrives (all nodes are the maintainers' at that point, and the app pins are not
   released yet, R4). `move-e.sh` does this on one server after the other.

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
| CRITICAL | balance ≥ 0.25 CMU, or `pending` nonce > 0 | the deploy transaction can land in any next block | the maintainers decide within the hour. Option 1: an **emergency freeze now** (section 4.2 steps 2–4 at once, `N` = the agreed head before the transaction is mined); any deposits and R2 not yet done move into the migration window, or the schedule slips. Option 2: accept the risk until Dec 30 |
| LOST | `latest` nonce > 0 and no code at the contract address | the creation failed on London rules; the address is lost on this chain | the maintainers choose. **(a)** A terminal block before the burn: `N` = the block before the failed creation, and every server is set back to it (`debug_setHead` on 1.10.26) before the backup. All later blocks are dropped, including user transactions and any deposits after it; these must be repeated and announced. **(b)** Keep the chain. For 7002 or 7251, Prague/Osaka can never activate with stock clients, so 1912 stays at Shanghai. For 4788 or 2935, the forks still activate (the calls are no-ops), but the contract is missing for good |

Option (a) is the only way to keep Prague on 1912 after a 7002/7251 burn. The 5-minute check is
there to catch CRITICAL before it becomes LOST.

### 4.6 Validator keys, deposits, beacon genesis, start order, slashing protection (item 6)

Client: **Lighthouse** beacon node and validator client on every validating server, as on the
devnet. Genesis validators: **63** = `srv-a` 21 + `srv-b` 21 + `srv-c` 21 (the devnet has 64; the
mainnet count is chosen for the finality margin, section 4.6.1).

Parameters (supplied on Dec 25; they go into the untracked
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

Deposits (real 1912, **Dec 27–28, after Rehearsal 2**, before the freeze):

1. `check-deposit-data.sh` checks each entry before any CMU moves:
   - the BLS signature is valid for the 1912 deposit domain;
   - the amount is 32 CMU;
   - the credentials match `WITHDRAWAL_ADDRESS`;
   - `deposit_data_root` is correct;
   - no pubkey appears twice;
   - per server, the count is 21 / 21 / 21.

   A deposit with a bad signature is ignored at genesis, and its 32 CMU stay locked in the
   contract.
2. The maintainers send `deposit()` with 32 CMU per validator from `DEPOSIT_FUNDERS`, each with a
   **fixed gas limit of 200,000**, never a wallet's estimate: in Rehearsal 1, 23 of 63 deposits sent
   with an estimate ran out of gas (highest use 84,702). One
   account sends all 63. `check-deposit-data.sh --batch` writes them as one unsigned batch with
   consecutive nonces; the maintainers sign it with the offline batch signer
   (`mainnet/offline-sign/`), which sends nothing. No server key signs it.
3. `verify-deposits.sh` (read-only) reads the `DepositEvent` logs and checks:
   - every expected pubkey appears once, with amount 32 CMU;
   - each deposit was sent by a `DEPOSIT_FUNDERS` account;
   - `get_deposit_count()` = 63;
   - the contract balance = 2,016 CMU.

Beacon genesis: built from those deposit logs at `N` (section 4.4). Total supply does not grow:
the genesis stake is the 2,016 CMU locked in the deposit contract.

Start order on each server (systemd units, not PM2, for the new stack):

1. Preflight (NTP, UPS/NUT gates; `preflight.sh --pos`), the PoS P2P firewall.
2. geth 1.17.11 on the upgraded datadir: JWT secret, engine API on localhost. Wait until head = `N`.
3. Lighthouse beacon node: `config.yaml` + `genesis.ssz`, genesis sync (no checkpoint),
   `--prune-payloads=false`, `--supernode` and the P2P flags of section 4.7
   item 7.
4. The other two servers become trusted peers of geth (`admin.addPeer`) and the beacon node (`add_peer`). A timer
   repeats it every minute: boot nodes, `--trusted-peers` and discovery do not bring a pair together again after a
   restart (measured on Lighthouse 8.3.3). Wait until both layers have both peers.
5. Lighthouse validator client last, with doppelganger protection on and a new, empty slashing DB. The first start at
   genesis needs both peers on the pinned genesis. Every later start needs one, or a second server's reboot
   during an outage would keep finality stopped (42 of 63 needed).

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
  `preflight.sh` refuses to start the stack without them. NUT as built: section 4.7.1.
- Each server carries 21 validators, so no server is special. `srv-c` sits on the host with the
  shared HDD and is the most likely to be slow; its disk alerts matter as much as the others'.
- Maintenance runs on one server at a time, only while the other two are healthy (all their
  validators live, finality lag ≤ 2 epochs). It is kept short, because during it finality has no
  spare. It never runs in the private window before `E`+2 is verified.
- **First follow-up after the relaunch: a fourth validating server**, joining through normal
  deposits. With four servers of about equal stake, one server down leaves about 75 %, so a single
  missed attestation no longer stops finality.

### 4.7 Lessons from the devnet stall, applied to every 1912 server (item 7)

Required on `srv-a`, `srv-b` and `srv-c` (section 4.6.1):

1. **Clean stop on power loss.** NUT shuts all three Proxmox hosts and their guests down (section 4.7.1).
   **They do not power on again by themselves.** The plan also adds: guest shutdown timeout ≥ measured clean-stop time of EL + beacon node (R1 measures it);
   `TimeoutStopSec` on the units ≥ that; VMs have the guest agent. R1 tests a `shutdown` of the
   rehearsal stack and checks that geth logs a clean stop and restarts at its head.
2. **Two independent synced ELs** at least: every validating server runs its own geth, peered with
   the others, so a rolled-back geth refills from a peer.
3. **Payload history on the beacon:** Lighthouse `--prune-payloads=false` on every server.
4. **NTP** synchronized on every host: preflight gate plus an alert.
5. **Restart after boot** via a boot unit that, like `devnet/host/nimbus-boot.sh`, starts the
   validator client unless a hold exists. Lighthouse exits with code 1 for a doppelganger and for other failures
   alike, so **every** exit 1 holds it until a maintainer releases it (`host/pos-vc.sh`).
6. **Alerts** to the Discord telemetry, every 5 minutes, like `devnet/host/devnet-alert.sh`:
   - EL head unchanged for 5 minutes;
   - finality lag > 2 epochs (the margin is thin);
   - fewer validators live on a server than it carries;
   - any EL, beacon or validator process exited;
   - NTP not synchronized;
   - EL peers < 2;
   - free disk < 10 %;
   - the disk stalls: everything on the server waited for it more than half of the last 5 minutes.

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
   and `earliest_custodied_data_column_slot` not after the first slot of `E`+2 (Fulu). `BOOTNODE_ENR` lists all three beacon ENRs.

#### 4.7.1 UPS and NUT as built (Dec 24)

One UPS feeds all three Proxmox hosts. Its cable goes to `pve-b`, so `pve-b` runs the only NUT server (primary), and
`pve-a` and `pve-c` are its clients (secondaries). The maintainers set this up by hand on the hosts; no script of this
repository changes it.

| On battery | What happens |
|---|---|
| under 5 minutes | nothing; power back cancels the timers |
| 5 minutes | `pve-a` and `pve-c` shut down, with `srv-a` and `srv-c`. `pve-c` stops `srv-c` first (up to 240 s), then its other guests |
| 21 minutes | `pve-b` shuts down, with `srv-b` and the telemetry VM |
| low battery, at any time | all three shut down at once |

- Each server has 240 s to stop (Proxmox shutdown timeout, `GUEST_SHUTDOWN_TIMEOUT_S`).
- The guests have the NUT client only to read the UPS state for `preflight.sh`. They do not shut down by themselves. The NUT
  port on `pve-b` is open only to the two other hosts and the three servers.
- **After 5 minutes on battery the chain loses finality:** only `srv-b`'s 21 of 63 validators are left. After 21 minutes it
  stops. It goes on when at least two servers are back.
- **The hosts must be powered on by hand after a UPS shutdown.** NUT does not cut the UPS output, so a host does not see
  the power come back and stays off. Runbook: "After a power loss" in `mainnet/README.md`.
- While `pve-b` is off, no server can read the UPS, and `preflight.sh` fails there.
- The older monitor-only UPS configuration of the telemetry setup must not be installed again: it would undo this.

Tested on Dec 24 with a simulated UPS and commands that only log: a short outage (cancelled), a long one, and low battery.
`preflight.sh` reads the UPS on all three servers. **Not tested:** a real shutdown through NUT, how long `pve-c` with its many
guests really needs, and the battery time (about 37 minutes is the UPS's own estimate).

### 4.8 Gateways, explorer, bot, telemetry (item 8)

- Each server gets the devnet pattern: a TLS front for JSON-RPC (port 8688) and a read-only beacon API
  proxy (8689) in one nginx container (`host/tls-gateway.sh`). The keys are created on the server, with
  a spare one. Pins (base64 SHA-256 of the SPKI) and gateway addresses go into the app build secrets
  (`gatewayEndpoints.ts` is generated at build), never into a tracked file or a log. Clients: before the
  relaunch the three servers and `GATEWAY_CLIENTS`, afterwards the clients that the :8585 site allows.
- The legacy plain-HTTP RPC (nginx :8585 on each server; used by the mobile app, the bot and CLI
  users with a saved server URL, Q-S2) stays at that address. It is read-only from the isolated
  node (section 4.2.1) from Dec 30 to the relaunch, then served by geth 1.17 with writes back on
  (`gateway.sh pos --relaunch`). That command writes the marker that ends the rollback (section 4.10).
- geth 1.17 serves only `eth`, `net` and `web3` over HTTP. `txpool` is off since PR 5: nothing used it, and
  after the relaunch it would show every user's pending transactions.
- Checks (`check-services.sh server` on each server, `client` from an allowed machine):
  - TLS handshake, SPKI pin and allowlist per gateway;
  - `eth_chainId = 0x778`, and PoS blocks on top of `N`;
  - beacon `/eth/v1/beacon/genesis` = pinned genesis root and time; the same finalized root on all three;
  - the telemetry collector points at the new RPC ports (the miner ports disappear).
- By hand (list in `mainnet/README.md`):
  - the explorer indexes across `N` without a reorg error, and shows proposers (fee recipients)
    instead of miners;
  - the bot reads the head and has no mining feature left on;
  - Alloy reads the new unit logs.

### 4.9 Verification after relaunch (item 9)

`verify.sh`, run in the private window and again after the public relaunch:

1. **Finality:** the finalized epoch advances, with lag ≤ 2 epochs. All 63 validators are live, and
   every beacon node has the same finalized root.
2. **Balances:** `balances-N.json` holds a fixed sample:
   - the 20 largest holders;
   - the deployer and the treasury;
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
6. After `E`+2: one deposit, one consolidation request and one partial withdrawal request are processed (section 4.9.1).

#### 4.9.1 Deposit and request test on one genesis validator (proposed)

The first version of this test sent a partial withdrawal request for a genesis validator. That proves nothing: their
credentials are `0x01`, and `process_withdrawal_request` drops a partial request without `0x02` (compounding) credentials.
The transaction would succeed and the beacon chain would ignore it. Checked against consensus-specs v1.6.0 (Electra) and
EIP-7002/7251. The new test uses all three request types on **one** validator, without a 64th validator and without an exit, so the
finality margin of section 4.6.1 does not change.

| # | Transaction | What the chain must show |
|---|---|---|
| 1 | From `WITHDRAWAL_ADDRESS` to the 7251 contract: 96 bytes, the validator's public key **twice** (source = target), value ≥ the fee | the credentials change from `0x01` to `0x02`, the address stays (EIP-7251, `switch_to_compounding_validator`) |
| 2 | A deposit of 1 CMU for the same public key, through the deposit contract, from any maintainer account | the deposit is in `pending_deposits`, then the balance grows by 1 CMU, a few epochs later once its slot is finalized (EIP-6110) |
| 3 | When 2 is credited, from `WITHDRAWAL_ADDRESS` to the 7002 contract: 56 bytes, public key + amount in gwei (`uint64`, big-endian) = 0.5 CMU, value ≥ the fee | an entry in `pending_partial_withdrawals` (EIP-7002) |
| 4 | none | after the entry's `withdrawable_epoch`, a block's withdrawals pay 0.5 CMU to `WITHDRAWAL_ADDRESS` |

- **The fee** is what each contract returns to a call with empty input. Read it just before signing.
- **Gas of step 2:** set the limit to 200,000 by hand. In Rehearsal 1, 23 of 63 deposits ran out of gas with a lower one.
- **Never send amount 0 in step 3:** that is a full exit, and leaves 62 validators.
- **Conditions of step 3** in the spec: the validator is active for at least 256 epochs (true from epoch 256, before `E`), its effective balance is
  at least 32 CMU and its balance is above 32 CMU. Step 2 provides the excess. Without it the request is dropped without an error.
- **Time:** the withdrawal is due 5 + 256 epochs after step 3, about 13 h 55 min. Steps 1 to 3 on Jan 3 finish it on Jan 4. Send step 3
  by the evening of Jan 4, or it is not done before the go/no-go.
- **What stays:** the change to `0x02` cannot be undone. This validator's rewards are no longer paid out by themselves, only on
  request. Take one validator of `srv-a` and write its index down.
- **Signing:** offline by the maintainers, as the funding batch. No script here builds these three transactions yet.
- **Rollback:** their senders count in the `nonces` step of section 4.10. The deposit of step 2, sent again on PoW, would lock 1 CMU.
- Run the same four steps on the devnet first. It has the same two contracts and the same 256-epoch values.

### 4.10 Rollback (item 10)

`rollback.sh --production <step>`, on all three servers step by step (runbook in `mainnet/README.md`):

1. `check`, `stop-pos`: hold the validator client, list the PoS chain's transactions, stop the PoS stack and disable
   its units. Its data and the slashing DBs stay for analysis.
2. `restore`: verify the archive first, so that a good copy exists before geth 1.10.26 opens the original. Then check the
   frozen datadirs at `N` without a network; the archive's chain data go in only when that fails.
3. `start-node`, `start-miner`: behind the P2P firewall, with only the three servers as peers.
4. `pin-file`, `pin`: once 12 blocks are on top of `N`+1, both geth on every server restart with
   `--eth.requiredblocks <N+1>=<hash>`. Pinning `N` is not enough: an outside node that mined on after the freeze has the
   same `N`. CI proves with a real geth 1.10.26 that a peer on such a fork is dropped.
5. `nonces`: both chains have id 1912, so a transaction of the PoS chain can be sent again on PoW. Every sender of a
   mined, pending or only signed transaction (all signed batches, the deposits included) must first use those nonces on
   PoW with transactions to itself. A deposit sent again would lock 32 CMU.
6. `open`: P2P open, :8585 back on the restored node, the read-only node deleted, the PoS stack set aside. Then announce.

Rehearsal 2 runs `check --dry-run` on the three production servers, and `rollback.sh --rehearsal` on `srv-c`'s copy as the
last step before the wipe.

Rollback is lossless for users until the public relaunch, because until then only maintainer
transactions (system-contract deploys and the test of section 4.9.1) exist on the PoS chain. One cost stays: the 2,016 CMU of
genesis deposits remain locked in the deposit contract on the PoW chain, which has no withdrawal
path (R21). **Point of no return: the public relaunch (~Jan 6)**, when RPC writes come back,
gateways accept user transactions and app 2.0 ships with the pins. After it, a rollback would drop
users' PoS transactions and is not offered: `rollback.sh` refuses once `gateway.sh pos --relaunch` ran. Backups are kept until 30 days after relaunch.

### 4.11 User communication (item 11)

Through the existing announcement feed, plus the channels the maintainers use:

| When | Message |
|---|---|
| Dec 23 | Date of the freeze; balances are kept; outside mining ends Dec 29; the 1.x local node stops working |
| **Dec 29** | **End of mining for app users** (maintainer decision D13): from now on only the server miners produce blocks, until the freeze; stop the app's miner |
| Dec 27–28 | Reminder with the new freeze date; transactions are refused after the freeze time; blocks mined after the freeze are discarded |
| Dec 30 (freeze) | Chain paused at block `N`; balances stay visible; sends are refused until relaunch (the error reads "tx fee … exceeds the configured cap"); a send from the 1.x desktop app is lost; relaunch planned ~Jan 6, later if the checks need more time |
| Jan 3 | Progress. If the relaunch moves: the new date, at the latest on Jan 5, then weekly |
| ~Jan 6 | Relaunch; update to app 2.0; what works in 1.x; CLI users set their RPC to a server address (below) |

What 1.x users see from Dec 30 to the relaunch (who reads what: Q-S2):

- The mobile app, and the CLI with a saved server URL, show balances and history at `N` through
  the read-only RPC. Reads are briefly down during freeze steps 2–9. A send fails with the fee-cap
  error.
- The 1.x desktop app, its Explorer page and the CLI on its default `local` network read the
  user's own local node. Once P2P closes (freeze step 3), that node stays at `N` or follows an
  outside PoW fork that is discarded. A send from it can still enter that node's pool, or an
  outside fork, and **is never part of the relaunched chain**. The announcements say so.
- Mining stops.

After relaunch: the mobile app and a CLI with a server URL work for balances and sends. The 1.x
desktop app and its local node do not, because geth 1.10.26 cannot follow PoS: its users move to
app 2.0.

**CLI users** (Q-S2): the CLI's default network `local` is the app's local node, which cannot
follow the PoS chain. The relaunch announcement (~Jan 6) tells CLI users to point the CLI at a
server RPC address that the announcement gives:

```bash
cmu network save <server RPC address from the announcement> --name cointmu
cmu network use cointmu
cmu network ping
```

The Dec 23 and Dec 27–28 messages say this is coming.

## 5. Rehearsals on `srv-c`

Rules (decided): chain ID 1912; no bootnodes; P2P firewalled from all other servers and never
peered with `srv-a`/`srv-b`; maintainers only; no transactions from any user account; throwaway
validator keys deleted afterwards.

Setup:

1. Stop the production miner on `srv-c` for the rehearsal; its production node keeps running
   (R11).
2. Take the copy: soft-stop the production node, copy `node-data`, start it again (a few minutes).
   The bot reads this node (Q-S7) and loses its RPC for those minutes (section 2.2).
3. The rehearsal stack runs as its own user, with its own dirs and ports. It uses
   `--nodiscover --maxpeers 0` for 1.10.26, no static peers, and a firewall rule that drops its P2P
   ports for every source.
4. The host's IO caps exempt this VM. Run the export/import with a temporary IO limit or at
   night (R11).
5. Validators: 63 throwaway keys in three Lighthouse validator clients of 21 each, so the
   rehearsal mirrors production and the finality margin can be measured (gate G11). Same fork order
   as production (Shanghai at epoch 1, Cancun/Prague/Osaka at a short `E`, `E`+1, `E`+2), 6 s slots.

Deployer and nonce (R5): the rehearsal signs **exactly one** transaction from the deployer. It is
a transfer to a throwaway rehearsal key of 63 × 32 + 2 = 2,018 CMU. That transfer exists on the
copy only, but the deployer must hold that balance on 1912 when the copy is taken (funded with
2,020 CMU by Dec 21, section 2.1). The throwaway
key does every other rehearsal transaction: the deposit contract on the copy in R1, the rehearsal
deposits, and the four sender fundings. After each rehearsal the maintainers send one
self-transaction from the deployer on real 1912, so the rehearsal transaction can never be
replayed there. Rehearsal 2 signs with the nonce the deployer has then, so it needs its own. A replayed funding of a keyless sender on PoW 1912 would let anyone burn a
system-contract address (section 4.5.1).

Deposits: R1 and R2 build their genesis from the throwaway deposits on the copy, with the same
scripts as production. The R2 copy is taken **before** any real deposit (R20). A copy holding real
deposits would put the production validators into the rehearsal genesis, offline, and the
rehearsal chain could not finalize.

Rehearsal 1 (Dec 22) gates:

| Gate | Question | If it fails |
|---|---|---|
| G1 | 1.17.11 opens the 1.10 datadir; `hash(N)`, `stateRoot(N)` and samples equal | export/import (G2) |
| G2 | export/import time and result; peak memory of one server's stack (geth 1.17 + beacon node `--supernode` + one validator client) | if > 3 h on `srv-c`, plan Dec 30–Jan 1 around it, or move genesis; if the memory peak does not fit in 8 GiB with room for the OS, raise `srv-b` further (D16) |
| G3 | genesis tool builds a Bellatrix state on `N` from deposit logs | build it with `lcli` sub-commands or a small spec-based script; re-test before R2 |
| G4 | EL accepts the new fork fields on the existing DB (`geth init`) | path B always |
| G5 | first PoS block `N+1` produced; Shanghai at epoch 1; four keyless deploys; Cancun, Prague, Osaka at `E`, `E`+1, `E`+2, each checked on both layers; finality | fix config; re-run |
| G6 | clean stop/start under a guest shutdown; Lighthouse doppelganger exit code | adjust timeouts/units |
| G7 | 1.x RPC call list against 1.17 | list the breaks for the announcement |
| G8 | history flag so pre-merge blocks are served | — |
| G9 | a fresh node syncs the whole chain from the rehearsal node (checkpoint + EL backfill), as later servers will | ship datadir copies to new servers |
| G10 | read-only node: reads answer at `N`; sends refused by `--rpc.txfeecap`; no peers | fix the node flags before Dec 30 |
| G11 | stop one 21-validator client: finality holds with the other 42 attesting (exactly 2/3); then disable one more validator in a running client (Lighthouse VC API, `enabled: false`): finality stops; re-enable and restart: finality resumes | if finality does not hold at 42/63, the margin of section 4.6.1 is wrong: stop and re-plan the count before any real deposit |
| G12 | after `E`+2 (Osaka), **with a finalized epoch of 256 or later and at least 14 hours after genesis** (the 14 h rule below): an outside keyless Nimbus (no validator keys, the rehearsal `config.yaml` and `genesis.ssz`) syncs to the head from a recent finalized checkpoint (`--external-beacon-api-url` + `--trusted-block-root`, as the app does), peering only through the rehearsal beacon nodes' ENRs. The rehearsal beacons run with the section 4.7 item 7 flags; `/lighthouse/custody/info` shows 128 groups from the first slot of `E`+2 or earlier (columns exist only from Fulu on). For this gate only, the rehearsal P2P firewall lets in the one maintainer test machine, never `srv-a`/`srv-b`; the rule is removed afterwards and checked by `rehearsal-wipe.sh --verify` | fix the beacon flags or firewall and re-run before R2; production must not relaunch with app full mode unable to sync |

**The 14 h rule of G12** (found in Rehearsal 1, enforced by `g12-window.sh open`). A Nimbus that starts from a
checkpoint asks for the best light client update of that checkpoint's sync committee period (256 epochs). For the first
period Lighthouse v8.3.3 serves an update from slot 1 that Nimbus v26.11.2 refuses, and Nimbus exits. The finalized
checkpoint must therefore be in the second period. Epoch 256 starts 13 h 39 min after genesis and is finalized two
epochs later, at about 13 h 46 min, or later when finality was interrupted. So the gate has both conditions: finalized
epoch ≥ 256, and 14 hours since genesis. Rehearsal 1 failed G12 before that time and passed it after.

- Rehearsal 2: the stack must run for 14 hours between steps 13 and 17. Plan that wait into the three days.
- A new genesis (`rehearsal-wipe.sh --rewind`) starts the 14 hours again.
- Production: an app in full mode cannot start from a checkpoint in the first 14 hours after the genesis either. The relaunch
  comes days later, so no user meets this.

Rehearsal 2 (Dec 25–26) runs the final scripts end to end in the production order,
every step timed. Its fresh copy contains the real deposit contract (R6) and no real deposit.
Output: the step-time table that fixes the Dec 30–Jan 5 schedule, and a go/no-go.

R2 also dry-runs freeze steps 3–5 (section 4.2) on `srv-a`, `srv-b` and `srv-c`, read-only:

- print the firewall rules that would block P2P from outside the three servers;
- list each geth process's peers and mark every peer that is not a server process;
- read the etherbases of the last blocks and report any from a non-server etherbase.

**What Rehearsal 2 must confirm about the PoS stack** (PR 4), on `srv-c` with the rehearsal handed to the production units
(`host/pos-units.sh --rehearsal adopt`):

- `bn`, `bn-b` and the two geths find each other again within 2 minutes after a restart of either side and of both.
- After a reboot of the guest, everything starts in order and the firewall is on first. The reboot also stops the
  production node of `srv-c` for a short time, so it needs its own approval.
- The validator client stays down after a real doppelganger exit, and starts again after a clean stop, a kill and a reboot.
  With one pair down, the other still starts its validator client.
- The four fundings go through the offline batch with the throwaway key.
- `move-e.sh --rehearsal` moves `E` on the running chain, and Cancun, Prague and Osaka then come at the new epochs.
- Each alert fires once and clears once. The disk-stall limit fits `srv-c`'s shared disk, over a run through
  07:00-08:15 WIB.
- `p2p-fw.sh --pos` works with the real users, and `remove` opens the ports.
- G9 back to slot 0, G11 with the memory use while there is no finality, and G12 under its 14 h rule (above). All 63 deposits
  go through in one pass. The peak memory of one server's stack is known (Rehearsal 1: 4.03 GiB).

It cannot confirm three servers over the real network, or Docker on `srv-b`. Those are first seen in the private window,
so `preflight.sh --pos` runs on `srv-b` before the freeze as well: it reports the old geth and the missing firewall then,
but its Docker, container and memory checks must pass.

Nothing is applied on the production servers by the freeze dry run. The outside peers and blocks found go into the
go/no-go. On the rehearsal copy, which never peers, step 3 is applied for real and the check of
step 5 must pass.

The rehearsal wipe follows directly: EL data, CL data, keys, slashing DB, rehearsal dirs, users and
firewall rules of the rehearsal, checked by `rehearsal-wipe.sh --verify`. `srv-c` then creates its
21 production keys (section 4.6).

## 6. Rulings in this plan, with the cost if wrong

| # | Ruling | Cost if wrong |
|---|---|---|
| R1 | Tracked files use `srv-a`…`srv-c`; real names only in `host.env` and repository variables | Reviewers need the mapping; low |
| R2 | 4788/2935/7002/7251 deployed after Shanghai, not before the freeze | If deployed pre-freeze: canonical addresses burnt forever, Prague can never activate on 1912 |
| R3 | Beacon genesis at Bellatrix on `N`; Shanghai alone at epoch 1; Cancun, Prague and Osaka at `E`, `E`+1, `E`+2 | Chain does not start or forks at a fork epoch; found in R1, costs a re-render |
| R4 | Private genesis Jan 2, `E` Jan 3, public relaunch ~Jan 6, app pins released only after `E`+2 is verified | Less time for the EL upgrade on slow hosts; a late contract moves `E` and maybe the relaunch |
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
| R23 | `srv-c` production keys only after the verified rehearsal wipe, in a new path | A leftover rehearsal key or slashing DB mixed with production |
| R24 | `WITHDRAWAL_ADDRESS` and `DEPOSIT_FUNDERS` are required parameters; the key and deposit scripts refuse to run without valid values | Wrong credentials are fixed in the deposit for good (withdrawals go to that address) |
| R25 | The deployer is a new account funded with exactly 2,020 CMU before the R1 copy (Dec 21); its key stays in the maintainers' wallet. The treasury is a new offline account; the plan never signs with it | Underfunded: the rehearsal transfer or the four sender fundings fail. A deployer key on a server could fund a keyless sender before the freeze (4.5.1) |
| R26 | Outside mining until Dec 29, announced; server miners only from then to the freeze | Outside blocks before the freeze still count; any mined after P2P closes are discarded, which the announcements state |

## 7. Decisions and open items

Maintainer decisions (Dec 16):

| # | Decision |
|---|---|
| D1 | Shanghai at epoch 1; Cancun, Prague and Osaka at `E`, `E`+1 and `E`+2, after the four contracts are deployed and verified. **Changed Dec 23** (was: all three at `E`). Rehearsal 1 passed that schedule on geth and Lighthouse, but Nimbus v26.11.2, the app's pin, exits at start when two of these forks share an epoch (`checkForkConsistency`), so no app full node could follow 1912 |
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

Maintainer decisions (Dec 17):

| # | Decision |
|---|---|
| D13 | Outside miners (1.x app users) are allowed until Dec 29; then the end of mining is announced, and only the server miners run until the Jan 5 freeze |
| D14 | The second, off-host backup copy goes to the telemetry VM |
| D15 | Two new accounts: a deployer for the migration scripts, funded with only what the plan needs before Dec 22; a treasury of about 100,000 CMU, created and kept offline, never used by the plan |

Maintainer decisions (Dec 18, after PR #15):

| # | Decision |
|---|---|
| D16 | `srv-b` gets at least 8 GiB of memory before Jan 5 (Lighthouse `--supernode`); not conditional on R1 |
| D17 | Freeze: all P2P from outside the three servers is blocked before `N` is chosen, and no block after the miners stop may come from a non-server etherbase; R2 dry-runs it |
| D18 | `preflight.sh` reads NTP of a container from `HOST_NTP` and the UPS over the network; `UPS_OVERRIDE` only for R1 on `srv-c` |
| D19 | The relaunch announcement tells CLI users to set their RPC to a server address |

Maintainer decisions (Dec 25):

| # | Decision |
|---|---|
| D20 | Target for the freeze: **Dec 30** instead of Jan 5, only if every precondition holds. "Jan 5" in the older decisions above means the freeze |
| D21 | `WITHDRAWAL_ADDRESS` and one `DEPOSIT_FUNDERS` account supplied; their values are not in this public repository |
| D22 | Genesis Jan 2, 10:00 WIB; `E` = 480 (Jan 3, 11:36 WIB); window Jan 2 to Jan 6, 00:00 UTC; public relaunch about Jan 6 if app 2.0 is ready and the verification passes, otherwise only the relaunch moves. If the freeze slips, genesis, `E` and the window move by the same number of days. Replaces the dates in D3 and D11 |
| D23 | App phase 18 (delegation) is not a condition for app 2.0. The soak stays a condition for the relaunch (its length: D24) |
| D24 | The app soak takes 48 hours instead of 7 days, in full mode on Ubuntu against the devnet, and stays a condition for the relaunch. It keeps running afterwards. A change to node or validator code after the start restarts the 48 hours. Running a validator from the app ships in 2.0, marked beta with a warning |

Still open:

- **O1** ~~`WITHDRAWAL_ADDRESS` and `DEPOSIT_FUNDERS`~~: supplied on Dec 25 (D21).
- **O2** ~~Q-S1…Q-S8, the deployer's address and funding~~: done. Open from section 2.2: the treasury transfer, the end-of-mining
  announcement, and the second host for `srv-b`'s archive.
- **O3** First follow-up after the relaunch: a fourth validating server (host, date, funding of
  its deposits), so one server down no longer leaves the chain without a spare.
- **O4** ~~`preflight.sh` NTP on an LXC and UPS from the guest~~: fixed before R1 (D18, section
  4.1). ~~NUT, `upsd` on the LAN and `nut-client` in the guests~~: built on Dec 24 (section 4.7.1). Open: what
  that section lists as not tested.
- **O5** ~~`freeze.sh`: the peer check and the etherbase check of freeze steps 3–5 (D17)~~: written
  (`freeze.sh --production`, `host/p2p-fw.sh`). The dry runs passed on `srv-a` and `srv-b`
  on Dec 25. Open: `srv-c`, after its rehearsal wipe.

- **O6** After the relaunch geth still runs with `--nodiscover`: outside nodes reach it through its published
  enode. Turning discovery on is a decision for the relaunch.
- **O7** ~~Docker on `srv-b` (LXC)~~: the pinned versions run on `srv-a` and `srv-b`, and `srv-b` has 12 GiB (Dec 25). Open:
  `preflight.sh --pos` on all three before the freeze.
- **O8** ~~A second attempt after a rollback~~: solved in the scripts. `genesis_validators_root` is the hash of the genesis
  validators, so the same 63 deposits give the same root, and the first attempt's slashing DBs would block the new chain
  or, once deleted, its attestations would be evidence for slashing. The signing domain also holds the fork version. The
  second attempt therefore gets new versions for Altair to Fulu and new slashing DBs, with an unchanged
  `GENESIS_FORK_VERSION` (the deposits are signed with it). `rollback.sh open` sets the old stack aside, and
  `upgrade-el.sh` refuses versions that were used before. Open: a rehearsal on `srv-c` before any second attempt.
- **O9** ~~The dates after the freeze~~: decided on Dec 25 (D22). Open: app 2.0 with its real pins, and the soak (section 3.1).
- **O10** The 1.x app shows the balances from the servers only from 1.11.0 on. That version must be released before the freeze,
  with a built-in fallback text that names the new dates.
- **O11** The request test of section 4.9.1: the maintainers' approval of the change to `0x02`, and a run on the devnet.
- **O12** ~~What may change between the soaked commit and the release candidate~~: decided on Dec 25 (D24). A change to node or
  validator code restarts the 48 hours. The final 1912 chain config, pins and gateway list, which exist only after `E`+2, do not.

## 8. Script layout (written Dec 19–21)

```
mainnet/
  guard/                         4.5.1 keyless-sender guard (PR #9): script, cron, tests
  config/host.env.example        labels, ports, peers, webhook (fake values)
  config/deposits.env.example    WITHDRAWAL_ADDRESS, DEPOSIT_FUNDERS (fake values)
  config/fork-schedule.env       slot duration, E, genesis delay, fork versions
  chain-config/                  rendered public output, pinned by sha256
  scripts/preflight.sh           4.1
  scripts/freeze.sh              4.2 steps 1-8 (freeze-production.sh)
  host/p2p-fw.sh                 4.2 step 3
  host/gateway.sh                4.2 steps 2 and 9, 4.8 (pos --relaunch)
  host/tls-gateway.sh, nginx/    4.8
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
  scripts/start.sh               4.6 order (start-production.sh)
  scripts/move-e.sh              4.5 step 4
  scripts/verify.sh              4.9
  scripts/check-services.sh      4.8
  scripts/rollback.sh            4.10 (rollback-rehearsal.sh on srv-c)
  scripts/rehearsal-setup.sh     5 (isolation, copy, throwaway key)
  scripts/rehearsal-wipe.sh      5 (wipe after each rehearsal, --verify)
  host/pos-*.sh, host/units/     4.6, 4.7: systemd units, trusted peers, validator client hold, alerts
```
