# CointMU PoS devnet Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A single-host PoS devnet (geth + Lighthouse BN + 2 VCs) on HOST_IP, chain 19129,
LAN-only, reproducible from `devnet/`.

**Architecture:** One compose project `cointmu-devnet` with two networks (`engine` internal, `edge`
for published ports). A one-shot genesis container renders EL and CL genesis from `devnet/config`
plus host secrets. Bash scripts on the host drive the lifecycle. Firewall rules sit in DOCKER-USER
and are re-applied by a systemd oneshot.

**Tech Stack:** Docker Compose, geth v1.17.11, Lighthouse v8.3.3, ethereum-genesis-generator
v6.2.11, eth2-val-tools (keystores and mnemonic), nginx (beacon read-only proxy), Foundry
(contracts, seed), bash.

**Spec:** `docs/superpowers/specs/2026-12-04-pos-devnet-design.md`

## Global Constraints

- Only the devnet host is accessed. Other services on that host (their containers, networks,
  volumes, ports and files) are never touched.
- Chain ID / network ID `19129`. Forks up to Fulu at epoch 0, BPO1 15/10 and BPO2 21/14 at epoch
  0, Gloas off. `SLOT_DURATION_MS=6000`, mainnet preset, 64 validators.
- Withdrawal credentials: 0–59 `0x01`, 60–63 `0x02`, all to test account 0. `vc` holds 0–57 and
  60–63; `vc-offline` holds 58–59.
- Images pinned `name:tag@sha256:…`. No `latest`.
- Published only `HOST_IP:RPC_PORT` (geth HTTP+WS, `eth,net,web3`) and `HOST_IP:BEACON_PORT`
  (nginx → beacon). Engine API 8551 only on `engine`.
- DOCKER-USER order: DROP src `GATEWAY_IP`, then ACCEPT the `ALLOWED_SOURCES` ranges, then
  DROP. Matched with `--ctorigdst HOST_IP --ctorigdstport 8586|8587`.
- Limits: geth 2g/1.0, beacon 3g/1.0, vc 512m/0.5, vc-offline 512m/0.5, beacon-proxy 64m/0.25.
  `restart: unless-stopped`, json-file 10m×3.
- Secrets in `/opt/cointmu-devnet-secrets` (0700 dir / 0600 files, root). Repo code at
  `/opt/cointmu-devnet` (rsync). No secrets in git.
- All docs and comments in English. Commits are Conventional Commits with the Claude co-author
  trailer, and are made on `feat/pos-devnet`.

## Review Focus

1. **`reset` deleting anything other than `cointmu-devnet_*` volumes.**
   Test: `reset` lists the volumes it will remove, using the `com.docker.compose.project=cointmu-devnet` label filter, and the other services' volumes are still present afterwards (Task 6).
2. **Rules missing after reboot or Docker restart, so 8586/8587 open to any routed source.**
   Test: restart docker, then `iptables -C` for every rule succeeds (Task 4).
3. **Beacon proxy letting a state-changing POST through.**
   Test: `POST /eth/v1/beacon/pool/attestations` returns 405 and `POST .../validators` returns 200 (Task 3).
4. **The validator client running before genesis files and keystores exist, or with a duplicate key across `vc` and `vc-offline` (slashing).**
   Test: the keystore pubkey sets of the two VCs are disjoint, and the counts are 62 + 2 (Task 2).
5. **The `status` script failing silently when a container is down.**
   Test: `status` with `vc-offline` stopped prints it as not running, and exits 0 with a warning (Task 6).

---

### Task 1: Repo base and branch

**Files:** none new (remote setup), `.gitignore` (modify if needed).

- [ ] Secret scan of `497ac68`. Run `git show --stat 497ac68`, and grep the tracked files for
  `PRIVATE|BEGIN .*KEY|[0-9a-f]{64}|mnemonic`. Expected: only public enodes and genesis hashes.
