#!/usr/bin/env bash
# Creates the devnet secrets on the host. Idempotent: an existing file is never overwritten.
#   mnemonic.txt       validators 0-63 + premine faucet (dev-only, never related to chain 1912)
#   test-mnemonic.txt  test wallet accounts used by seed.sh
#   jwt.hex            Engine API secret shared by geth and the beacon node
#   jwt-nimbus.hex     Engine API secret shared by geth-nimbus and nimbus
#   keymanager-token   nimbus keymanager API token (N11)
#   keys/nimbus/       nimbus keystores and passwords (filled by move-validators.sh)
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

umask 077
install -d -m 700 "$SECRETS_DIR" "$SECRETS_DIR/keys"

new_mnemonic() {
  docker run --rm --network none --entrypoint cast "$FOUNDRY_IMAGE" \
    wallet new-mnemonic --words 24 --accounts 1 --json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["mnemonic"])'
}

write_once() {
  local file="$1" generator="$2"
  if [[ -s "$file" ]]; then
    log "keep existing $(basename "$file")"
    return
  fi
  "$generator" > "$file.tmp"
  [[ -s "$file.tmp" ]] || die "generator for $(basename "$file") produced nothing"
  mv "$file.tmp" "$file"
  log "created $(basename "$file")"
}

new_jwt() { openssl rand -hex 32; }

write_once "$SECRETS_DIR/mnemonic.txt" new_mnemonic
write_once "$SECRETS_DIR/test-mnemonic.txt" new_mnemonic
write_once "$SECRETS_DIR/jwt.hex" new_jwt
write_once "$SECRETS_DIR/jwt-nimbus.hex" new_jwt
write_once "$SECRETS_DIR/keymanager-token" new_jwt

chmod 600 "$SECRETS_DIR"/*.txt "$SECRETS_DIR"/*.hex "$SECRETS_DIR/keymanager-token"
# nimbus does not run as root, so it owns its own files (geth-nimbus, as root, still reads them).
chown "$NIMBUS_UID:$NIMBUS_UID" "$SECRETS_DIR/jwt-nimbus.hex" "$SECRETS_DIR/keymanager-token"
install -d -m 700 -o "$NIMBUS_UID" -g "$NIMBUS_UID" \
  "$SECRETS_DIR/keys/nimbus" "$SECRETS_DIR/keys/nimbus/validators" "$SECRETS_DIR/keys/nimbus/secrets"
