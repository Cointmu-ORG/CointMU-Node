# mainnet/: chain 1912 PoW → PoS migration scripts

The plan is [`docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md`](../docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md)
(revision 4: 63 validators, 21 on each of `srv-a`, `srv-b`, `srv-c`). This directory holds the
scripts for the rehearsals on `srv-c`, the production freeze, the production PoS stack, the relaunch and the
rollback before it.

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
  - a rehearsal execution node has a peer that is not on loopback;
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
| `config/pos.env` | the production PoS stack: directory, users, ports |
| `config/docker.env` | pinned Docker Engine version and Docker's apt key |
| `config/requirements-bls.txt` | hash-pinned `py_ecc` for the BLS check of deposit data |
| `contracts/` | the canonical deposit contract and the four EIP system-contract deploy transactions, with hashes |
| `host/install-docker.sh` | the Docker host prerequisite |
| `host/rehearsal-fw.sh` | iptables/ip6tables isolation of the rehearsal user |
| `host/p2p-fw.sh` | nftables: P2P only between the three servers, from the freeze to the relaunch |
| `host/pos-units.sh`, `host/units/` | the systemd units of the PoS stack, and handing a rehearsal to them |
| `host/pos-run.sh`, `host/pos-peers.sh`, `host/pos-vc.sh`, `host/pos-alert.sh` | what the units and the cron run: one container, the trusted peers, the validator client's hold and slashing DB copies, the alerts |
| `host/gateway.sh` | nginx :8585: migration error, read-only node, original, and geth 1.17 at the relaunch |
| `host/tls-gateway.sh`, `nginx/tls-gateway.conf` | the TLS gateway for app 2.0: JSON-RPC and the read-only beacon API, with pinned keys |
| `scripts/` | the steps below; `lib.sh` is shared |
| `test-machine/g12-nimbus.sh` | gate G12 on the test machine: the outside, keyless Nimbus |
| `offline-sign/` | the maintainers' offline batch signer (Node, `ethers` 6.17.0 with its lockfile); never used on a server |
| `scripts/py/` | standard-library helpers (keccak, RLP, deposits, unsigned batches, chain config, BeaconState patch, balance sample) |
| `test/` | offline tests: `test_py.py` and `test-scripts.sh`, `test-g12.sh`, `test-forks.sh`, `test-rehearsal-steps.sh`, `test-freeze.sh`, `test-pos.sh`, `test-rollback.sh` (fake RPC, stub docker and iptables); `test-gateway.sh` (real nginx); `test-pos-real.sh` (real geth 1.17.11 and Lighthouse); `test-p2p-fw.sh` (real nft in its own network namespace) |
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
| 8 | `scripts/freeze.sh --rehearsal` (P2P firewall of the copy, block `N`, etherbase check, `freeze.json`, balance sample) | 4.2 | — |
| 9 | `scripts/readonly-node.sh --rehearsal` (runs `check-readonly.sh`) | 4.2.1 | G10 |
| 10 | `scripts/render-chain-config.sh --rehearsal` | 4.4, 4.6 | G3 |
| 11 | `scripts/upgrade-el.sh --rehearsal --path direct` | 4.3 | G1, G4, G8 |
| 12 | `scripts/upgrade-el.sh --rehearsal --path import` | 4.3 | G2 |
| 13 | `scripts/start.sh --rehearsal`: two pairs (el117 + bn, el117-b + bn-b) on the two upgraded datadirs; each pair's geth and beacon node peer with the other pair on loopback only | 4.6 | G3, G5 |
| 14 | `scripts/deploy-system.sh --rehearsal fund --batch FILE`, sign with the throwaway key and send (below), then `... deploy` (after epoch 1, before `E`, the first of the three forks) | 4.5 | G5 |
| 15 | `scripts/verify.sh --rehearsal`, again with `--after-e` once epoch `E`+2 (Osaka) has started: it checks Cancun, Prague and Osaka each at its own epoch | 4.9 | G5 |
| 16 | `scripts/rehearsal-margin.sh` | 4.6.1 | G11 |
| 17 | `scripts/g12-window.sh open`, `test-machine/g12-nimbus.sh` on the test machine, `scripts/g12-window.sh close` (below) | 4.7 | G12 |
| 18 | G6 (clean stop and restart), G7 (1.x RPC calls) and G9 (a fresh node syncs from slot 0) by hand: plan section 5 | 4.6, 4.9 | G6, G7, G9 |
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