- [ ] `git branch -m master main`, `git remote add origin git@github.com:Cointmu-ORG/CointMU-Node.git`, `git push -u origin main`.
- [ ] `git switch -c feat/pos-devnet`. Commit the spec and this plan
  (`docs: add pos devnet design and plan`).

### Task 2: Genesis config and host secrets

**Files:** create `devnet/config/values.env`, `devnet/config/mnemonics.yaml.tmpl`,
`devnet/config/devnet.env`, `devnet/scripts/init-secrets.sh`, `devnet/scripts/gen-genesis.sh`,
`devnet/versions.md`.

**Interfaces:**
- Produces:
  - `init-secrets.sh`: idempotent; never overwrites existing files. Creates
    `$SECRETS/{mnemonic.txt,test-mnemonic.txt,jwt.hex}`, `$SECRETS/keys/vc/`,
    `$SECRETS/keys/vc-offline/` (Lighthouse `validators/` + `secrets/` layout).
  - `gen-genesis.sh`: runs the generator into the named volume `genesis`, which holds
    `el/genesis.json` and `cl/{config.yaml,genesis.ssz,deposit_contract_block.txt}`.
- `devnet.env` keys: `CHAIN_ID=19129`, `RPC_CORS=http://localhost:5173`,
  `SECRETS_DIR=/opt/cointmu-devnet-secrets`. The host-specific keys (`HOST_IP`, `RPC_PORT`,
  `BEACON_PORT`, `RPC_VHOSTS`) later moved to the untracked `config/host.env`.

- [ ] Resolve digests for all images and write `versions.md`.
- [ ] `values.env`: the constraints above, plus `EL_PREMINE_COUNT=1`,
  `GENESIS_GASLIMIT=60000000`, `GENESIS_DELAY=60`. The mnemonic is injected from the secrets
  file at run time.
- [ ] `mnemonics.yaml.tmpl`: two ranges, `start:0 count:60 wd_prefix:0x01` and
  `start:60 count:4 wd_prefix:0x02`, both `wd_address: ${WITHDRAWAL_ADDRESS}`.
- [ ] Run on the host. Check:
  - the CL config has `SLOT_DURATION_MS: 6000` (or `SECONDS_PER_SLOT: 6`), `FULU_FORK_EPOCH: 0`
    and `DEPOSIT_CHAIN_ID: 19129`
  - `jq .config.chainId el/genesis.json` gives 19129
  - keystore counts are 62 and 2, with disjoint pubkeys
  - `stat -c %a` gives 700 for the dirs and 600 for the files

### Task 3: Compose stack and beacon proxy

**Files:** create `devnet/compose.yaml` and `devnet/nginx/beacon-proxy.conf`.

- [ ] Services and flags:
  - geth: `--networkid 19129 --nodiscover --maxpeers 0 --http --http.addr 0.0.0.0 --http.port 8586 --http.api eth,net,web3 --http.vhosts $RPC_VHOSTS --http.corsdomain $RPC_CORS --ws --ws.addr 0.0.0.0 --ws.port 8586 --ws.api eth,net,web3 --ws.origins $RPC_CORS --authrpc.addr 0.0.0.0 --authrpc.vhosts geth --authrpc.jwtsecret /secrets/jwt.hex --syncmode full`.
  - geth init runs as a one-shot `geth-init` service that only runs when the datadir is empty.
  - beacon: `--testnet-dir`, `--execution-endpoint http://geth:8551`, JWT, `--supernode`,
    `--disable-discovery` (or the v8 equivalent), `--target-peers 0`, `--http`,
    `--http-address 0.0.0.0`.
  - VCs: `--beacon-nodes http://beacon:5052`, `--suggested-fee-recipient <acct0>`,
    `--init-slashing-protection`, no `--http`.
- [ ] Beacon proxy: allow GET/HEAD; POST only on regex
  `^/eth/v1/beacon/states/[^/]+/(validators|validator_balances)$`; everything else 405.
  `proxy_buffering off` for `/eth/v1/events`.
