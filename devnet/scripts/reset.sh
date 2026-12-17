#!/usr/bin/env bash
# Wipes the chain and starts over with a fresh genesis. Removes ONLY the volumes declared in
# compose.yaml (cointmu-devnet_*). The slashing-protection DBs of the two VCs and nimbus move to
# SECRETS_DIR/backup/reset-<time>/.
# Secrets (mnemonics, jwt, geth's node key, nimbus's network key, keystores) are kept, so
# addresses, geth's enode and nimbus's ENR stay the same across resets.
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
# A new genesis means a new chain: the old records (epochs far ahead of the new chain's) would
# block signing, nimbus's included. Keep them under SECRETS_DIR/backup.
backup_dir="$SECRETS_DIR/backup/reset-$(date -u +%Y%m%dT%H%M%SZ)"
for keys_dir in "$KEYS_VC_DIR" "$KEYS_OFFLINE_DIR" "$KEYS_NIMBUS_DIR"; do
  for db in "$keys_dir"/validators/slashing_protection.sqlite*; do
    [[ -e "$db" ]] || continue
    install -d -m 700 "$backup_dir/${keys_dir##*/}"
    mv "$db" "$backup_dir/${keys_dir##*/}/"
  done
done

"$(dirname "$0")/up.sh"
