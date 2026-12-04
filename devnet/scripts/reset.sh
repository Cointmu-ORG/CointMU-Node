#!/usr/bin/env bash
# Wipes the chain and starts over with a fresh genesis. Removes ONLY the volumes declared in
# compose.yaml (cointmu-devnet_*) and the VCs' slashing-protection DBs.
# Secrets (mnemonics, jwt, keystores) are kept, so addresses stay the same across resets.
# Usage: reset.sh [--yes]
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

volumes="$(dc config --volumes | sed "s/^/${COMPOSE_PROJECT_NAME}_/")"
log "will stop the devnet and delete these volumes:"
sed 's/^/  /' <<<"$volumes" >&2
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "type 'reset' to continue: " answer
  [[ "$answer" == "reset" ]] || die "aborted"
fi

dc --profile setup down -v --remove-orphans
# A new genesis means a new chain: old slashing-protection records would block signing.
rm -f "$KEYS_VC_DIR"/validators/slashing_protection.sqlite* \
  "$KEYS_OFFLINE_DIR"/validators/slashing_protection.sqlite*

"$(dirname "$0")/up.sh"
