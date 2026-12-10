# Pinned versions (resolved 2026-12-04, Nimbus added 2026-12-09)

Every image is pinned by tag **and** digest in `config/devnet.env`. Nothing auto-updates. To
upgrade, change both the tag and the digest, run `scripts/reset.sh`, and update this table.

| Component | Image | Digest | Why this version |
|---|---|---|---|
| Execution | `ethereum/client-go:v1.17.11` | `sha256:737481a9112bf727fb90956f008ffc8d2e014cd27e436b2561b1d77815f358b1` | Latest stable geth (released 2026-12-03) |
| Consensus (BN + VC) | `sigp/lighthouse:v8.3.3` | `sha256:53f9063d98c3d3a2d290207873f019ea2298cfc02f8cd58d87c33b04aab856d1` | Latest stable Lighthouse (2026-11-09); v8.4.0 is still rc |
| Consensus (Nimbus BN, in-process validators) | `statusim/nimbus-eth2:multiarch-v26.11.2` | `sha256:c4914a189a35d99fb450c4ca5574e11d0769468bce85bac59bdf148b9cd038e0` | The CointMU App's pinned Nimbus (`pins.json`); interop test with Lighthouse |
| Genesis | `ethpandaops/ethereum-genesis-generator:6.2.11` | `sha256:22b3e3033f816531c147be697519fe21c0600fb8f3ebfaa585a0ce4b2d91899a` | Latest release (2026-12-03) |
| Beacon read-only proxy | `nginx:1.30.8-alpine` | `sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3` | Current nginx stable branch |
| Tooling (cast/forge) | `ghcr.io/foundry-rs/foundry:v1.10.1` | `sha256:477ed6a2574fcec250633915433201994a92dc7476697cda02adf684d9b42092` | Latest Foundry release |

Solidity compiler for `contracts/`: `0.8.28` (`foundry.toml`).

The chain runs every fork up to **Fulu/Osaka (Fusaka)**, the latest mainnet fork, from epoch 0.
It uses mainnet's BPO1 (15/10) and BPO2 (21/14) blob parameters. Gloas/Amsterdam (Glamsterdam)
is off: it is not live on mainnet.

## Same clients as the CointMU App (checked 2026-12-09)

geth and Nimbus run the versions the CointMU App pins in `resources/node-binaries/pins.json`.
The binaries inside the images were hashed on the devnet host:

| Binary | In the image | App `pins.json` (linux-x64 `binarySha256`) | Result |
|---|---|---|---|
| `nimbus_beacon_node` | `0ed1687ff83243a34e6dcc515d641d0cec7e090ee1e9064ef758affd7bdce366`, `v26.11.2-a90a9d` | `0ed1687ff83243a34e6dcc515d641d0cec7e090ee1e9064ef758affd7bdce366` | identical bytes |
| `geth` | `f97f9623e26a980297f47775ff69ddb3ddaabe8a735588ffd0a266192eccec73`, `1.17.11-stable`, commit `8f1cb1550562e2066276b9b815af025758e03926` | `0abd10aa1ade75ef4caab7a18cfd2a5b3cdc8ba2ef2acdba5a3bf749ffb406a2` | same version and commit, other bytes |

The geth image is built from source by the geth project, not from the release archive, so its
bytes differ. The maintainers accepted that for the devnet (Phase N decision D1). The app still
downloads and checks the `pins.json` archives and hashes; this table changes nothing there.
