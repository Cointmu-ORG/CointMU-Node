#!/usr/bin/env bash
# Starts the devnet. First run also creates secrets, genesis and keys. Data persists across up/down.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

"$(dirname "$0")/init-secrets.sh"
"$(dirname "$0")/gen-geth-nimbus-config.sh"
genesis_exists || "$(dirname "$0")/gen-genesis.sh"
"$DEVNET_DIR/host/devnet-fw.sh" apply
# Read before the start: Nimbus writes its network key on its own first start.
nimbus_trusted="$(nimbus_peer_id)"
dc up -d --remove-orphans
dc ps
[[ -n "$nimbus_trusted" ]] ||
  warn "Nimbus had no network key yet, so the beacon does not trust it: run up.sh again"
