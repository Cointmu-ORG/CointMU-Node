#!/usr/bin/env bash
# Start order of the PoS stack (migration plan 4.6 "Start order"; gates G3 and G5), Rehearsal 1:
#   1. geth 1.17.11 on the upgraded datadir (upgrade-el.sh): JWT secret, engine API on loopback,
#      no peers; wait until head = N
#   2. Lighthouse beacon node: config.yaml + genesis.ssz, genesis sync, --prune-payloads=false,
#      discovery off, no boot ENR
#   3. G3: Lighthouse's own view of genesis.ssz = genesis time, hash(N), 63 validators, the
#      contract's deposit count; records genesis_validators_root in pins.txt
#   4. three validator clients (sets a, b, c, 21 keys each), doppelganger protection on, new empty
#      slashing DBs, each started only here (rule R12)
# All before genesis_time. Then it waits for the first PoS block N+1 (G5).
#   start.sh [--dry-run] --rehearsal
# For the keyless system-contract transactions (deploy-system.sh) the rehearsal geth runs with
# --rpc.allow-unprotected-txs from the start: it is loopback-only and never peers. Production
# starts it with that flag only for that step (plan 4.5).
# Idempotent: a running container is left alone (its config is still checked by the guard).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly EL_STOP_TIMEOUT_SECONDS=300
readonly CL_STOP_TIMEOUT_SECONDS=120
readonly WAIT_SECONDS=1800
readonly POLL_SECONDS=6
readonly SLOT_SECONDS=$((SLOT_DURATION_MS / 1000))

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal" ;;
  esac
done
((${rehearsal:-0})) || die "production start (systemd units, three servers) is not in this script yet; use --rehearsal"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
(cd "$CC_DIR" && grep -E '^[0-9a-f]{64} ' pins.txt | sha256sum --quiet -c) || die "chain config differs from its pins"
[[ -s "$STATE_DIR/el117-datadir" ]] || die "no upgraded datadir: run upgrade-el.sh first"
datadir="$(cat "$STATE_DIR/el117-datadir")"
genesis_time="$(sed -n 's/^genesis_time=//p' "$CC_DIR/pins.txt")"
n="$(json_get block < "$STATE_DIR/freeze.json")"
el_url="$(r_url "$R_EL117_HTTP_PORT")" bn_url="$(r_url "$R_BN_HTTP_PORT")"
(($(date +%s) < genesis_time)) || r_running bn || die "genesis time $genesis_time has passed: re-render with --force"

jwt_secret() {
  local jwt="$REHEARSAL_SECRETS_DIR/jwt.hex"
  [[ -s "$jwt" ]] && return
  run sh -c "umask 027 && openssl rand -hex 32 > '$jwt'"
  run chgrp "$REHEARSAL_USER" "$jwt"
}

el_head() { hex_to_dec "$(rpc "$el_url" eth_blockNumber 2> /dev/null)" 2> /dev/null; }
el_at_n() { [[ "$(el_head)" == "$n" ]]; }

start_el() {
  r_running el117 && { log "geth 1.17 already runs"; return; }
  docker rm "${R_CONTAINER_PREFIX}el117" > /dev/null 2>&1 || true
  r_container el117 "$GETH_IMAGE" --stop-timeout "$EL_STOP_TIMEOUT_SECONDS" -v "$datadir:/data" \
    -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    --datadir /data --networkid 1912 --syncmode full --history.chain all \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$R_EL117_P2P_PORT" \
    --http --http.addr 127.0.0.1 --http.port "$R_EL117_HTTP_PORT" --http.api eth,net,web3,txpool \
    --rpc.allow-unprotected-txs \
    --authrpc.addr 127.0.0.1 --authrpc.port "$R_EL117_AUTH_PORT" --authrpc.jwtsecret /secrets/jwt.hex
  ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "geth 1.17 at N=$n" el_at_n
}

start_bn() {
  r_running bn && { log "beacon node already runs"; return; }
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$REHEARSAL_DIR/bn"
  docker rm "${R_CONTAINER_PREFIX}bn" > /dev/null 2>&1 || true
  r_container bn "$LIGHTHOUSE_IMAGE" --stop-timeout "$CL_STOP_TIMEOUT_SECONDS" -v "$REHEARSAL_DIR/bn:/data" \
    -v "$CC_DIR:/cc:ro" -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    lighthouse bn --testnet-dir /cc --datadir /data \
    --execution-endpoint "http://127.0.0.1:$R_EL117_AUTH_PORT" --execution-jwt /secrets/jwt.hex \
    --prune-payloads=false --supernode \
    --listen-address 127.0.0.1 --port "$R_BN_P2P_PORT" --quic-port "$R_BN_QUIC_PORT" \
    --disable-discovery --disable-upnp --disable-enr-auto-update --enr-address 127.0.0.1 \
    --http --http-address 127.0.0.1 --http-port "$R_BN_HTTP_PORT"
}