### Step 14: who signs the four fundings

**The throwaway key, never the deployer.** The rehearsal chain has id 1912 too, so a transaction that the deployer
signs for it is also valid on real 1912. The script refuses when the throwaway address is the deployer's. The deployer signs
exactly one transaction per rehearsal, the transfer of step 3, and the self-transaction after step 19 consumes its nonce. That
also makes the throwaway key's own transactions worthless on real 1912, because its address stays empty there:
**never send anything to the throwaway address on real 1912.**

The batch goes through the offline signer, as in production. The throwaway key for its prompt comes from
`cast wallet private-key --mnemonic <secrets dir>/throwaway-mnemonic.txt --mnemonic-index 0`, run by a maintainer. Send the four `raw`
values only to the rehearsal's own geth: `http://127.0.0.1:<R_EL117_HTTP_PORT>` on `srv-c`.

### Rehearsal 2: the production units

After step 13, `host/pos-units.sh --rehearsal adopt` hands the containers to the production units (instances `r-a`, `r-b`,
`r-c`), and `host/pos-units.sh alert r-a` turns the alert on. What Rehearsal 2 must confirm is in plan section 5.
`rehearsal-wipe.sh` removes the units again, and the alert's flags with them.

After `adopt`, the peers connect within 1 to 3 minutes (Rehearsal 2): the units start without them, and
`cointmu-peers@<instance>.timer` adds them every minute. Until then the alert reports missing peers. The same timer adds
them again after a restart.

While its unit is enabled, never stop or start a container with `docker` alone: systemd starts it again, or loses track of
it. Use `systemctl stop|start cointmu-<geth|bn|vc>@<instance>`. G11 (`rehearsal-margin.sh`) and G12 (`g12-window.sh`) do so
themselves; while the G12 window is open, `bn-b` runs outside its unit and `close` hands it back.

The gateway: `host/tls-gateway.sh --rehearsal init`, then `--rehearsal start` puts it in front of pair 1 on loopback.
`devnet/scripts/check-proxy.sh https://127.0.0.1:18689 <pin> https://127.0.0.1:18688` with `CHAIN_ID_HEX=0x778` checks it;
the pin is the first line of `tls/pins.txt` in the rehearsal's secrets directory.

The rollback, in two parts:

- **On all three production servers, which only reads:** `scripts/rollback.sh --production check --dry-run`. It shows
  that the start scripts can take the pin and that PM2 gives geth enough time to stop. Run it as root.
- **On `srv-c`'s copy, as the last step before the wipe:** `scripts/rollback.sh --rehearsal`. It stops the PoS
  containers, mines past `N` with geth 1.10.26, pins block `N`+1 and lists the open nonces. Afterwards the copy is
  past `N`, so only `rehearsal-wipe.sh --yes` can follow.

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
   data Lighthouse serves for the first sync committee period (plan section 5, "The 14 h rule of G12"). A new genesis starts
   the 14 hours again.
3. On the test machine, follow the header of `test-machine/g12-nimbus.sh`. During the sync, run
   `scripts/g12-window.sh check` on `srv-c`.
4. `scripts/g12-window.sh close`, also when the test failed.

Two firewalls hold the rehearsal: the iptables chains of `host/rehearsal-fw.sh` and, from the freeze on, the nftables table of
`host/p2p-fw.sh --rehearsal`. `open` and `close` handle both. After a reboot only the first one comes back, and it isolates alone.

## Production freeze runbook (all three servers)

