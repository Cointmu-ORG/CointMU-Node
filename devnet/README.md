# CointMU PoS devnet

A throwaway proof-of-stake chain for **UI and app testing only, not production**. It has no link
to chain 1912. It runs on one LAN host as its own compose project (`cointmu-devnet`) with its own
networks, volumes and resource limits. `HOST_IP`, `RPC_PORT` and `BEACON_PORT` below come from
`config/host.env` (see [Host settings](#host-settings)).

| | |
|---|---|
| Chain ID / network ID | `19129` |
| Forks | Everything up to Fulu/Osaka (Fusaka) at genesis, mainnet BPO1/BPO2 blob params. Gloas off. |
| Slot time | 6 s (mainnet preset otherwise): epoch ≈ 3.2 min, finality ≈ 6–7 min |
| Validators | 64 × 32 ETH. Indices 0–59 `0x01`, 60–63 `0x02` (compounding). All withdraw to test account 0 |
| Deposit contract | `0x00000000219ab540356cBB839Cbe05303d7705Fa` (in genesis) |
| Execution RPC (HTTP + WS) | `http://HOST_IP:RPC_PORT`, `ws://HOST_IP:RPC_PORT`. Namespaces `eth,net,web3` only |
| Beacon REST API (read-only, except `POST /eth/v1/beacon/pool/voluntary_exits` up to 1 KB) | `http://HOST_IP:BEACON_PORT` |
| Same over TLS (self-signed, SPKI pin) | RPC `https://HOST_IP:TLS_RPC_PORT` (HTTP POST only), beacon `https://HOST_IP:TLS_BEACON_PORT` |
| Second gateway, TLS (same certificate and pin) | geth-nimbus RPC `https://HOST_IP:NIMBUS_TLS_RPC_PORT` (HTTP POST only, `eth,net,web3`), Nimbus beacon `https://HOST_IP:NIMBUS_TLS_BEACON_PORT` (same allowlist, `/nimbus/` denied). Both rate-limited (20 req/s per client, bursts of 100, then 429) |
| Consensus clients | Lighthouse (beacon + 2 VCs) and Nimbus (beacon + in-process validators 56–57), each with its own geth |

Versions and digests: [versions.md](versions.md). Design and plan:
`docs/superpowers/specs/2026-12-04-pos-devnet-design.md` and `docs/superpowers/plans/2026-12-04-pos-devnet.md`.

## Layout

```
compose.yaml          geth, beacon, vc, vc-offline, beacon-proxy, geth-nimbus, nimbus
                      (+ one-shot genesis, geth-init, geth-nimbus-init, nimbus-prep)
config/devnet.env     non-secret settings and pinned images
config/host.env.example  template for config/host.env (untracked): host address, ports, firewall ranges
config/values.env     genesis-generator overrides (chain ID, forks, slot time, validators)
config/mnemonics.yaml validator ranges and withdrawal credential types
config/geth-nimbus.toml static peer of the second geth (the first geth); untracked, written by
                      scripts/gen-geth-nimbus-config.sh from geth's node key
nginx/                beacon proxy (full allowlist in the config header) + TLS fronts,
                      and the second gateway (nimbus-gateway.conf)
nimbus/               nimbus-prep (direct peer, trusted root) and start scripts
host/                 DOCKER-USER firewall script + systemd unit
scripts/              up, down, status, logs, reset, seed, offline, move, interop checks (+ helpers)
chain-config/         the chain config the CointMU App pins (export-chain-config.sh)
contracts/            DevToken (ERC-20 CMUT) and DevNft (ERC-721 CMUNFT), with Foundry tests
```

## Host settings

Everything specific to the host's network lives in `config/host.env`, which git ignores. Create it
once on the host from the template, then fill in the real values:

```bash
cp /opt/cointmu-devnet/config/host.env.example /opt/cointmu-devnet/config/host.env
chmod 600 /opt/cointmu-devnet/config/host.env
```

| Key | Meaning |
|---|---|
| `HOST_IP` | LAN IPv4 address the published ports bind to |
| `RPC_PORT`, `BEACON_PORT` | Published ports for geth RPC and the beacon proxy |
| `NIMBUS_TLS_RPC_PORT`, `NIMBUS_TLS_BEACON_PORT` | Published TLS ports of the second gateway (geth-nimbus RPC, Nimbus beacon), firewalled like the other API ports |
| `RPC_VHOSTS` | geth `--http.vhosts`: the host address and `localhost` |
| `GATEWAY_IP` | LAN gateway, dropped by the firewall (see [Network exposure](#network-exposure)) |
| `ALLOWED_SOURCES` | IPv4 ranges (space separated) allowed to reach the published API ports |
| `P2P_ALLOWED_SOURCES` | IPv4 ranges (comma separated, no spaces) allowed to reach the geth and Nimbus P2P ports; also geth's `--netrestrict` |

Every script stops with an error when the file or one of these values is missing.

## Operations

The scripts run **on the host as root**, from `/opt/cointmu-devnet`. Deploy or update the code
from a checkout like this (the host needs no git credentials). The `config/host.env` and
`config/geth-nimbus.toml` excludes keep `--delete` from removing the host's settings and the
generated static peer:

```bash
rsync -a --delete --exclude contracts/out --exclude contracts/cache --exclude config/host.env \
  --exclude config/geth-nimbus.toml \
  -e 'ssh -p <ssh port>' devnet/ root@<devnet host>:/opt/cointmu-devnet/
```

| Command | What it does |
|---|---|
| `scripts/up.sh` | First run: creates secrets, genesis and keys. Then writes `config/geth-nimbus.toml`, applies the firewall and starts everything. |
| `scripts/gen-geth-nimbus-config.sh` | Writes `config/geth-nimbus.toml`: geth-nimbus's static peer, geth's enode derived from `geth-nodekey`. Run by `up.sh`; after running it by hand, recreate geth-nimbus. |
| `scripts/down.sh` | Stops the containers. All data is kept. |
| `scripts/status.sh` | Shows containers, chain ID/block, head slot/sync, justified/finalized epoch, validator status counts, NTP sync, volume sizes, free disk (warns < 5 GB) and memory. |
| `scripts/logs.sh [service…]` | Follows logs (`docker logs` json-file, 10 MB × 3 per container). |
| `scripts/reset.sh [--yes]` | Wipes the chain: removes only the volumes declared in `compose.yaml`, and moves the slashing-protection DBs (both VCs and Nimbus) to `backup/reset-<time>/` in the secrets dir. Then regenerates genesis with a new timestamp and starts again. Secrets are kept, so the addresses stay the same. |
| `scripts/seed.sh` | Test data: funds 8 test accounts with 100 ETH, sends 20 transfers, deploys CMUT and CMUNFT, mints and moves some. Addresses go to `/var/lib/cointmu-devnet/seed.json`. |
| `scripts/check-proxy.sh [beacon url] [spki pin] [rpc url]` | Run it from a LAN client. Without a beacon url it uses `HOST_IP:BEACON_PORT` from `config/host.env`. Checks that read-only beacon queries and small voluntary exits get through, that a larger exit body gets 413, and that every other write, block production and keymanager paths get 405. `test/test-proxy.sh` runs the same checks offline against a fake beacon node. With an `https://` URL and a pin (first line of `tls/pins.txt`), it also checks the pin, that TLS 1.1 is refused, and the RPC front. Exits 1 on any mismatch. |
| `scripts/move-validators.sh <index>…` | Moves validators from the Lighthouse vc to Nimbus. Stops the vc first, disables the keys there, exports their EIP-3076 history, and starts the vc again. Then it waits until the keys show **no liveness for the 2 epochs after the stop**, and only then imports keys and history into Nimbus and starts it. Rollback is by hand (script header). |
| `scripts/check-interop.sh [index…]` | Lighthouse vs Nimbus: Nimbus running and not exited 129, heads ≤ 1 slot apart, same finalized checkpoint, finality lag ≤ 3 epochs, the given validators (default 56 57) live, geth-nimbus ≤ 2 blocks behind geth, free disk (warns < 5 GB). |
| `scripts/export-chain-config.sh <dir>` | Writes config.yaml, genesis.ssz, genesis.json and empty boot files from the live genesis, and prints their sha256 and the app's chainParams. |
| `scripts/p2p-ids.sh` | Prints `BOOTNODE_ENODE` (geth's enode) and `BOOTNODE_ENR` (the ENRs of Nimbus and the Lighthouse beacon, comma separated), all checked to advertise `HOST_IP` and the published port, for the CointMU App's full mode. They name the host address: copy them only into the private devnet docs, the app's QA env file and its repository variables, never into a tracked file. |
| `scripts/doppelganger-test.sh` | **Do not run on this devnet** (maintainer decision, 2026-12-09). Starts keys on Nimbus that the vc still runs. In run 3, Nimbus did not detect the duplicate and proposed a block (see "Known behaviour"). |
| `scripts/offline.sh <minutes>` | Stops `vc-offline` (validators 58–59) for that long, so they miss attestations and proposals, then starts it again. To run it detached: `systemd-run --unit cointmu-devnet-offline --collect /opt/cointmu-devnet/scripts/offline.sh 10`. |

Containers use `restart: unless-stopped`, so the devnet comes back after a reboot. Nimbus is the
exception (restart `"no"`, so a doppelganger exit 129 is never restarted by Docker):
`host/nimbus-boot.sh`, run once per boot by `cointmu-devnet-nimbus.service`, starts it again
unless its last exit was 129 or `nimbus.hold` exists in the secrets dir (create it before stopping
Nimbus on purpose, delete it to let boots start it again).

`host/devnet-alert.sh` runs every 5 minutes from cron. It alerts once when the head stops moving
or geth stops answering, when a devnet container has exited (one-shot init/prep containers
excepted; `offline.sh` runs trigger it too), and when geth-nimbus falls more than 64 blocks behind
geth (it is the peer a rewound geth refills from). Alerts go to syslog (`journalctl -t
cointmu-devnet-alert`) and, if `alert-webhook-url` exists in the secrets dir, as a JSON POST
`{"content": "..."}` (Discord-compatible). It sends again when the condition clears.

```bash
install -m 644 host/cointmu-devnet-nimbus.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable cointmu-devnet-nimbus
install -m 644 host/cointmu-devnet-alert.cron /etc/cron.d/cointmu-devnet-alert
```

## Secrets (host only, never in git)

`/opt/cointmu-devnet-secrets/` is root-owned, with mode 0700 on directories and 0600 on files:

| File | Content |
|---|---|
| `mnemonic.txt` | Dev-only mnemonic for validators 0–63. Its account 0 is the premine faucet. Never related to chain 1912. |
| `test-mnemonic.txt` | Test wallet accounts 0–7, used by `seed.sh`. Account 0 is also the fee recipient and withdrawal address. |
| `jwt.hex` | Engine API secret (geth ↔ beacon) |
| `geth-nodekey` | geth's P2P node key (`--nodekey`). `reset.sh` keeps it, so geth's enode (`BOOTNODE_ENODE`, geth-nimbus's static peer) never changes. On first creation it is taken over from an existing `geth-data` volume. |
| `keys/vc/`, `keys/vc-offline/` | Lighthouse keystores and passwords (62 + 2, disjoint). Moved keys stay here, with `enabled: false`. |
| `keys/nimbus/` | Nimbus keystores, passwords and slashing DB (owned by `NIMBUS_UID`). `init-keys.sh` refuses a key enabled in both the vc and here. |
| `nimbus-net/` | Nimbus's P2P network key (`network_key.json`, owned by `NIMBUS_UID`), written by Nimbus on its first start. `reset.sh` keeps it, so the peer ID and ENR (`BOOTNODE_ENR`) never change. `dc()` in `scripts/lib.sh` reads the peer ID from the clear `pubkey` field for the beacon's `--trusted-peers`. Locked with Nimbus's built-in insecure password (`--insecure-netkey-password`, the only non-interactive option): only the file permissions protect it. |
| `lighthouse-net/` | The Lighthouse beacon's network dir (`--network-dir`): its P2P key `key`, plus `enr.dat` and `metadata`, which Lighthouse writes. `init-secrets.sh` takes the key over from an existing `beacon-data` volume (no volume: Lighthouse writes a new key on its first start), and `reset.sh` keeps it, so the peer ID and ENR (in `BOOTNODE_ENR`) never change. |
| `jwt-nimbus.hex`, `keymanager-token` | Engine API secret (geth-nimbus ↔ nimbus) and the Nimbus keymanager token |
| `tls/` | `key.pem`, `spare-key.pem`, `cert.pem` and `pins.txt` (SPKI pins of both keys) for the TLS fronts |
| `moves/<time>/` | Per move: the vc definitions before the move and the exported interchange |
| `backup/reset-<time>/` | Per reset: the slashing-protection DBs of the previous chain |
| `nimbus.hold` | Optional, empty: keeps `nimbus-boot.sh` from starting Nimbus after a boot |
| `alert-webhook-url` | Optional: the webhook URL `devnet-alert.sh` posts to |
| `genesis-gen.log` | Generator output. It contains the mnemonic, because the generator runs with `set -x`. |

To import a test account into a wallet, read it on the host:
`cast wallet private-key --mnemonic /opt/cointmu-devnet-secrets/test-mnemonic.txt --mnemonic-index N`
(run it inside the Foundry image). Never paste keys into chat or commit them.

## Network exposure

- Published, IPv4 only: `HOST_IP:RPC_PORT` (geth), `HOST_IP:BEACON_PORT` (beacon proxy), the TLS
  fronts `TLS_RPC_PORT`/`TLS_BEACON_PORT` and the second gateway's
  `NIMBUS_TLS_RPC_PORT`/`NIMBUS_TLS_BEACON_PORT` (all on the beacon proxy), and the P2P ports `GETH_P2P_PORT` (geth),
  `NIMBUS_P2P_PORT` (Nimbus) and `LIGHTHOUSE_P2P_PORT` (Lighthouse beacon, QUIC off), TCP and UDP,
  for outside full nodes (the CointMU App's full mode).
  The Engine API (8551), the beacons' own 5052, the Nimbus keymanager (5053) and the validator
  client API are not published. The Lighthouse validator clients run without `--http`.
- geth runs with discovery on and no bootnodes, so outside full nodes can use it as their bootnode.
  Its enode advertises `HOST_IP` (`--nat=extip`), and `--netrestrict` limits its peers to the
  `engine` network and `P2P_ALLOWED_SOURCES`. geth-nimbus keeps `--nodiscover` and peers only with
  geth (static peer). Nimbus peers with the Lighthouse beacon (`--direct-peer`). Both beacons run
  discv5 with an ENR advertising `HOST_IP` and peer with outside full nodes; neither has a boot ENR,
  so outside nodes get both ENRs (`BOOTNODE_ENR`). An outside Nimbus needs the Lighthouse peer to
  range-sync: Lighthouse custodies every data column since genesis, while the devnet Nimbus
  custodies 8 groups only from the slot its validators joined (its `earliest_available_slot`), and
  an outside Nimbus drops a peer that cannot serve the column sidecars it asks for.
  geth-nimbus sits only on the `engine` network, which is `internal` (no route out); geth and both
  beacons also sit on `edge`, which carries the published ports.
- Docker-published ports **skip ufw**, so the LAN limit lives in `DOCKER-USER` (`host/devnet-fw.sh`).
  New TCP connections to the four API ports jump to chain `CMU-DEVNET`, and new TCP and UDP
  traffic to the three P2P ports jumps to chain `CMU-DEVNET-P2P`. Each chain:
  1. drops source `GATEWAY_IP` (see below),
  2. allows its ranges (`ALLOWED_SOURCES`, or `P2P_ALLOWED_SOURCES` for P2P),
  3. drops everything else.

  `cointmu-devnet-fw.service` re-applies the rules at boot and whenever Docker restarts.
  `host/devnet-fw.sh check` verifies them. The rules touch nothing else: the ports of other
  services on the host and ufw are unchanged.

A port forward on the gateway that masquerades as the gateway is dropped by rule 1. A forward that
keeps the original public source IP is not, so make sure the gateway has no port forward to
`HOST_IP:RPC_PORT`, `HOST_IP:BEACON_PORT` or the P2P ports.

## Resource limits

| Service | Memory | CPU |
|---|---|---|
| geth | 1 GB | 1.0 |
| beacon | 2 GB | 1.0 |
| vc | 512 MB | 0.5 |
| vc-offline | 256 MB | 0.5 |
| beacon-proxy | 64 MB | 0.25 |
| geth-nimbus | 768 MB | 0.5 |
| nimbus | 1536 MB | 1.0 |

The total cap is ≈ 6.06 GiB and 4.75 CPU. Leave headroom for anything else that runs on the host.

The Lighthouse VCs write no file logs (`--logfile-max-number=0`) and the beacon's file logs are
bounded, so the beacon volume grows only with the chain (≈ 26 MiB/day measured on 2026-12-09).

## Known behaviour

- **Missed slots at boot.** For about the first 2 minutes after a fresh genesis, Lighthouse
  reports `Sync state: Stalled` (it has no peers), so the first slots are empty. After that,
  every slot gets a block.
- **Peer warnings.** `NoPeersSubscribedToTopic` / `Low peer count` warnings are expected on an
  isolated single node.
- **Foundry tip.** Foundry's `cast send` defaults to a 1 wei tip, which is below geth's minimum
  tip (`--miner.gasprice`, 1 mwei), so such transactions stay pending. Pass
  `--priority-gas-price 10000000` or more. Wallets that use `eth_gasPrice` or
  `eth_maxPriorityFeePerGas` are not affected.
- **Nimbus doppelganger detection is best-effort here.** Nimbus 26.11.2 sends sync committee
  messages and contributions during detection (not slashable). In run 3 of the test (2026-12-09)
  it did not see the duplicate Lighthouse VC, and after its detection window it proposed the block
  for slot 71183 as validator 56. The Lighthouse beacon refused the vc's second block
  (`Slashable`), so nothing was slashed, but that was luck. Likely cause (unverified): with only
  two consensus nodes, the duplicate's attestations never reached Nimbus's subnets. Never run a
  key in two places; `move-validators.sh` stops the vc and checks liveness first.
- **Graft warnings.** Nimbus logs "direct peer attempted to graft us"; this is harmless.
- **No Lighthouse light-client bootstrap for sync committee period 1.** At genesis the current and
  next sync committees are equal, and Lighthouse 8.3.3 skips storing a committee equal to the
  last one it wrote, so it never stores period 1 (epochs 256-511, about 13.6 h to 27.3 h after
  genesis). A bootstrap for a root in that period gets 404 `Sync committee for period 1 not found`
  for the life of the chain; Nimbus (the second gateway) serves it. Later periods are stored.

## Not here yet (next steps)

- A staking pool / liquid-staking contract, and a deposit-flow UI against the genesis deposit
  contract.
- An explorer indexer and a faucet UI.
- Network entries for chain 19129 in MobileApp and the extension.