bn_has_genesis() { curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$bn_url/eth/v1/beacon/genesis" > /dev/null; }

# G3, as Lighthouse loaded it.
check_genesis_loaded() {
  local genesis state
  wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "beacon node genesis API" bn_has_genesis
  genesis="$(curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$bn_url/eth/v1/beacon/genesis")"
  [[ "$(json_get data.genesis_time <<< "$genesis")" == "$genesis_time" ]] || die "Lighthouse genesis time differs from pins.txt (G3)"
  state="$(mktemp)"
  curl -sf -m 120 "$bn_url/eth/v2/debug/beacon/states/genesis" > "$state" || die "cannot read the genesis state from Lighthouse"
  python3 -I -c '
import json, sys
s = json.load(open(sys.argv[1]))["data"]
f = json.load(open(sys.argv[2]))
checks = {
    "payload block_hash = hash(N)": s["latest_execution_payload_header"]["block_hash"] == f["hash"],
    "eth1_data.block_hash = hash(N)": s["eth1_data"]["block_hash"] == f["hash"],
    "eth1_data.deposit_root = contract": s["eth1_data"]["deposit_root"] == f["deposit_root"],
    "eth1_data.deposit_count = contract": int(s["eth1_data"]["deposit_count"]) == f["deposit_count"],
    "eth1_deposit_index = count": int(s["eth1_deposit_index"]) == f["deposit_count"],
    "validators = count": len(s["validators"]) == f["deposit_count"],
    "every balance 32 CMU": all(int(b) == 32_000_000_000 for b in s["balances"]),
}
bad = [k for k, ok in checks.items() if not ok]
print("G3 as Lighthouse loaded it: " + ("OK" if not bad else "FAILED: " + ", ".join(bad)))
sys.exit(1 if bad else 0)' "$state" "$STATE_DIR/freeze.json" >&2 || { rm -f "$state"; die "genesis.ssz check in Lighthouse failed (G3)"; }
  rm -f "$state"
  grep -q '^genesis_validators_root=' "$CC_DIR/pins.txt" ||
    echo "genesis_validators_root=$(json_get data.genesis_validators_root <<< "$genesis")" >> "$CC_DIR/pins.txt"
}

# start_vc <set> <index> : keys copied from the root-only dir into the VC's own datadir.
start_vc() {
  local set="$1" port=$((R_VC_HTTP_PORT_BASE + $2)) dir="$REHEARSAL_DIR/vc-$1"
  r_running "vc-$set" && { log "validator client $set already runs"; return; }
  if [[ ! -d "$dir/validators" ]]; then
    run install -d -m 700 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$dir"
    run cp -a "$REHEARSAL_SECRETS_DIR/keys/$set/validators" "$REHEARSAL_SECRETS_DIR/keys/$set/secrets" "$dir/"
    run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$dir"
  fi
  docker rm "${R_CONTAINER_PREFIX}vc-$set" > /dev/null 2>&1 || true
  r_container "vc-$set" "$LIGHTHOUSE_IMAGE" --stop-timeout "$CL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" -v "$CC_DIR:/cc:ro" -- \
    lighthouse vc --testnet-dir /cc --datadir /data \
    --validators-dir /data/validators --secrets-dir /data/secrets \
    --beacon-nodes "$bn_url" --init-slashing-protection --enable-doppelganger-protection \
    --suggested-fee-recipient "$(throwaway_address)" \
    --http --http-address 127.0.0.1 --http-port "$port"
}

start_vcs() {
  local set i=0
  for set in $R_KEY_SETS; do
    start_vc "$set" "$i"
    i=$((i + 1))
  done
}

first_pos_block() { (($(el_head) > n)); }

step jwt-secret jwt_secret
step start-el start_el
step start-bn start_bn
((DRY_RUN)) || step check-genesis-loaded check_genesis_loaded
step start-vcs start_vcs
((DRY_RUN)) && exit 0
check_rehearsal_containers
log "all started before genesis ($(date -u -d "@$genesis_time" +%FT%TZ)); waiting for block N+1 (G5)"
step first-pos-block wait_until $((genesis_time - $(date +%s) + WAIT_SECONDS)) "$SLOT_SECONDS" "block N+1" first_pos_block
log "first PoS block produced: head $(el_head)"
