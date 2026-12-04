# CointMU PoS devnet

A throwaway proof-of-stake chain for **UI and app testing only, not production**. It has no link
to chain 1912. It runs on `10.64.24.151`, next to Penpot, as its own compose project
(`cointmu-devnet`) with its own networks, volumes and resource limits.

| | |
|---|---|
| Chain ID / network ID | `19129` |
| Forks | Everything up to Fulu/Osaka (Fusaka) at genesis, mainnet BPO1/BPO2 blob params. Gloas off. |
| Slot time | 6 s (mainnet preset otherwise): epoch ≈ 3.2 min, finality ≈ 6–7 min |
| Validators | 64 × 32 ETH. Indices 0–59 `0x01`, 60–63 `0x02` (compounding). All withdraw to test account 0 |
| Deposit contract | `0x00000000219ab540356cBB839Cbe05303d7705Fa` (in genesis) |
| Execution RPC (HTTP + WS) | `http://10.64.24.151:8586`, `ws://10.64.24.151:8586`. Namespaces `eth,net,web3` only |
| Beacon REST API (read-only) | `http://10.64.24.151:8587` |

Versions and digests: [versions.md](versions.md). Design and plan:
`docs/superpowers/specs/2026-12-04-pos-devnet-design.md` and `docs/superpowers/plans/2026-12-04-pos-devnet.md`.

## Layout

```
compose.yaml          geth, beacon, vc, vc-offline, beacon-proxy (+ one-shot genesis, geth-init)
config/devnet.env     non-secret settings and pinned images
config/values.env     genesis-generator overrides (chain ID, forks, slot time, validators)
config/mnemonics.yaml validator ranges and withdrawal credential types
nginx/                read-only beacon proxy (full allowlist in the config header)
host/                 DOCKER-USER firewall script + systemd unit
scripts/              up, down, status, logs, reset, seed, offline (+ helpers)
contracts/            DevToken (ERC-20 CMUT) and DevNft (ERC-721 CMUNFT), with Foundry tests
```

## Operations

The scripts run **on the host as root**, from `/opt/cointmu-devnet`. Deploy or update the code
from a checkout like this (the host needs no git credentials):

```bash
rsync -a --delete --exclude contracts/out --exclude contracts/cache \
  -e 'ssh -p 1912' devnet/ root@10.64.24.151:/opt/cointmu-devnet/
```

| Command | What it does |
|---|---|
| `scripts/up.sh` | First run: creates secrets, genesis and keys. Then applies the firewall and starts everything. |
| `scripts/down.sh` | Stops the containers. All data is kept. |
| `scripts/status.sh` | Shows containers, chain ID/block, head slot/sync, justified/finalized epoch, validator status counts, NTP sync, volume sizes, free disk (warns < 5 GB) and memory. |
| `scripts/logs.sh [service…]` | Follows logs (`docker logs` json-file, 10 MB × 3 per container). |
| `scripts/reset.sh [--yes]` | Wipes the chain: removes only the volumes declared in `compose.yaml` and the slashing-protection DBs. Then regenerates genesis with a new timestamp and starts again. Secrets are kept, so the addresses stay the same. |
| `scripts/seed.sh` | Test data: funds 8 test accounts with 100 ETH, sends 20 transfers, deploys CMUT and CMUNFT, mints and moves some. Addresses go to `/var/lib/cointmu-devnet/seed.json`. |
| `scripts/check-proxy.sh [url]` | Run it from a LAN client. Checks that read-only beacon queries get through, and that writes, block production and keymanager paths get 405. Exits 1 on any mismatch. |
| `scripts/offline.sh <minutes>` | Stops `vc-offline` (validators 58–59) for that long, so they miss attestations and proposals, then starts it again. To run it detached: `systemd-run --unit cointmu-devnet-offline --collect /opt/cointmu-devnet/scripts/offline.sh 10`. |

Containers use `restart: unless-stopped`, so the devnet comes back after a reboot.

## Secrets (host only, never in git)

`/opt/cointmu-devnet-secrets/` is root-owned, with mode 0700 on directories and 0600 on files:

| File | Content |
|---|---|
| `mnemonic.txt` | Dev-only mnemonic for validators 0–63. Its account 0 is the premine faucet. Never related to chain 1912. |
| `test-mnemonic.txt` | Test wallet accounts 0–7, used by `seed.sh`. Account 0 is also the fee recipient and withdrawal address. |
| `jwt.hex` | Engine API secret (geth ↔ beacon) |
| `keys/vc/`, `keys/vc-offline/` | Lighthouse keystores and passwords (62 + 2, disjoint) |
| `genesis-gen.log` | Generator output. It contains the mnemonic, because the generator runs with `set -x`. |

To import a test account into a wallet, read it on the host:
`cast wallet private-key --mnemonic /opt/cointmu-devnet-secrets/test-mnemonic.txt --mnemonic-index N`
(run it inside the Foundry image). Never paste keys into chat or commit them.

## Network exposure

- Only `10.64.24.151:8586` (geth) and `10.64.24.151:8587` (beacon proxy) are published, IPv4 only.
  The Engine API (8551), the beacon's own 5052, P2P ports and the validator client API are not
  published. The validator clients run without `--http`.
- geth runs with `--nodiscover --maxpeers 0` and no bootnodes. The beacon node has no boot ENR and
  sits only on the `engine` network, which is `internal` (no route out).
- Docker-published ports **skip ufw**, so the LAN limit lives in `DOCKER-USER` (`host/devnet-fw.sh`).
  New connections to 8586/8587 jump to chain `CMU-DEVNET`, which:
  1. drops source `10.64.24.1` (the gateway; see below),
  2. allows `10.64.0.0/16` and `10.69.0.0/16`,
  3. drops everything else.

  `cointmu-devnet-fw.service` re-applies the rules at boot and whenever Docker restarts.
  `host/devnet-fw.sh check` verifies them. The rules touch nothing else: Penpot's ports, ufw and
  1912 are unchanged.

> **Rizki: please confirm on the gateway (10.64.24.1) that no port forward / NAT exists from
> outside to 10.64.24.151:8586 or :8587.** A forward that masquerades as the gateway is dropped by
> rule 1, but one that keeps the original public source IP is the only thing that would decide
> reachability. I could not check this: the gateway is out of scope for this work.

ZeroTier clients reach the devnet as `10.64.24.110` (the ZT gateway's masquerade), which is
allowed.

## Resource limits

| Service | Memory | CPU |
|---|---|---|
| geth | 2 GB | 1.0 |
| beacon | 3 GB | 1.0 |
| vc | 512 MB | 0.5 |
| vc-offline | 512 MB | 0.5 |
| beacon-proxy | 64 MB | 0.25 |

The total cap is ≈ 6.1 GB and 3.25 CPU. The worst case with Penpot's observed peak (6.8 GB) is
≈ 12.9 GB of the host's 16 GB.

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

## Not here yet (next steps)

- A staking pool / liquid-staking contract, and a deposit-flow UI against the genesis deposit
  contract.
- An explorer indexer and a faucet UI.
- Network entries for chain 19129 in CointMU-App, MobileApp and the extension.
- A second consensus client or node, to test peer and sync UI.
