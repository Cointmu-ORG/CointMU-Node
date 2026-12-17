#!/usr/bin/env bash
# Creates the devnet secrets on the host. Idempotent: an existing file is never overwritten.
#   mnemonic.txt       validators 0-63 + premine faucet (dev-only, never related to chain 1912)
#   test-mnemonic.txt  test wallet accounts used by seed.sh
#   jwt.hex            Engine API secret shared by geth and the beacon node
#   geth-nodekey       geth's P2P node key (--nodekey), so its enode survives resets
#   jwt-nimbus.hex     Engine API secret shared by geth-nimbus and nimbus
#   keymanager-token   nimbus keymanager API token (N11)
#   keys/nimbus/       nimbus keystores and passwords (filled by move-validators.sh)
#   nimbus-net/        nimbus's P2P network key, which nimbus writes on its first start, so its
#                      peer ID and ENR survive restarts and resets
#   lighthouse-net/    the Lighthouse beacon's network dir (--network-dir): its P2P key, so its
#                      peer ID and ENR (BOOTNODE_ENR) survive resets
#   tls/               proxy TLS key + self-signed cert (IP SAN), a spare key, and pins.txt with
#                      both base64 SHA-256 SPKI pins for the app (the spare allows a rotation
#                      without an app release)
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

# Takes over the key of an existing geth datadir, so introducing this file keeps geth's enode
# (BOOTNODE_ENODE, geth-nimbus's static peer). A new key only when there is no such datadir.
new_geth_nodekey() {
  local volume="${COMPOSE_PROJECT_NAME}_geth-data"
  if docker volume inspect "$volume" > /dev/null 2>&1 &&
    docker run --rm --network none -v "$volume:/data:ro" --entrypoint cat "$GETH_IMAGE" \
      /data/geth/nodekey 2> /dev/null; then
    return
  fi
  openssl rand -hex 32
}

# Takes over the key of an existing beacon-data volume, so introducing lighthouse-net keeps the
# Lighthouse peer ID. Without such a volume the dir stays empty and Lighthouse writes a new key on
# its first start.
take_over_lighthouse_key() {
  local volume="${COMPOSE_PROJECT_NAME}_beacon-data" key="$SECRETS_DIR/lighthouse-net/key"
  if [[ -s "$key" ]]; then
    log "keep existing lighthouse-net/key"
    return
  fi
  docker volume inspect "$volume" > /dev/null 2>&1 || return 0
  if docker run --rm --network none -v "$volume:/data:ro" --entrypoint cat "$LIGHTHOUSE_IMAGE" \
    /data/beacon/network/key > "$key.tmp" 2> /dev/null && [[ -s "$key.tmp" ]]; then
    chmod 600 "$key.tmp"
    mv "$key.tmp" "$key"
    log "took over lighthouse-net/key from $volume"
  else
    rm -f "$key.tmp"
  fi
}

write_once "$SECRETS_DIR/mnemonic.txt" new_mnemonic
write_once "$SECRETS_DIR/test-mnemonic.txt" new_mnemonic
write_once "$SECRETS_DIR/jwt.hex" new_jwt
write_once "$SECRETS_DIR/geth-nodekey" new_geth_nodekey
write_once "$SECRETS_DIR/jwt-nimbus.hex" new_jwt
write_once "$SECRETS_DIR/keymanager-token" new_jwt

chmod 600 "$SECRETS_DIR"/*.txt "$SECRETS_DIR"/*.hex "$SECRETS_DIR/keymanager-token" \
  "$SECRETS_DIR/geth-nodekey"
# nimbus does not run as root, so it owns its own files (geth-nimbus, as root, still reads them).
chown "$NIMBUS_UID:$NIMBUS_UID" "$SECRETS_DIR/jwt-nimbus.hex" "$SECRETS_DIR/keymanager-token"
install -d -m 700 -o "$NIMBUS_UID" -g "$NIMBUS_UID" \
  "$SECRETS_DIR/keys/nimbus" "$SECRETS_DIR/keys/nimbus/validators" "$SECRETS_DIR/keys/nimbus/secrets" \
  "$SECRETS_DIR/nimbus-net"
install -d -m 700 "$SECRETS_DIR/lighthouse-net"
take_over_lighthouse_key

readonly TLS_DIR="$SECRETS_DIR/tls"
readonly TLS_CERT_DAYS=825
new_ec_key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256; }
spki_pin() { openssl pkey -in "$1" -pubout -outform der | openssl dgst -sha256 -binary | base64; }
new_cert() {
  openssl req -x509 -new -key "$TLS_DIR/key.pem" -subj "/CN=cointmu-devnet" \
    -addext "subjectAltName=IP:$HOST_IP" -days "$TLS_CERT_DAYS"
}
new_pins() { spki_pin "$TLS_DIR/key.pem"; spki_pin "$TLS_DIR/spare-key.pem"; }

install -d -m 700 "$TLS_DIR"
write_once "$TLS_DIR/key.pem" new_ec_key
write_once "$TLS_DIR/spare-key.pem" new_ec_key
write_once "$TLS_DIR/cert.pem" new_cert
write_once "$TLS_DIR/pins.txt" new_pins
chmod 600 "$TLS_DIR"/*
