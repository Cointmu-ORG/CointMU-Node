#!/usr/bin/env bash
# Fills the devnet with UI test data (see seed-tx.sh). Re-running funds only empty accounts but
# deploys a new pair of contracts and sends a new round of transfers.
# Result: /var/lib/cointmu-devnet/seed.json (public addresses only).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly STATE_DIR=/var/lib/cointmu-devnet
install -d -m 755 "$STATE_DIR"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
cp -R "$DEVNET_DIR/contracts/." "$build_dir"

docker run --rm --user 0 --network host \
  -e RPC_URL="$(rpc_url)" \
  -v "$SECRETS_DIR:/secrets:ro" \
  -v "$build_dir:/contracts" \
  -v "$STATE_DIR:/out" \
  -v "$DEVNET_DIR/scripts/seed-tx.sh:/seed-tx.sh:ro" \
  --entrypoint bash "$FOUNDRY_IMAGE" /seed-tx.sh
