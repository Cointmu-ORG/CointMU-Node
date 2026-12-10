# CointMU PoS devnet — design

Date: 2026-12-04. Status: approved by the maintainers on 2026-12-04, with the additions listed under
"Additions on approval".

## Intent

A throwaway proof-of-stake chain for UI and app testing. It is **not** production and has no link
to chain 1912. The CointMU App, MobileApp and extension get real data for three areas:

- wallet: balances, transfers, ERC-20 and NFT
- explorer: blocks every slot, transactions, logs
- staking: validator status, balances, rewards, epochs, finality, offline/missed attestations

## Goals

- A full PoS stack (execution + beacon + validator client) on `HOST_IP`, in its own compose
  project, reachable from the LAN only.
- Reproducible from files in `CointMU-Node/devnet/`. Secrets live on the host, never in the repo.
- One-command operations: up, down, status, logs, reset, seed, offline.

## Non-goals

- Multi-client diversity, MEV/builders, a block explorer indexer, a faucet UI.
- A staking pool contract.
- Pointing the apps at this chain. That is app config work for later.

## Anti-goals: failure even if the chain runs

- Other services on the host slow down, or their containers, networks, volumes, ports or config
  change.
- The devnet peers with, or is reachable as, chain 1912 or any public network.
- A mnemonic or private key lands in git, or the keys are reused anywhere outside this devnet.
- RPC or beacon ports reachable from outside the `ALLOWED_SOURCES` ranges, or the Engine API
  reachable from the host.
- The admin/debug/personal/miner/txpool RPC namespaces, or the validator keymanager API, exposed.

## Constraints (found 2026-12-04)

- Host: a shared Linux container that also runs other services. Ubuntu 24.04, 4 vCPU, 16 GB RAM
  (11.6 GB available),
  2 GB swap, 21 GB free disk, Docker 29.1.3, Compose 2.40.3.
