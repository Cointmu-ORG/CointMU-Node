#!/usr/bin/env bash
# Shared helpers for the devnet scripts. Source it; do not run it.

DEVNET_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$DEVNET_DIR/config/devnet.env"
# shellcheck source=../config/devnet.env
source "$ENV_FILE"

# shellcheck disable=SC2034 # read by the scripts that source this file
KEYS_VC_DIR="$SECRETS_DIR/keys/vc"
# shellcheck disable=SC2034
KEYS_OFFLINE_DIR="$SECRETS_DIR/keys/vc-offline"
# shellcheck disable=SC2034
KEYS_NIMBUS_DIR="$SECRETS_DIR/keys/nimbus"
GENESIS_VOLUME="${COMPOSE_PROJECT_NAME}_genesis"

log() { printf '[devnet] %s\n' "$*" >&2; }
warn() { printf '[devnet] WARN: %s\n' "$*" >&2; }
die() { printf '[devnet] ERROR: %s\n' "$*" >&2; exit 1; }

HOST_ENV_FILE="$DEVNET_DIR/config/host.env"
[[ -f "$HOST_ENV_FILE" ]] || die "$HOST_ENV_FILE missing: copy config/host.env.example and fill it in"
# Exported, because compose.yaml reads these from the environment, not from --env-file.
set -a
# shellcheck source=../config/host.env.example
source "$HOST_ENV_FILE"
set +a
for var in HOST_IP RPC_PORT BEACON_PORT NIMBUS_TLS_RPC_PORT NIMBUS_TLS_BEACON_PORT RPC_VHOSTS \
  P2P_ALLOWED_SOURCES; do
  [[ -n "${!var:-}" ]] || die "$var is not set in $HOST_ENV_FILE"
done

require_root() {
  [[ $EUID -eq 0 ]] || die "run as root (secrets in $SECRETS_DIR are root-only)"
}

# nimbus_peer_id: Nimbus's libp2p peer ID, for the beacon's --trusted-peers (compose.yaml). The
# network keystore keeps the public key in clear (protobuf-encoded secp256k1), so no password is
# needed: the peer ID is the base58 identity multihash of it. Prints nothing while Nimbus has not
# written its key yet, or when the caller cannot read the root-only secrets dir (status.sh).
nimbus_peer_id() {
  local file="$SECRETS_DIR/nimbus-net/network_key.json"
  [[ -r "$file" ]] || return 0
  python3 -c '
import json, sys
key = bytes.fromhex(json.load(open(sys.argv[1]))["pubkey"])
# 08 02: key type secp256k1. 12 21: 33 bytes of compressed public key follow.
if len(key) != 37 or key[:4] != bytes.fromhex("08021221"):
    sys.exit(f"{sys.argv[1]}: pubkey is not a protobuf secp256k1 key")
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
n, out = int.from_bytes(bytes([0, len(key)]) + key, "big"), ""
while n:
    n, r = divmod(n, 58)
    out = alphabet[r] + out
# "1" encodes the leading zero byte (identity hash code), which the integer drops.
print("1" + out)
' "$file" || die "no Nimbus peer ID from $file"
}

dc() {
  local peer_id
  peer_id="$(nimbus_peer_id)" || return
  NIMBUS_PEER_ID="$peer_id" docker compose --project-directory "$DEVNET_DIR" \
    --env-file "$ENV_FILE" -f "$DEVNET_DIR/compose.yaml" "$@"
}

# Runs cast in the pinned Foundry image with the secrets mounted read-only. Root, because the
# secrets are root-only 0600. Host network reaches the published RPC port.
cast_run() {
  docker run --rm --user 0 --network host --entrypoint cast \
    -v "$SECRETS_DIR:/secrets:ro" "$FOUNDRY_IMAGE" "$@"
}

rpc_url() { printf 'http://%s:%s' "$HOST_IP" "$RPC_PORT"; }
beacon_url() { printf 'http://%s:%s' "$HOST_IP" "$BEACON_PORT"; }

# rpc <method> [json params] -> prints the JSON-RPC result.
rpc() {
  local params="${2:-[]}"
  curl -sf -m 5 -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$params}" \
    "$(rpc_url)" | json_get result
}

# json_get <dotted.path> : reads JSON on stdin (python3, the host has no jq). Numbers in the path
# index lists. Prints nothing and fails when the path is missing.
json_get() {
  python3 -c '
import json, sys
v = json.load(sys.stdin)
for p in sys.argv[1].split("."):
    v = v[int(p)] if isinstance(v, list) else v[p]
print(v if isinstance(v, str) else json.dumps(v))
' "$1"
}

# Must not create the volume as a side effect: compose has to create it, with its project label.
genesis_exists() {
  docker volume inspect "$GENESIS_VOLUME" > /dev/null 2>&1 || return 1
  docker run --rm -v "$GENESIS_VOLUME:/g:ro" --entrypoint sh "$NGINX_IMAGE" \
    -c 'test -f /g/metadata/genesis.ssz' 2>/dev/null
}

# pubkey_of <validator index> -> 0x pubkey, from the beacon API.
pubkey_of() {
  curl -sf -m 5 "$(beacon_url)/eth/v1/beacon/states/head/validators/$1" | json_get data.validator.pubkey
}

# install_nimbus_keys <pubkey>... : copies Lighthouse vc keystores and passwords into nimbus's layout
# (validators/<pk>/keystore.json, secrets/<pk>), owned by NIMBUS_UID, 0700/0600.
install_nimbus_keys() {
  local pk
  for pk in "$@"; do
    install -d -m 700 -o "$NIMBUS_UID" -g "$NIMBUS_UID" "$KEYS_NIMBUS_DIR/validators/$pk"
    install -m 600 -o "$NIMBUS_UID" -g "$NIMBUS_UID" \
      "$KEYS_VC_DIR/validators/$pk/voting-keystore.json" "$KEYS_NIMBUS_DIR/validators/$pk/keystore.json"
    install -m 600 -o "$NIMBUS_UID" -g "$NIMBUS_UID" "$KEYS_VC_DIR/secrets/$pk" "$KEYS_NIMBUS_DIR/secrets/$pk"
  done
}

# nimbus_slashingdb <import|export> <host dir> <file name> : nimbus's EIP-3076 tool, nimbus stopped.
nimbus_slashingdb() {
  chown "$NIMBUS_UID:$NIMBUS_UID" "$2"
  docker run --rm --network none --user "$NIMBUS_UID:$NIMBUS_UID" \
    -v "${COMPOSE_PROJECT_NAME}_nimbus-data:/data" -v "$KEYS_NIMBUS_DIR:/keys" -v "$2:/w" \
    "$NIMBUS_IMAGE" slashingdb "$1" "/w/$3" --data-dir=/data/beacon --validators-dir=/keys/validators
}