Plan section 4.2. Run as root on `srv-a`, `srv-b` and `srv-c`. **All three servers finish a step before
any server starts the next one**: the servers do not talk to each other, so the maintainers keep that
order. Each step refuses until the one before it is done on that server. Nothing here sends a transaction
on 1912, except step 10: it sends one test transaction, which nobody owns, to the isolated read-only
node only. No date is in the scripts.

**Before the freeze day**

- The same commit of this repository on all three servers, and `config/deposits.env` with `WITHDRAWAL_ADDRESS` and `DEPOSIT_FUNDERS`.
- `/var/lib/cointmu-mainnet/deposit-contract.env` from `deploy-deposit.sh --verify ... --out`, the same on all three servers.
- The 63 validator keys, created on their own servers (`scripts/init-validator-keys.sh --count 21`), and the 63 deposits, sent and
  verified. Copy the three `deposits-<server>.json` files to every server: steps 2 and 8 read them.
- Fill in the freeze lines of `config/host.env`: the same `MESH_SERVERS` and `SERVER_ETHERBASES` on all
  three servers, `NGINX_RPC_SITE`, `READONLY_UPSTREAM`, `PROD_MINER_DATADIR`.
- `scripts/preflight.sh` passes. It also names a missing tool (`nft`, `zstd`, `rsync`).
- Every server has Docker (`host/install-docker.sh --check`) and the pinned images, pulled. On `srv-a` the read-only node needs them on
  the freeze day.
- `scripts/preflight.sh --pos` on every server. Before the freeze only the old geth and the missing firewall may fail.
- On `srv-b`, a container: `HOST_NTP` read again less than 24 hours before each preflight.
- Dry run on every server, which only reads: `scripts/freeze.sh --dry-run --production close-p2p`
  and `stop-miner`. The first lists the outside peers, says whether outside miners are active, and
  shows that the server's kernel accepts the firewall rules (important on `srv-b`, a container) and
  that the PM2 unit exists that the firewall must start before.
- `scripts/backup.sh --dry-run create` on every server: it stops when a kit script mentions a key.