- [ ] Test (Review Focus 3): `curl -X POST /eth/v1/beacon/pool/attestations` gives 405, and
  POST validators with `[]` gives 200.

### Task 4: Firewall

**Files:** create `devnet/host/devnet-fw.sh` (`apply|remove|check`) and
`devnet/host/cointmu-devnet-fw.service`.

- [ ] The script inserts the rules in the order from Global Constraints, idempotently (`-C`
  before `-I`). It is IPv4 only.
- [ ] Install the unit (`After=docker.service`, `PartOf=docker.service`,
  `WantedBy=multi-user.target`). Run `systemctl restart docker`?
  **No.** A Docker restart would restart the other services on the host. Instead, test with `remove` + `systemctl start
  cointmu-devnet-fw` + `check`.
- [ ] Deny-path test: a throwaway container on a temporary network curls `HOST_IP:RPC_PORT`.
  Expected: it times out, and the DOCKER-USER DROP counter goes up. Allow-path test: a client in an allowed range gets 200.

### Task 5: Contracts and seed

**Files:** create `devnet/contracts/{foundry.toml,src/DevToken.sol,src/DevNft.sol,test/*.t.sol}`
and `devnet/scripts/seed.sh`.

- [ ] DevToken: ERC-20 `CMU Test`/`CMUT`, 18 decimals; `mint(to,amount)` for the owner only;
  transfer, approve, transferFrom, and Transfer/Approval events.
- [ ] DevNft: ERC-721 `CMU Dev NFT`/`CMUNFT`; `mint(to)` for the owner only, returning the id;
  `tokenURI` gives a data: JSON; transferFrom/safeTransferFrom; supportsInterface for 721,
  721Metadata and 165.
- [ ] Tests first:
  - CMUT: a transfer over the balance reverts, and a non-owner mint reverts.
  - CMUNFT: a transfer by a non-owner reverts, `ownerOf` after a transfer is right, and
    `supportsInterface(0x80ac58cd)` is true.
  - `forge test` must be red, then green.
- [ ] `seed.sh`: idempotent where cheap. Steps:
  - fund 8 test addresses (indices 0–7 of the test mnemonic) with 100 ETH each from premine acct0
  - send 20 random transfers
  - deploy both contracts
  - mint 1,000,000 CMUT and 5 NFTs
  - transfer some of each
  - write the addresses to `$STATE/seed.json` on the host

### Task 6: Ops scripts

**Files:** create `devnet/scripts/{lib.sh,up.sh,down.sh,status.sh,logs.sh,reset.sh,offline.sh}`.

- [ ] `up`: check secrets and genesis exist (otherwise run init-secrets + gen-genesis), apply the
  firewall, then `compose up -d`.
- [ ] `down`: `compose stop`, which keeps data.
- [ ] `status`: prints
  - container state
  - `eth_chainId` and `eth_blockNumber`
  - beacon head slot, finalized epoch, sync status
  - validator counts by status
  - NTP sync (warns on `no`)
  - per-volume size (`docker system df -v` filtered by project) and free disk (warns below 5 GB)
  - `docker stats` mem against limit
- [ ] `reset`: ask for a typed `reset` confirmation, then `compose down -v` (project-scoped only),
  then gen-genesis with a new timestamp, then `up`.
- [ ] `offline <minutes>`: stop `vc-offline`, sleep, start it again.

### Task 7: Bring-up and proof on `<devnet host>`

- [ ] rsync `devnet/` to `/opt/cointmu-devnet`, then `up.sh`, then wait 2 epochs, then
  `seed.sh`, then `offline 10`.
- [ ] Collect all proofs from the spec, plus the worst-case RAM figure:
  6.8 GB + 6.1 GB = 12.9 GB of 16 GB.

### Task 8: Docs, PR, notes

- [ ] `devnet/README.md`: what it is, URLs, ops, secrets layout, the gateway-forward check for the maintainers, the next steps. Add a one-line link in the root README.
- [ ] Push `feat/pos-devnet` and open the PR (body via `--body-file`). Add the Obsidian decision
  note.