- The other services use about 4.6 GB RAM. They once peaked at 6.8 GB.
- The devnet ports 8586 and 8587 are free.
- ufw is on with default deny inbound. **Docker-published ports skip ufw** (another service's port is open without a ufw rule).
- NAT: there is no NAT rule on the host besides Docker's. All ssh sources in the last 7 days were
  private LAN addresses. The gateway is out of scope, so a port forward
  there cannot be ruled out.
- Only this host may be accessed. No other server is touched.
- DNS: the LAN resolver. Docker Hub and ghcr.io are reachable.

## Approaches

| Choice | Picked | Rejected, and why |
|---|---|---|
| Genesis tool | ethpandaops `ethereum-genesis-generator` (one-shot container, `values.env` in repo) | Kurtosis `ethereum-package`: needs the Kurtosis engine and manages its own containers and networks, which breaks "own compose project" and is heavier on a shared host |
| Consensus client | Lighthouse (one image for beacon and validator client; low RAM; `--supernode` for Fulu with one node) | Teku: a second JVM next to another service's JVM on the host. Prysm and Nimbus: viable, but Lighthouse has the simplest single-node story |
| Repo | `devnet/` in `Cointmu-ORG/CointMU-Node` (maintainers' pick) | New repo; `devnet/` in CointMU-App |
| LAN limit | Bind to `HOST_IP` + DOCKER-USER rules (maintainers' pick) | Bind only (same exposure as the host's other published ports) |
| Base branch | Push the existing node-kit commit `497ac68` as `main`, then PR `feat/pos-devnet` (maintainers' pick) | Push as `master`; the maintainers push the base |

## Decided

**Versions** (latest stable on 2026-12-04; pinned by tag **and** digest; no `latest`, no auto-update):

- `ethereum/client-go:v1.17.11`
- `sigp/lighthouse:v8.3.3`
- `ethpandaops/ethereum-genesis-generator:v6.2.11`

The builder resolves the digests and records them in `devnet/versions.md` and the compose file.

**Chain**

- Chain ID / network ID `19129`.
- All forks from genesis, up to **Fulu/Osaka** (Fusaka, the latest mainnet fork). BPO1 (15/10)
  and BPO2 (21/14) blob params from epoch 0, as on mainnet. Gloas/Amsterdam stays off: it is not
  live on mainnet.
- Mainnet preset with `SLOT_DURATION_MS=6000`. 6s slots make an epoch about 3.2 minutes and
  finality about 6–7 minutes (instead of about 13 minutes), and a reset is usable sooner.
  Everything else stays mainnet-like.
- 64 validators at 32 ETH. The deposit contract is in genesis at the generator default
  `0x00000000219ab540356cBB839Cbe05303d7705Fa`; the Prague system contracts come with it.

**Isolation**

- geth runs `--nodiscover --maxpeers 0` with no bootnodes. Lighthouse runs with discovery off, no
  boot ENR and no static peers. P2P ports are never published.
- Two Docker networks:
  - `engine`: `internal: true`. Carries geth↔beacon traffic (Engine API on 8551 + JWT) and
    validator client↔beacon traffic.
  - `edge`: carries only the published ports.
  - Both get explicit subnets that do not overlap Docker's default bridge, other compose networks on the host, or the LAN.

**Ports and APIs**

- `HOST_IP:RPC_PORT`: geth HTTP and WS on the same port. `eth,net,web3` only.
  `http.vhosts`, `http.corsdomain` and `ws.origins` are explicit lists kept in
  `devnet/config/devnet.env`. Default: the host IP and `http://localhost:5173`.
- `HOST_IP:BEACON_PORT`: nginx in front of the beacon REST API. It allows `GET`/`HEAD` (including the
  SSE stream `/eth/v1/events`). It allows `POST` only on the two read endpoints
  `/eth/v1/beacon/states/{id}/validators` and `/eth/v1/beacon/states/{id}/validator_balances`.
  Everything else returns 405.
- The validator client HTTP API and keymanager API are disabled or unpublished. The beacon's own
  port 5052 is not published.
- Firewall: rules in the `DOCKER-USER` chain (IPv4) match `--ctorigdst HOST_IP` and
  `--ctorigdstport 8586|8587`. They ACCEPT from the `ALLOWED_SOURCES` ranges and DROP the
  rest.
  - The rules are applied idempotently by `devnet/host/devnet-fw.sh`.
  - A systemd oneshot `cointmu-devnet-fw.service` (After/BindsTo `docker.service`) re-applies them
    after reboot.
  - No ufw change, and no rule touches the ports of other services or ssh.
  - IPv6 is not published.

**Keys and secrets** (host only, `/opt/cointmu-devnet-secrets/`, dir 0700, files 0600, owned by
root):

- `mnemonic.txt`: a new dev-only mnemonic used for EL premine and CL validators. Never related to
  1912.
- `test-mnemonic.txt`: test wallet accounts for the seed script.
- `jwt.hex`, and validator keystores and passwords made from `mnemonic.txt` (indices 0–63).
- Withdrawal credentials: 0–59 `0x01` and 60–63 `0x02`, all pointing to test account 0
  (see addition 5).

**Services** (compose project `cointmu-devnet`, `restart: unless-stopped`, json-file logs with
10 MB × 3):

| Service | Mem limit | CPU limit |
|---|---|---|
| geth | 2 GB | 1.0 |
| beacon (`--supernode`) | 3 GB | 1.0 |
| vc (keys 0–57, 60–63) | 512 MB | 0.5 |
| vc-offline (keys 58–59) | 512 MB | 0.5 |
| beacon-proxy (nginx) | 64 MB | 0.25 |

Total cap: about 6.1 GB and 3.25 CPU. The CPU limits are ceilings, not reservations.

- `genesis` runs once per reset and is not long-running.
- Named volumes hold chain data and persist until `reset`.

**Operations** (`devnet/scripts/`, bash `set -euo pipefail`, run on the host from
`/opt/cointmu-devnet`, which is synced from the repo with rsync; no git credentials on the host):

- `up`, `down`, `status`, `logs`.
- `reset`: down, then remove **only** `cointmu-devnet` volumes, then regenerate genesis with a
  new timestamp, then init geth, then up.
- `seed`: fund 8 test addresses from premine account 0, send about 20 transfers between them, then
  deploy 1 ERC-20 (`CMUT`) and 1 ERC-721 (`CMUNFT`), then mint and transfer a few of each.
  - Contracts are minimal hand-written Solidity in `devnet/contracts/`, with Foundry tests.
  - They run in a pinned Foundry image.
- `offline <minutes>`: stop `vc-offline` for that long, so 2 validators show missed attestations,
  then start it again.

**Proof to report:** versions and digests, chain ID, URLs, and resource use against what is left for the other services on the host. Then:

- `eth_chainId`, and `eth_blockNumber` rising every slot.
- `/eth/v1/node/syncing`.
- 64 active validators in `/eth/v1/beacon/states/head/validators`.
- The finalized checkpoint rising.
- A test address balance.
- The firewall rules from a LAN vs non-allowed view (`iptables -L DOCKER-USER -v` counters).

## Additions on approval (2026-12-04)

1. **Firewall.** Before the ACCEPT rules, `DOCKER-USER` gets a DROP for source `GATEWAY_IP` (the
   gateway) on 8586/8587. A gateway port forward with masquerade would otherwise arrive as an
   allowed LAN source. The README tells the maintainers to confirm that the gateway has no forward to
   8586/8587.
2. **Time.** The host reports `System clock synchronized: yes` with `NTP service: inactive`. That is expected in a container: the clock is the hypervisor host's kernel clock. `status` prints
   `NTPSynchronized` and warns when it is `no`.
3. **Disk.** `status` prints the size of each `cointmu-devnet` volume and the free disk, and warns
   when free disk is below 5 GB.
4. **RAM.** The report computes the worst case: other services' peak 6.8 GB + devnet caps 6.1 GB, against
   16 GB.
5. **Withdrawal credentials.** These replace the `0x01` line under "Keys and secrets". All point to
   test account 0, and are set at genesis through the generator's `mnemonics.yaml` ranges:
   - indices 0–59: `0x01` (rewards skimmed)
   - indices 60–63: `0x02` (compounding, balance grows above 32 ETH)
   - The offline pair is **58–59** (0x01), not 62–63, so "offline" and "compounding" are tested
     separately. `vc` holds 0–57 and 60–63; `vc-offline` holds 58–59.
6. The `hello-world` image from the egress test was removed (2026-12-04).

## Changes found while building

- **Beacon proxy allowlist.** Beyond `validators` and `validator_balances`, it also allows these
  POSTs, which read and never change state: `validator_identities`, `rewards/attestations/{epoch}`,
  `rewards/sync_committee/{block}`, `validator/liveness/{epoch}` and
  `validator/duties/{attester,sync}/{epoch}`. Without them the staking UI cannot see missed
  attestations or rewards.
  - Under `/eth/v*/validator/*`, only duties and liveness are open, for every method. This blocks
    `GET /eth/v3/validator/blocks/{slot}`, which would make the node build a block.
  - The keymanager paths (`keystores`, `remotekeys`) return 405 for every method.
  - Raw paths with `%`, dot segments or `//` return 400. Without that, the check (on the
    normalised `$uri`) and the path Lighthouse receives (the raw request line) could differ.
  - `scripts/check-proxy.sh` is the regression check for all of the above.
- **Seed tip.** Foundry defaults to a 1 wei tip, which is below geth's `--miner.gasprice`
  (1 mwei), so the seed sends with a 0.01 gwei tip. geth keeps its mainnet default.
- **Keystores.** Made with Lighthouse `account validator recover` from the pinned image, so
  `eth2-val-tools` is not needed. Mnemonics are generated with `cast wallet new-mnemonic`.

## Left to the builder (my calls; flag if wrong)

- Keystore tool: `ethpandaops/eth2-val-tools` (pinned) vs Lighthouse `validator-manager`.
  Pick whichever builds the 0–57+60–63 / 58–59 split keystores from a mnemonic without the mnemonic
  touching the repo.
- Exact Lighthouse single-node flags for v8.3.3: no peers, supernode, sync-stalled handling.
  Verify against `--help` of the pinned image.
- Docker subnets, nginx config details, genesis gas limit (60M, mainnet-like).
- Docs: `devnet/README.md` in English. The existing root README stays as is, plus one line linking
  to `devnet/`.

## Not in this work (next steps to report)

- A staking pool / liquid staking contract. A deposit-flow UI against the genesis deposit contract.
- An explorer indexer and a faucet. App/Mobile/extension network entries for chain 19129.
- A second consensus client, and a multi-node topology to test peers and sync UI.