| # | Where | Command | Result |
|---|---|---|---|
| 1 | all | **Required: the offline key backup.** `scripts/backup.sh keys` lists the key files (paths only), the validator mnemonic among them. The maintainers copy them to offline media themselves and compare the `sha256sum` of each copy with the original; a mnemonic on paper is read back word by word. The backup in step 11 never contains a key, and a rollback needs the node keys | the maintainers confirm it for all three servers |
| 2 | all | `scripts/freeze.sh --production check --offline-key-backup-done --deployer-nonce <n> <a.json> <b.json> <c.json>` | guard OK, 63 deposits verified, the deployer's nonce as expected, nothing pending, PM2 gives both apps 60 s to stop. Then remove the guard's cron |
| 3 | all | `... --production gateway` | :8585 answers the migration error |
| 4 | all | `... --production close-p2p` | P2P only between the three servers, IPv4 and IPv6; `H3` |
| 5 | all | `... --production stop-miner` | this server mines no more; `H4` |
| 6 | all | `... --production head` | the head stood still for 2 minutes; `/var/lib/cointmu-mainnet/head-<server>.json` |
| 7 | all | Copy the three head files to each server, then `... --production agree <the three files>` | the same `N` everywhere; `H3` is the highest of the three, because P2P is closed only when the last server has closed it |
| 8 | all | `... --production record <a.json> <b.json> <c.json> [<0x address>...]` (addresses: the explorer's top holders) | `freeze.json`, `validators.txt`, `balances-N.json`. **Compare the sha256 of `freeze.json` between the servers** |
| 9 | all | `... --production stop` | every geth stopped cleanly; a reboot starts none. Silence the node alerts |
| 10 | `srv-a`, then all | On `srv-a`: `scripts/readonly-node.sh --production`. When it passes: `host/gateway.sh readonly` on `srv-a`, then on `srv-b` and `srv-c` | balances readable again on :8585 |
| 11 | all | `scripts/backup.sh create` | archives and `SHA256SUMS` in `/var/backups/cointmu-mainnet/<server>` |
| 12 | all | The maintainers copy that directory to the telemetry VM (`srv-b`'s also to a second host), with `scripts/backup.sh` next to it: [the commands](#copying-the-backup-while-the-firewall-is-on). On each copy: `backup.sh verify <dir>` | the printed sha256 is the same on every copy |
| 13 | all | `scripts/backup.sh restore-test <dir> --sample /var/lib/cointmu-mainnet/balances-N.json` | both archived datadirs start at `N` with the right hash and balances |

If a step fails:

- **Step 5, pending transactions:** wait for the next blocks and run it again. `--accept-pending` goes on
  and loses them; that is the maintainers' decision.
- **Step 7, a block from an outside miner:** the script names the last good block and changes nothing. Find
  and close the outside path. Then the maintainers set every server back to that block by hand
  (`debug_setHead`), start the miners again and repeat from step 4.
- **Going back before step 9:** start the miner app again, `host/p2p-fw.sh remove`, then
  `host/gateway.sh restore`, on every server.

`check-readonly.sh` first proves that the node has no P2P: no listener, no discovery, 0 peers, and
that the URL is that container's own. If any check fails, it stops and sends nothing. The test
transaction has a random signature that is valid for an address nobody has a key for, so no private key
exists at any time, neither on disk nor in memory.

### Copying the backup while the firewall is on

On `srv-a` geth runs as `netadmin`, which is also the maintainers' login user. From step 4 until the relaunch, whatever `netadmin`
starts there reaches only the three servers: `git pull` and a copy to the telemetry VM time out. Logging in from outside
still works, and root is not limited. So root sends the backup, with the maintainer's own key through the SSH agent: no key is
stored on the server. The same commands work on all three servers. Try them once with a small file before the freeze.

On the maintainer's machine (`<...>`: this server's own values, never committed):

```bash
eval "$(ssh-agent)" && ssh-add
ssh -A -t -p <ssh port> <login user>@<server>
```

Then on the server:

```bash
label=srv-a   # this server
to=<user>@<telemetry VM>:cointmu-backup/
sudo --preserve-env=SSH_AUTH_SOCK rsync -a --partial --info=progress2 -e 'ssh -p <ssh port>' "/var/backups/cointmu-mainnet/$label" "$to"
sudo --preserve-env=SSH_AUTH_SOCK rsync -a -e 'ssh -p <ssh port>' <clone>/mainnet/scripts/backup.sh "$to"
```

Compare the telemetry VM's host key when ssh asks for it. Without `sudo` the copy hangs on `srv-a`. After `exit`, stop the agent on the
maintainer's machine with `ssh-agent -k`, and check the copy on the telemetry VM:

```bash
bash cointmu-backup/backup.sh verify cointmu-backup/srv-a
```

New commits reach `srv-a`'s clone as a file: `git bundle create cointmu.bundle main` on the maintainer's machine, `scp` it to
`srv-a`, and there, in the clone, `git pull --ff-only ~/cointmu.bundle main`.

### When to open P2P again

`host/p2p-fw.sh remove` runs **once, on relaunch day**, not earlier. Until then the firewall is also what
keeps the new chain private. While it is on, the geth user can reach only loopback and the three servers:
`git pull` or `curl` as that user fails, and so does an outgoing `ssh`. The order:

1. Epoch `E`+2 is verified and the maintainers have decided to relaunch (the point of no return).
2. Check on every server that no PoW geth runs and that PM2 would start none (`pm2 ls`: `stopped`).
   Otherwise outside 1.x nodes would connect to it and mine a second chain on top of `N`.
3. `host/p2p-fw.sh remove` and `host/p2p-fw.sh --pos remove` on `srv-a`, `srv-b` and `srv-c`, **before** the new bootnodes and pins are
   published. Outside peers get no answer until this is done.
4. From outside, check that the new P2P port of each server answers. After the relaunch `scripts/check-services.sh server` fails
   while one of the two tables, or its boot unit, is left.
5. The gateways: [Relaunch runbook](#relaunch-runbook-gateways-and-services), which ends with
   `scripts/readonly-node.sh --production --remove` on `srv-a`.

In a rollback `rollback.sh open` removes it, as the last step.

Do not restart or reload `nftables.service` while the firewall is on: that empties every table. If it
happened, run `host/p2p-fw.sh apply` again; `check` finds it.

The firewall covers the old geth's user and P2P ports. The PoS containers run as other users and ports and have
their own table, `host/p2p-fw.sh --pos`, which `start.sh --production nodes` applies.

## PoS stack runbook (after the freeze, all three servers)

Plan sections 4.3 to 4.7 and 4.9. Run as root. **All three servers finish a step before any server starts
the next one**, as in the freeze. Each command takes `--dry-run`. No date is in the scripts.

**Before the first step**

- Docker runs on every server (`host/install-docker.sh --check`). `scripts/preflight.sh --pos` starts a real container
  from the pinned images. This matters on `srv-b`, an LXC container: some versions of the container runtime
  cannot start anything there. `srv-b` also needs its 8 GiB of memory (D16), and a way to reach Docker's apt
  repository and registry.
- `config/deposits.env` holds `WITHDRAWAL_ADDRESS`, and `/var/lib/cointmu-mainnet-secrets/keys` holds this server's 21 keys.
- For messages in Discord, put the webhook URL in `/var/lib/cointmu-mainnet-secrets/alert-webhook-url` (mode 600). Without it the
  alerts go to syslog only (tag `cointmu-alert`).

| # | Where | Command | Result |
|---|---|---|---|
| 1 | one server, then copy | `scripts/render-chain-config.sh --state-dir <dir> --rpc <url at N> --genesis-time <unix> --e-epoch <E>` | `mainnet/chain-config`, the same files on all three servers. **Compare `pins.txt`** |
| 2 | `srv-a`, then `srv-b`, `srv-c` | `scripts/upgrade-el.sh --production --backup <dir>` | geth 1.17.11 on a copy of the frozen data: `N`, its hash, its state root and the balances are right. The frozen data are only read |
| 3 | all | `scripts/start.sh --production nodes` | firewall and units on; geth at `N`, the beacon node on the pinned genesis; `pos-identity-<server>.json` in `/var/lib/cointmu-mainnet` |
| 4 | all | Copy the identity files between the servers, then `scripts/start.sh --production peers <file> <file>` | each server has both others as peers, in geth and in the beacon node |
| 5 | all, before genesis | `scripts/start.sh --production validators` | the validator client waits for its start conditions, then for the doppelganger check. The alert is on |
| 6 | all, after genesis | `scripts/verify.sh --production` | finality, balances, supply, peers. **Compare the finalized root** |
| 7 | one server, after epoch 1 | `scripts/deploy-system.sh --production fund --batch <file> --nonce <the deployer's next>` | an unsigned batch of four transfers of 0.25 CMU. The maintainers sign it offline and send it (below, steps 3 to 5 of the signing section) |
| 8 | the same server | `scripts/deploy-system.sh --production deploy` | the four system contracts are there and verified. `E` may stand |
| 9 | all, after `E`+2 | `scripts/verify.sh --production --after-e` | Cancun, Prague and Osaka on both layers |

If genesis or `E` must change **before** step 5, render again with `--force` and repeat steps 2 to 4. After step 5
only `scripts/move-e.sh` changes the chain config.

### Peers

A Lighthouse beacon node dials its boot nodes only once, when it starts, and geth forgets added peers when it
stops. In Rehearsal 1 a pair therefore stayed apart after a restart. The timer `cointmu-peers@mainnet` now names the
other two servers to both programs every minute. The programs redial them by themselves after that, about every
30 seconds. `host/pos-peers.sh mainnet` does the same by hand.

### When the validator client starts, and when it does not

The unit starts it only when the beacon node is on the pinned genesis, does not sync, and has trusted peers on the
same chain: **both** for the first start at genesis, **one** for every later start. With one server down and another
rebooting, 42 of 63 validators are needed, so waiting for both would keep finality stopped. Every start has
doppelganger protection and uses the existing slashing DB.

It stays down (**held**) after every exit with code 1, after a detected doppelganger, after `pos-vc.sh mainnet hold <reason>`,
and when it has never started although genesis is past. Reboots and the timer do not lift a hold. The alert reports it.

1. `host/pos-vc.sh mainnet status` says why. Read `docker logs cmu-pos-vc`.
2. After a doppelganger: find the other client with these keys, and stop it for good, before anything else.
3. Only when the keys run nowhere else: `host/pos-vc.sh mainnet release <reason>`, then
   `systemctl start cointmu-vc@mainnet`.

**The slashing DB is never deleted, replaced or started empty.** `allow-init` is only for keys that have never signed. The one
exception is a [second attempt after a rollback](#a-second-attempt-after-a-rollback), on new fork versions.

- Moving keys to another machine: stop the client, `pos-vc.sh mainnet hold <reason>`, export the EIP-3076 file, import it on the
  target, delete the keys on the source, then start the target.
- The daily copies (14 are kept) are old as soon as the client signs again. After a lost disk they are the last
  resort. Restore one only by the maintainers' decision, when the old client can never run again, and after the chain has
  finalized an epoch later than the last one in which the old client ran.

### After more than 13 hours without a new block

Lighthouse refuses to start when its head is older than 256 epochs (13 h 39 min). This affects a server that was down that
long, and all servers after such a stop of the chain. First compare its last finalized root with the other servers. Then
`touch /var/lib/cointmu-pos/state/ignore-ws-check`, restart `cointmu-bn@mainnet`, and delete the file once the node has synced.

### After a power loss

After 5 minutes on battery NUT shuts down the Proxmox hosts of `srv-a` and `srv-c`, after 21 minutes that of `srv-b`, and at low
battery all three at once (plan 4.7.1). **No host starts again by itself: power each one on by hand**, with its management
controller or its power button.

1. Wait until the power is stable. The battery is not full yet, so a second outage can reach low battery sooner.
2. Power on the host of `srv-b` first: it runs the NUT server that the other two read. Then the other two, close together,
   because finality needs two servers.
3. The three servers start with their hosts. On each, `upsc "$UPS_NAME" ups.status` (value in `host.env`) begins with `OL`.
4. Before the freeze: PM2 starts the old nodes; check with `pm2 ls`. After it: `systemctl list-units 'cointmu-*'`, then
   `host/pos-vc.sh mainnet status`. The validator client waits for its start conditions by itself. Do not lift a hold only
   because of the outage.
5. `scripts/verify.sh --production` when finality is back. If the chain stood still for more than 13 hours, first follow the
   section above.

### Moving `E` later

When the four system contracts are not verified in time, `E` must move: without them every Prague block is
invalid. On one server after the other, each at least 2 hours before the old `E`:
`scripts/move-e.sh --production --e <epoch>`, then `scripts/verify.sh --production` until finality is back, then the next
server. **All three need the same epoch and the same printed sha256 before the old `E`.** The server's validators attest again
about 3 epochs after the restart. Until then the other two are exactly 2/3. If the script fails half way, repair the cause and
run the same command again: it goes on with the unfinished move, without the finality check. Update the tracked `mainnet/chain-config` afterwards.

## Relaunch runbook: gateways and services

Plan section 4.8. Run as root. No date is in the scripts.

**Before the relaunch, on every server** (the app build needs the pins early):

1. `host.env`: `GATEWAY_CLIENTS`, the machines that may use the new gateway before the relaunch.
2. `host/tls-gateway.sh init`, once. It writes `gateway-endpoint-<server>.json` into `/var/lib/cointmu-mainnet-secrets`.
   That file holds an internal address: hand it to the app build as a secret, and never commit it. The spare key's pin
   is in it too, so back up `tls/spare-key.pem` offline.
3. Where `ufw` is active, allow TCP 8688 (JSON-RPC) and 8689 (beacon API) for the same clients. The maintainers add
   these rules by hand: no script changes `ufw`.
4. `host/tls-gateway.sh start`, then `scripts/check-services.sh server`.

**The relaunch**, after steps 1 to 4 of [When to open P2P again](#when-to-open-p2p-again):

| # | Where | Command | Result |
|---|---|---|---|
| 1 | all | Point `NODES` of the telemetry collector at geth 1.17's port, and remove the old ports | the collector reads the PoS chain |
| 2 | all | `host/gateway.sh pos --relaunch` | :8585 serves geth 1.17, sends included. **The point of no return:** it writes `/var/lib/cointmu-mainnet/relaunched`, and `rollback.sh` refuses on this server from then on. **Once it ran on any server, there is no rollback on any of them** |
| 3 | all | `host/tls-gateway.sh start` again, and the same clients in `ufw` | the gateway now allows the clients that the :8585 site allows |
| 4 | all | `scripts/check-services.sh server` | chain, genesis, both fronts and telemetry |
| 5 | a client machine | `scripts/check-services.sh client <the three endpoint files>` | every pin and allowlist, and one finalized root on all three |
| 6 | `srv-a` | `scripts/readonly-node.sh --production --remove` | the read-only node is gone |

The marker is per server: `rollback.sh` on a server without it does not know that another one was opened. Once
`gateway.sh pos --relaunch` ran on **any** server, do not roll back **any** of them.

Keep the marker file. Removing it does not bring a rollback back: users' transactions on the PoS chain would be lost.
Each gateway allows a client 20 requests per second with bursts of 100, so wait 10 seconds between two runs of `check-services.sh`.

By hand, because no script here can reach these programs:

- the explorer indexes across `N` without a reorg error, and shows fee recipients instead of miners;
- the bot reads the head, and no mining feature is left on;
- the log agent reads the units' logs (`journalctl -u 'cointmu-*'`) instead of the PM2 files.

## Rollback runbook (only before the relaunch)

**First check that `/var/lib/cointmu-mainnet/relaunched` exists on none of the three servers.** The marker is per server. Once
`host/gateway.sh pos --relaunch` ran on any server, there is no rollback on any of them.

Plan section 4.10. It brings PoW 1912 back from block `N`. Run as root. **All three servers finish a step before any
server starts the next one.** The 2,016 CMU of the deposits stay locked. All commands are
`scripts/rollback.sh --production <step>`, and each takes `--dry-run`.

| # | Step | Result |
|---|---|---|
| 1 | `check` | frozen, both P2P firewalls on, the start scripts can take the pin |
| 2 | `stop-pos` | the validator client is held and the TLS gateway closed first, so that no transaction comes in after the list; `pos-txs-<server>.json` lists the PoS chain's transactions; the PoS stack is off, its data and slashing DB stay |
| 3 | `restore --backup <dir>` | the archive is verified first, then the frozen datadirs are checked at `N` without a network. If a datadir fails, run it again with `--from-archive`: only that archive's chain data go in, and the old ones are kept next to them |
| 4 | `start-node` | the old geth runs behind the firewall, with the other servers as peers |
| 5 | `start-miner` | the old miner runs; a reboot starts both |
| 6 | `pin-file` | refuses until 12 blocks are on top of `N`+1. Copy the three `pin-<server>.json` files to every server |
| 7 | `pin <the three files>` | both geth run with `--eth.requiredblocks <N+1>=<hash>` and drop every peer on another fork |
| 8 | `nonces --signed <file>... <the three pos-txs files>` | no transaction of the PoS chain can be sent again on PoW (below) |
| 9 | `open` | both firewalls off, :8585 as before the freeze, the read-only node gone, the records in `rolled-back-<time>`, the PoS stack in `/var/lib/cointmu-pos.rolled-back-<time>` |

After step 9 turn the keyless guard's cron on again (plan 4.5.1), start the node alerts again and announce it.

**Why `N`+1 and not `N`:** an outside node that kept mining after the freeze has the same `N`, and may have more work.

**Step 8, replayed transactions.** Both chains have id 1912, so a transaction signed for one is valid on the other until its
sender has used that nonce. A deposit sent again on PoW would lock 32 CMU. The check therefore covers what was mined,
what was in a pool, and **every signed batch file, the deposits included, sent or not**: give each of them with `--signed`.
For each open nonce, `--batch-dir <dir>` writes an unsigned transaction of 0 CMU from the sender to itself. The maintainers
sign and send those (next section), then run step 8 again. The step refuses when a keyless sender holds 0.25 CMU or more on PoW.

**A server whose geth 1.17 does not answer** in step 2: start it again, or use `--pos-txs-unreadable`. At least one of the three
lists must be readable.

### A second attempt after a rollback

Step 9 set the first PoS stack aside on every server, as `/var/lib/cointmu-pos.rolled-back-<time>`: its data, its slashing
DB with the daily copies, and the last logs. The keys stay where they were created, and the 63 deposits stay valid.

The same 63 validators give the same `genesis_validators_root`, and the epochs start at 0 again. With the old fork versions, a
signature of the first attempt would count on the second chain, as a vote or as evidence for slashing. With new ones it
does not, so the second attempt may start with new slashing DBs.

1. **Rehearse it on `srv-c` first** with the rehearsal keys. No rehearsal has run a second attempt yet.
2. In `config/fork-schedule.env`, give `ALTAIR` to `FULU` six new values that were never used (for example
   `0x19120101` to `0x19120106`), by pull request. **`GENESIS_FORK_VERSION` never changes:** the deposits are signed with it.
   Set the new `E_WINDOW_START` and `E_WINDOW_END`. All three servers use that commit.
3. Freeze again from `freeze.sh --production check`. `backup.sh create` needs `--out <a new directory>`, because it never
   overwrites the first backup; give the same directory to `restore-test` and to `upgrade-el.sh --backup`.
4. Render with `render-chain-config.sh ... --force`. `upgrade-el.sh` refuses fork versions that the first attempt signed with,
   and a changed `GENESIS_FORK_VERSION`.
5. Go on with the PoS stack runbook. The beacon nodes have new network keys, so exchange the identity files again.

**Never start anything from the directory that was set aside, and never delete its `vc` directory.** Its `geth` directory may
go when the disk needs the space.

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
   refusal. A signed file is as good as a payment: anyone who has it can send it. Keep it offline until the
   relaunch, because a rollback must know every signed nonce (`rollback.sh nonces`). Delete it after that.
6. Check the result: `scripts/deploy-deposit.sh --verify <address> --block <block> --rpc <url> --out <file>`
   (take the address and block from the receipt), or `scripts/verify-deposits.sh` for the deposits.

## Tests

```sh
python3 -I mainnet/test/test_py.py
mainnet/test/test-scripts.sh
mainnet/test/test-g12.sh
mainnet/test/test-forks.sh
mainnet/test/test-rehearsal-steps.sh
mainnet/test/test-freeze.sh
mainnet/test/test-pos.sh
mainnet/test/test-rollback.sh
mainnet/test/test-gateway.sh   # needs Docker, or NGINX_BIN=/path/to/nginx
GETH117=/path/to/geth-1.17.11 LIGHTHOUSE=/path/to/lighthouse mainnet/test/test-pos-real.sh   # peers after restarts, for real
sudo unshare -n mainnet/test/test-p2p-fw.sh
sudo env GETH110=/path/to/geth-1.10.26 mainnet/test/test-freeze.sh   # backup, restore, rollback pin and read-only for real
(cd mainnet/offline-sign && npm ci --ignore-scripts) && node --test mainnet/test/test-signer.mjs
git ls-files -z '*.sh' | xargs -0 shellcheck -x --source-path=SCRIPTDIR --severity=warning
```

Only `test-gateway.sh` needs Docker, and no test a network beyond 127.0.0.1 (`npm ci` downloads the signer's packages,
Docker the nginx image). Only the two
`sudo` lines need root, for a network namespace of their own; they do not touch the host's rules. CI runs all of them.
