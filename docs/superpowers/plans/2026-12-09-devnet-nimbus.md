# Devnet Nimbus interop (Phase N) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Status:** ACC by the maintainers on 2026-12-09, Native execution. Decisions: D0 run the
doppelganger test on the live devnet (if Nimbus signs anything, stop at once and report it as a
finding); D1 (a); D2 (a); D3 (a); D4 the maintainers set the gateway variable, and its value is
sent in chat only, never written to a file; D5 **before** Nimbus: find what grows in
`beacon-data`, tune Lighthouse storage, prove the rate drops, warn on free disk < 5 GB in
`status.sh` and `check-interop.sh`; D6 OK.

**Task 5 outcome (maintainer decision, 2026-12-09):** the stop rule was narrowed twice: first to
slashable duties, then to attestations, blocks and attestation aggregates (the sync committee
family is not slashable). Run 3 then **missed** the live duplicate: Nimbus proposed the block for
slot 71183 as validator 56, and only the Lighthouse beacon refused the vc's second block. Nothing
was slashed. The maintainers accepted that exit 129 cannot be proven on this two-node devnet. They
ruled: no more live doppelganger tests. The app's primary guard is the pre-start liveness check
(CointMU-App #227, #204), and `move-validators.sh` stops the vc and checks liveness before Nimbus
starts.

**Goal:** Run a second execution client (geth) and a Nimbus beacon node with in-process
validators next to the Lighthouse devnet (chain 19129). Move validators 56–57 to Nimbus. Prove
Nimbus doppelganger detection. Put TLS with SPKI pins on the devnet gateway. Publish the real
devnet chain config so the app can pin it.

**Architecture:** Every new service joins the internal `engine` network, which has no route out
and no published ports. `geth-nimbus` dials `geth` as a static peer. `nimbus` dials the Lighthouse
beacon as a direct libp2p peer. The existing nginx front gets two TLS listeners next to the two
HTTP ones. The genesis is never regenerated.

**Tech Stack:** Docker Compose, bash, nginx 1.30.8, geth 1.17.11, Lighthouse 8.3.3, Nimbus
26.11.2. Images are pinned by digest.

**Spec:** CointMU-App `docs/node-architecture-2.0.md` section 2.7 (devnet interop plan), with
3.3 (move a validator), 9.1 N10/N11/N12/N16 and 9.2 O5. Also the maintainers' Phase N brief of
2026-12-09.

## Global Constraints

- Access only the devnet host. Never touch the containers, networks, ports, volumes or images of other
  services on the host.
- No devnet reset. `scripts/reset.sh` and `gen-genesis.sh` must not run: a reset changes the
  genesis and breaks the app's pins (P4).
- Versions: geth `1.17.11` (commit `8f1cb155`) and Nimbus `26.11.2` (commit `a90a9ded`). These
  are the app's `resources/node-binaries/pins.json` versions.
- Nimbus image: `statusim/nimbus-eth2:multiarch-v26.11.2@sha256:c4914a189a35d99fb450c4ca5574e11d0769468bce85bac59bdf148b9cd038e0`.
  The digest was read from Docker Hub on 2026-12-09.
- O5: validators run inside the Nimbus beacon node, not in `nimbus_validator_client`.
- N10: doppelganger detection stays on. No `--doppelganger-detection=off` anywhere.
- N11: the keymanager listens on the compose network only and uses a 0600 token file.
- N16: Nimbus `--nat=none`.
- New services publish no host port. Tests run through `docker exec`.
- No secrets in the repo. Keys, the netkey, the JWT, the keymanager token and the TLS private key
  live under `SECRETS_DIR`.
- The CointMU-App repository is public. Its PR contains no internal IP, host name or pin.

## Review Focus

1. **Doppelganger detection fails.** If Nimbus signs while Lighthouse also runs the key, 56–57
   double-vote. They can be slashed on a devnet that is never reset. Task 5 runs this test before
   the move, keeps the Lighthouse slashing history imported, and stops at the first signature.
2. **Automatic restart after exit 129.** Docker has no `RestartPreventExitStatus`. A restart
   policy would restart Nimbus after exit 129, and each restart is another chance for detection
   to miss. The `nimbus` service uses `restart: "no"`, and `check-interop.sh` reports it when it
   is down.
3. **Page cache counted against `mem_limit`.** The beacon already sits at its 3 GiB cap, but
   1.9 GiB of that is file cache. Lower caps must stay above the measured anonymous memory with
   a margin (Task 1).
4. **A key in two clients after a crash in the middle of the move.** `init-keys.sh` must refuse
   to continue when a pubkey is enabled in both `vc` and `nimbus` (Task 6).
5. **geth's vhost check behind the TLS proxy.** nginx sends `Host: geth:8586` by default, and
   geth answers that with "invalid host specified". The TLS RPC block sets
   `Host: localhost`. `check-proxy.sh` tests one call over TLS (Task 7).

---

## A. Resources (measured 2026-12-09 06:55 UTC, read-only)

Host: 16 GiB RAM, 2 GiB swap (242 MiB used), 4 cores, 30 GB disk with 14 GB free.

| Container | anon now | anon+cache now | cgroup peak (incl. cache) | cap |
|---|---|---|---|---|
| devnet geth | 226 MiB | 327 MiB | 453 MiB | 2 GiB |
| devnet beacon (Lighthouse) | 475 MiB | 2420 MiB | 3072 MiB (= cap) | 3 GiB |
| devnet vc | 133 MiB | 397 MiB | 512 MiB (= cap) | 512 MiB |
| devnet vc-offline | 22 MiB | 291 MiB | 391 MiB | 512 MiB |
| devnet beacon-proxy | 4 MiB | 5 MiB | 10 MiB | 64 MiB |
| **devnet total** | **0.84 GiB** | | | **6.06 GiB** |
| other service, JVM backend | 1703 MiB | 1789 MiB | **11 435 MiB** | none |
| other service, 7 more containers | ~0.7 GiB | | | none |
| **host total** | 3.4 GiB | 7.9 GiB | **13.3 GiB** | 16 GiB |

Findings:

- **The other service on the host is the risk, and it is already a risk today.** An earlier note
  put its peak at 6.8 GB, but its backend cgroup recorded 11.4 GiB at peak (the JVM has no `-Xmx`
  and no `mem_limit`). 11.4 GiB + today's devnet caps of 6.06 GiB = 17.5 GiB, which is more than
  16 GiB. We may not touch that service, so the only safe rule is this: **the devnet's total caps must not grow**. With
  that rule, Phase N adds no OOM risk that does not already exist.
- Real devnet usage is low: 0.84 GiB anonymous memory. The caps are mostly page cache headroom.
- **Disk:** `beacon-data` grew to 3.06 GB in 4.7 days (~0.65 GB/day) and 14 GB are free. With
  Nimbus (estimate ~0.3–0.6 GB/day, **UNVERIFIED**) that is ~12–15 days before the disk is full.
  Pruning is a separate decision (D5).
- **IO:** the host's own IO pressure is 5–8 % full stall (avg60). The hypervisor shows 45 % iowait, but
  most of that comes from other tenants. geth wrote 64 GB in 4 days. A second geth on the same
  disk adds the same write load. Watch for it; it does not block the work.
- CPU pressure is about 1 %.

Proposed caps (total 6.06 GiB, the same as today):

| Service | today | proposed | Basis |
|---|---|---|---|
| geth | 2g | 1g | peak 453 MiB incl. cache |
| beacon | 3g | 2g | anon 475 MiB; the rest is cache |
| vc | 512m | 512m | anon 133 MiB; leave as is |
| vc-offline | 512m | 256m | anon 22 MiB (or stop it, D2) |
| beacon-proxy | 64m | 64m | |
| geth-nimbus | – | 768m | like geth without RPC clients |
| nimbus | – | 1536m | **UNVERIFIED**: measured in Task 4; stop if anon > 1.2 GiB |
| **total** | 6.06 GiB | **6.06 GiB** | |

Stop rule: if Nimbus's anonymous memory goes above 1.2 GiB in the first 2 hours, or host swap use
goes above 1 GiB, stop `nimbus` and `geth-nimbus` and report.

## B. File structure (CointMU-Node, branch `feat/devnet-nimbus`)

| File | Change |
|---|---|
| `devnet/config/devnet.env` | `NIMBUS_IMAGE`, `TLS_RPC_PORT=8588`, `TLS_BEACON_PORT=8589` |
| `devnet/versions.md` | Nimbus row; geth/Nimbus = app `pins.json`; how the binaries were checked |
| `devnet/compose.yaml` | new caps; static IPs on `engine`; geth p2p; beacon `--target-peers`; services `geth-nimbus-init`, `geth-nimbus`, `nimbus`; volumes `geth-nimbus-data`, `nimbus-data`; TLS ports on `beacon-proxy` |
| `devnet/config/geth-nimbus.toml` | `StaticNodes` = geth's enode (fixed IP, key from `SECRETS_DIR`) |
| `devnet/nimbus/start.sh` | reads Lighthouse's peer ID from `beacon:5052/eth/v1/node/identity`, then `exec nimbus_beacon_node ... --direct-peer=...` |
| `devnet/nginx/beacon-proxy.conf` | TLS server for the beacon (same allow-list); TLS server for RPC |
| `devnet/scripts/init-secrets.sh` | geth node keys, Nimbus netkey, keymanager token, TLS key + cert (IP SAN), spare pin key |
| `devnet/scripts/init-keys.sh` | `nimbus` key dir; refuses a pubkey that is enabled in two clients |
| `devnet/scripts/move-validators.sh` | Task 6 flow: disable in Lighthouse, export, import, start |
| `devnet/scripts/doppelganger-test.sh` | Task 5 |
| `devnet/scripts/check-interop.sh` | 2.7 item 7 checks |
| `devnet/scripts/check-proxy.sh` | TLS cases |
| `devnet/scripts/export-chain-config.sh` | copies chain config to `devnet/chain-config/` and prints sha256s + `chainParams` |
| `devnet/chain-config/` | `config.yaml`, `genesis.ssz`, `genesis.json`, `bootstrap_nodes.txt`, `deposit_contract_block.txt` (N12 source of truth) |
| `devnet/host/devnet-fw.sh` | jump rules for 8588/8589 |
| `devnet/README.md` | Nimbus, move, doppelganger, TLS, pins |

Static IPs on `engine` (172.30.19.0/24): geth `.10`, beacon `.11`, geth-nimbus `.20`,
nimbus `.21`. ENRs and enodes then stay valid across restarts.

---

## Tasks

### Task 0: Back up the current state (server; after ACC)

- [ ] Copy `keys/vc/validators/{slashing_protection.sqlite,validator_definitions.yml}` to
      `SECRETS_DIR/backup/2026-12-09/` (0600) while `vc` keeps running. Use `sqlite3 .backup`, not
      `cp`, because the database has an open journal.
- [ ] Record the baseline: finalized epoch, head slot, `docker stats`, `df`. Expected: the chain
      finalizes and the head is within 2 slots of wall-clock time.

### Task 1: Pin and verify the images; cap rebalance

**Files:** `devnet.env`, `versions.md`, `compose.yaml` (caps only).

- [ ] On the host, `docker pull` the Nimbus image by digest. Run
      `docker run --rm --entrypoint sha256sum <img> /home/user/nimbus-eth2/build/nimbus_beacon_node`
      (find the path with `which`). Compare the result with pins.json linux-x64 `binarySha256`
      `0ed1687f…ce366`. Then `nimbus_beacon_node --version` must report `v26.11.2-a90a9ded`.
- [ ] Do the same for geth: `geth version` must report `1.17.11-stable` with commit `8f1cb155`.
      Compare its sha256 with pins.json `0abd10aa…406a2`.
- [ ] If a binary hash differs (likely for geth: the image is built from source and not from the
      release archive), record it in `versions.md` as "same version and commit, other bytes". The
      maintainers then choose (D1): accept that, or build a local image from the pinned archive
      with its `archiveSha256` checked.
- [ ] Apply the new caps (geth 1g, beacon 2g, vc-offline 256m). Recreating geth and beacon stops
      RPC and the beacon API for about 1 minute and misses a few slots. This is not a reset:
      volumes and genesis stay. Expected: the chain finalizes again within 3 epochs (~10 min).

### Task 2: Peer geth ↔ geth-nimbus

**Files:** `compose.yaml`, `config/geth-nimbus.toml`, `init-secrets.sh`.

- [ ] `init-secrets.sh` writes `geth-nodekey` and `geth-nimbus-nodekey` (32-byte hex, 0600) once.
- [ ] geth: `--nodekey=/secrets/geth-nodekey`, `--port=30303`, `--maxpeers=2`, keep `--nodiscover`.
      `geth-nimbus`: same image, own `geth-nimbus-data` and its own JWT (`jwt-nimbus.hex`),
      `--config=/config/geth-nimbus.toml`, `--maxpeers=2`, `--nodiscover`, no `--http`, network
      `engine` only. `geth-nimbus-init` is the same as `geth-init`, on its own volume.
- [ ] Check: `docker exec geth-nimbus geth attach --exec admin.peers.length /data/geth.ipc` → `1`.
      The geth `net_peerCount` over RPC → `0x1`.

### Task 3: Lighthouse accepts one peer

**Files:** `compose.yaml` (beacon).

- [ ] Change `--target-peers=0` to `--target-peers=4`. Keep `--disable-upnp`,
      `--disable-enr-auto-update` and `--supernode`. Add `--enr-address=172.30.19.11`. The beacon
      has no route out (`engine` is internal), so no outside peer can reach it.
- [ ] Check: `/eth/v1/node/peer_count` → `connected: 0` and no error in the logs.

### Task 4: Nimbus beacon node (checkpoint start, no validators yet)

**Files:** `compose.yaml`, `nimbus/start.sh`, `init-secrets.sh`.

- [ ] Secrets: `nimbus-netkey` (fixed peer ID; `--netkey-file` + `--insecure-netkey-password`,
      acceptable on a devnet) and `keymanager-token` (0600).
- [ ] `nimbus` flags: `--network=/genesis/metadata`, `--data-dir=/data`,
      `--el=http://geth-nimbus:8551`, `--jwt-secret=/secrets/jwt-nimbus.hex`, `--nat=none`,
      `--discv5=off`, `--direct-peer=/ip4/172.30.19.11/tcp/9000/p2p/<lighthouse peer id>`,
      `--rest --rest-address=0.0.0.0`, `--keymanager --keymanager-address=0.0.0.0
      --keymanager-token-file=/secrets/keymanager-token`, `--validators-dir=/keys/validators
      --secrets-dir=/keys/secrets`, `--suggested-fee-recipient` = withdrawal address,
      `restart: "no"`. First start on an empty database: `--external-beacon-api-url=http://beacon:5052
      --trusted-block-root=<finalized root read by start.sh>`. This is the app's path (2.7 item 3).
- [ ] Verify the flag names with `nimbus_beacon_node --help` in the pinned image before writing.
      The flags listed here come from the Nimbus book (options.md, developers.md).
- [ ] Check: Nimbus `/eth/v1/node/syncing` is not syncing and not optimistic; it has 1 peer;
      `geth-nimbus` follows the head. Measure memory for 2 h against the stop rule in section A.
      Record the real cap in `versions.md`.

### Task 5: Doppelganger test (before the move; validators 56–57 still in Lighthouse)

**Files:** `scripts/doppelganger-test.sh`.

This order is deliberate. If we moved the keys first and later turned a key back on in
Lighthouse, Lighthouse would sign at once (it has no doppelganger protection on), and that is a
double vote. In this order, the newcomer is always Nimbus, which is the client under test.

- [ ] Export the slashing history for the 56–57 pubkeys from Lighthouse while `vc` runs, using a
      copy of the sqlite file, and import it into Nimbus (`slashingdb import`). The history only
      reaches the time of the copy, so it does not make the test safe on its own.
- [ ] Copy the 56–57 keystores into `keys/nimbus/` (rename `voting-keystore.json` →
      `keystore.json`, secrets file = pubkey). Start `nimbus`.
- [ ] Pass when all of these hold:
      the container exits with code **129** (`docker inspect -f '{{.State.ExitCode}}'`);
      the log has the doppelganger message;
      `nimbus_beacon_node slashingdb export` shows no attestation or block from Nimbus newer than
      the imported history;
      `/eth/v1/beacon/pool/attester_slashings` is empty, and so are the blocks of the next 2 epochs.
- [ ] Fail when Nimbus is still running after 4 epochs (~13 min) or signs anything: stop Nimbus at
      once, remove `keys/nimbus/*` and report.
- [ ] Afterwards: remove `keys/nimbus/*` and Nimbus's slashing DB. Task 6 imports a fresh export.

### Task 6: Move validators 56–57 Lighthouse → Nimbus

**Files:** `scripts/move-validators.sh`, `scripts/init-keys.sh`.

- [ ] `init-keys.sh` check: a pubkey that is `enabled: true` in `vc/validators/validator_definitions.yml`
      must not exist in `keys/nimbus/validators`. The `vc` key count stays 62 (disabled keys stay
      on disk), so the existing idempotency check still holds.
- [ ] `move-validators.sh <index>...` does these steps in order, and each step must succeed before
      the next:
      1. Stop `vc`.
      2. Set `enabled: false` for those pubkeys in `validator_definitions.yml`.
      3. `lighthouse account validator slashing-protection export` for those pubkeys (check the
         flag for one pubkey with `--help`) into `SECRETS_DIR/interchange-<date>.json`.
      4. Start `vc` (60 keys).
      5. Copy the keystores into `keys/nimbus`.
      6. `nimbus_beacon_node slashingdb import`.
      7. Start `nimbus`.
- [ ] The VC is down for about 30 s, so 60 validators miss at most 1 slot of duties.
- [ ] Proof: after 2 epochs of doppelganger wait plus 1, `POST /eth/v1/validator/liveness/{epoch}`
      on Lighthouse returns `is_live: true` for 56 and 57. The Lighthouse `vc` log no longer lists
      them. Nimbus's `/eth/v1/keystores` (with the token) lists exactly those 2. Validator balances
      grow again.

### Task 7: TLS on the gateway proxy

**Files:** `nginx/beacon-proxy.conf`, `compose.yaml`, `init-secrets.sh`, `host/devnet-fw.sh`,
`scripts/check-proxy.sh`, `devnet.env`.

- [ ] `init-secrets.sh` creates the TLS material once:
      an EC P-256 key and a self-signed certificate (SAN `IP:<HOST_IP>`, 825 days) in
      `SECRETS_DIR/tls/`;
      a **spare** key whose pin also ships in the app, so the certificate can be rotated without
      an app release;
      `tls/pins.txt` with both base64 SHA-256 SPKI pins
      (`openssl pkey -pubout -outform der | openssl dgst -sha256 -binary | base64`).
- [ ] nginx listens on `8443 ssl`, which compose publishes as `${HOST_IP}:8589`. It has the
      beacon allow-list unchanged. TLS 1.2/1.3 only.
- [ ] nginx listens on `8444 ssl`, published as `${HOST_IP}:8588`, with `proxy_pass http://geth:8586`,
      `Host: localhost`, POST only and a 1 MiB body limit.
- [ ] HTTP 8586/8587 stay for unpackaged dev runs (P2).
- [ ] The firewall gets the same jump rules for 8588/8589, and `check` covers them.
- [ ] `check-proxy.sh` checks these cases over TLS:
      `eth_chainId` → `0x4ab9`;
      `GET /eth/v1/beacon/genesis` → 200;
      a POST to the keymanager path → 405;
      the served SPKI pin equals `pins.txt` line 1;
      a TLS 1.1 handshake fails.
- [ ] The app's `MAIN_VITE_DEVNET_GATEWAYS` value (a repository variable, not source) uses this
      shape: `[{"id":"devnet-1","kind":"internal","rpcUrl":"https://<host>:8588","beaconUrl":"https://<host>:8589","pins":[<pin>,<spare>]}]`.
      The maintainers set it (D4). It is never written into a file in the App repo.

### Task 8: Publish the real devnet chain config; app pin PR

**Files (Node):** `scripts/export-chain-config.sh`, `devnet/chain-config/*`.
**Files (App, branch `feat/devnet-chain-config` from `MainPoS`):**
`src/main/network/chain-config/devnet/*`, `src/main/network/networkProfiles.ts` (DEVNET),
`src/main/app/system.test.ts`, `src/main/network/chainConfigFiles.test.ts` (only if needed).

- [ ] The export copies from the `genesis` volume. Values measured on 2026-12-09:

| File | sha256 |
|---|---|
| `config.yaml` | `1ee41c52d8181877df3b9df9fdad5252b930272bfdee3efdc01243bfc90e3ab3` |
| `genesis.ssz` | `9df5f7957eda44123e3c1a9550c02fa5585b5d8f76098dcb3a7a78312d64797b` |
| `genesis.json` | `dee72fa540466b3fc62818281849b062a241339153a6f2b34edce9327855688b` |

  `chainParams`:

```ts
{
  genesisValidatorsRoot: "0x4ccae4fedec65f000316a54df443747cd64691a24eb1ce07d6c6a41b52d5a2e8",
  beaconGenesisTime: 1796392432,
  slotDurationMs: 6000,
  depositContract: { address: "0x00000000219ab540356cBB839Cbe05303d7705Fa", block: 0 },
}
```

- [ ] The devnet is isolated, so there are no boot ENRs and no enodes. `boot_enr.yaml` and
      `bootnodes.txt` become empty files (D3). The test "refuses another profile's pins" still
      holds, because the mainnet placeholders are not empty.
- [ ] App test first: replace "hides staking on a devnet dev run while chainParams is null" with
      "shows staking on a devnet dev run with the pinned chainParams". The test uses `DEVNET`
      itself, not an override, and expects `isStakingAvailable: true`. Run it and watch it fail.
- [ ] Set DEVNET `chainConfig` sha256s and `chainParams`. Remove the `shortcut:` comment for
      devnet only; mainnet stays a placeholder.
- [ ] Run the full check list from the App memory: typecheck, test, oxlint against the baseline,
      steiger, prettier --check, i18n:audit, build, then `git restore resources/extension.zip`.
- [ ] Check before the PR: `git grep -nE '10\.64\.|172\.30\.'` on the diff is empty. Open the PR
      into `MainPoS` with milestone 2.0, using the REST API for the body.
- [ ] Smoke test (needs the maintainers' dev run): with `MAIN_VITE_DEVNET=1` and the HTTP
      variables, Staking shows, and the probe accepts the beacon's `genesis_validators_root`.

### Task 9: check-interop.sh, docs, PR

- [ ] `check-interop.sh` checks these (exit 0 only when all pass):
      the Lighthouse and Nimbus head roots are equal, or at most 1 slot apart;
      the finalized checkpoints are equal and advance within 3 epochs;
      `liveness` is true for 56–57 in the last finished epoch;
      the geth-nimbus head is within 2 blocks of the geth head;
      the `nimbus` container is running and its last exit code is not 129.
- [ ] Update `README.md` and `versions.md`. Add the vault decision note
      `CointMU-Node/Decisions/2026-12-09 devnet nimbus.md`.
- [ ] Run `shellcheck` on the new scripts. Commit per task (Conventional Commits). Push the branch
      and open the PR into `main`. No merge.

---

## D. Decisions the maintainers must make

- **D0 (conflict with the doc).** Doc 2.7 item 8 says to run the doppelganger test "only on a
  freshly reset devnet". The brief says not to reset. The plan runs it on the live devnet (Task 5
  order and mitigations). The remaining risk: if detection fails, 56–57 can be slashed for good.
  That is 2 of 64 validators; finality and the pins are not affected. **ACC the risk, or skip the
  test?**
- **D1. Image bytes vs pins.json.** If the geth and/or Nimbus image binary differs from the
  pins.json sha256 (same version and commit), do we (a) accept it and document it (recommended for
  devnet), or (b) build local images from the pinned release archives?
- **D2. vc-offline.** (a) Cap it at 256m (recommended: no behavior change), or (b) stop it for the
  whole phase (58–59 then stay offline).
- **D3. Empty `boot_enr.yaml`/`bootnodes.txt` for devnet** (recommended), or drop those two names
  from the devnet profile.
- **D4. Who sets `MAIN_VITE_DEVNET_GATEWAYS`** (repository variable with the TLS origins and both
  pins): the maintainers, after Task 7.
- **D5. Disk.** ~12–15 days to full at the current rate. Choose now or later: first find what grows
  in `beacon-data` (hot states, freezer or data columns) and tune Lighthouse storage for that, or
  grow the host's disk (that is outside the devnet's access).
- **D6. Downtime.** About 4 short restarts of geth/beacon/vc (~1 min each), in one window. OK?

## E. Rollback

- Nimbus out: run `move-validators.sh --back 56 57`. It stops `nimbus`, runs
  `nimbus_beacon_node slashingdb export`, runs `lighthouse ... slashing-protection import`, sets
  `enabled: true` and starts `vc`. Then remove `geth-nimbus` and `nimbus`. Their volumes are
  deleted only after a separate ask.
- Caps and peering: `git revert` the compose change, then `dc up -d`. No volume is touched.
- TLS: remove the two ports; HTTP 8586/8587 never stopped.
