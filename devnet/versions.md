# Pinned versions (resolved 2026-12-04)

Every image is pinned by tag **and** digest in `config/devnet.env`. Nothing auto-updates. To
upgrade, change both the tag and the digest, run `scripts/reset.sh`, and update this table.

| Component | Image | Digest | Why this version |
|---|---|---|---|
| Execution | `ethereum/client-go:v1.17.11` | `sha256:737481a9112bf727fb90956f008ffc8d2e014cd27e436b2561b1d77815f358b1` | Latest stable geth (released 2026-12-03) |
| Consensus (BN + VC) | `sigp/lighthouse:v8.3.3` | `sha256:53f9063d98c3d3a2d290207873f019ea2298cfc02f8cd58d87c33b04aab856d1` | Latest stable Lighthouse (2026-11-09); v8.4.0 is still rc |
| Genesis | `ethpandaops/ethereum-genesis-generator:6.2.11` | `sha256:22b3e3033f816531c147be697519fe21c0600fb8f3ebfaa585a0ce4b2d91899a` | Latest release (2026-12-03) |
| Beacon read-only proxy | `nginx:1.30.8-alpine` | `sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3` | Current nginx stable branch |
| Tooling (cast/forge) | `ghcr.io/foundry-rs/foundry:v1.10.1` | `sha256:477ed6a2574fcec250633915433201994a92dc7476697cda02adf684d9b42092` | Latest Foundry release |

Solidity compiler for `contracts/`: `0.8.28` (`foundry.toml`).

The chain runs every fork up to **Fulu/Osaka (Fusaka)**, the latest mainnet fork, from epoch 0.
It uses mainnet's BPO1 (15/10) and BPO2 (21/14) blob parameters. Gloas/Amsterdam (Glamsterdam)
is off: it is not live on mainnet.
