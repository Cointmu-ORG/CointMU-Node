#!/usr/bin/env bash
# Start order of the PoS stack (migration plan 4.6 "Start order"; gates G3 and G5), Rehearsal 1.
# Two pairs, because Lighthouse needs one execution node per beacon node (maintainer decision on
# PR #11: two beacon nodes peered with each other on loopback, no peer outside srv-c):
#   pair 1: el117 on the datadir upgrade-el.sh recorded + bn
#   pair 2: el117-b on the other upgraded datadir (direct or import), or a copy of pair 1's taken
#           before its first start + bn-b, which dials bn's loopback multiaddr
# Order:
#   1. both geth 1.17.11 nodes: JWT secret, engine API on loopback, no peers; wait for head = N
#   2. bn: config.yaml + genesis.ssz, --prune-payloads=false, discovery off, listens on 127.0.0.1
#   3. G3: Lighthouse's own view of genesis.ssz = genesis time, hash(N), 63 validators, the
#      contract's deposit count; records genesis_validators_root in pins.txt
#   4. bn-b with bn as its only boot node (loopback multiaddr) and trusted peer; same genesis
#   5. the two beacon nodes peered: each has exactly the other as its peer
#   6. three validator clients (sets a, b, c, 21 keys each), doppelganger protection on, new empty
#      slashing DBs, each started only here (rule R12); a and c use bn first, b uses bn-b first
# All before genesis_time. Then it waits for the first PoS block N+1 (G5).
#   start.sh [--dry-run] --rehearsal
# For the keyless system-contract transactions (deploy-system.sh) the rehearsal geth nodes run
# with --rpc.allow-unprotected-txs from the start: they are loopback-only and never peer.
# Production starts it with that flag only for that step (plan 4.5).
# Idempotent: a running container is left alone (its config is still checked by the guard).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly EL_STOP_TIMEOUT_SECONDS=300
readonly CL_STOP_TIMEOUT_SECONDS=120
readonly WAIT_SECONDS=1800
readonly PEER_WAIT_SECONDS=300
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
bn_url="$(r_url "$R_BN_HTTP_PORT")" bn2_url="$(r_url "$R_BN2_HTTP_PORT")"
(($(date +%s) < genesis_time)) || r_running bn || die "genesis time $genesis_time has passed: re-render with --force"

# The other upgraded datadir when both upgrade paths passed, else a copy of pair 1's.
second_datadir() {
  local other
  for other in "$REHEARSAL_DIR/el117-direct" "$REHEARSAL_DIR/el117-import"; do
    [[ "$other" != "$datadir" && -e "$other/.passed" ]] && { echo "$other"; return; }
  done
  echo "$REHEARSAL_DIR/el117-b"
}
datadir2="$(second_datadir)"

copy_second_datadir() {
  [[ "$datadir2" == "$REHEARSAL_DIR/el117-b" ]] || { log "pair 2 uses $datadir2"; return; }
  [[ -e "$datadir2/.copied" ]] && return
  ! r_running el117 || die "el117 runs, so its datadir is past N: pair 2 can only be copied before the first start"
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$datadir2"
  run rsync -a --delete --exclude LOCK "$datadir/geth/" "$datadir2/geth/"
  run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$datadir2"
  run touch "$datadir2/.copied"
}

jwt_secret() {
  local jwt="$REHEARSAL_SECRETS_DIR/jwt.hex"
  [[ -s "$jwt" ]] && return
  run sh -c "umask 027 && openssl rand -hex 32 > '$jwt'"
  run chgrp "$REHEARSAL_USER" "$jwt"
}

el_head() { hex_to_dec "$(rpc "$(r_url "$1")" eth_blockNumber 2> /dev/null)" 2> /dev/null; }
el_at_n() { [[ "$(el_head "$1")" == "$n" ]]; }

# start_el <container suffix> <datadir> <http port> <p2p port> <auth port>
start_el() {
  local name="$1" dir="$2" http="$3" p2p="$4" auth="$5"
  r_running "$name" && { log "$name already runs"; return; }
  docker rm "$R_CONTAINER_PREFIX$name" > /dev/null 2>&1 || true
  r_container "$name" "$GETH_IMAGE" --stop-timeout "$EL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" \
    -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    --datadir /data --networkid 1912 --syncmode full --history.chain all \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$p2p" \
    --http --http.addr 127.0.0.1 --http.port "$http" --http.api eth,net,web3,txpool \
    --rpc.allow-unprotected-txs \
    --authrpc.addr 127.0.0.1 --authrpc.port "$auth" --authrpc.jwtsecret /secrets/jwt.hex
  ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "$name at N=$n" el_at_n "$http"
}

start_els() {
  start_el el117 "$datadir" "$R_EL117_HTTP_PORT" "$R_EL117_P2P_PORT" "$R_EL117_AUTH_PORT"
  start_el el117-b "$datadir2" "$R_EL117B_HTTP_PORT" "$R_EL117B_P2P_PORT" "$R_EL117B_AUTH_PORT"
}

# start_bn <container suffix> <http port> <p2p port> <quic port> <el auth port> [peer flags...]
start_bn() {
  local name="$1" http="$2" p2p="$3" quic="$4" auth="$5" dir="$REHEARSAL_DIR/$1"
  shift 5
  r_running "$name" && { log "$name already runs"; return; }
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$dir"
  docker rm "$R_CONTAINER_PREFIX$name" > /dev/null 2>&1 || true
  r_container "$name" "$LIGHTHOUSE_IMAGE" --stop-timeout "$CL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" \
    -v "$CC_DIR:/cc:ro" -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    lighthouse bn --testnet-dir /cc --datadir /data \
    --execution-endpoint "http://127.0.0.1:$auth" --execution-jwt /secrets/jwt.hex \
    --prune-payloads=false --supernode \
    --listen-address 127.0.0.1 --port "$p2p" --quic-port "$quic" \
    --disable-discovery --disable-upnp --disable-enr-auto-update --enr-address 127.0.0.1 \
    --http --http-address 127.0.0.1 --http-port "$http" "$@"
}

bn_up() { bn_get "$1" /eth/v1/node/identity > /dev/null 2>&1; }
bn_peer_id() { bn_get "$1" /eth/v1/node/identity | json_get data.peer_id; }

start_bn1() { start_bn bn "$R_BN_HTTP_PORT" "$R_BN_P2P_PORT" "$R_BN_QUIC_PORT" "$R_EL117_AUTH_PORT"; }

start_bn2() {
  local id="<peer id of bn>"
  if ((!DRY_RUN)); then
    wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn API" bn_up "$bn_url"
    id="$(bn_peer_id "$bn_url")"
  fi
  start_bn bn-b "$R_BN2_HTTP_PORT" "$R_BN2_P2P_PORT" "$R_BN2_QUIC_PORT" "$R_EL117B_AUTH_PORT" \
    --boot-nodes "/ip4/127.0.0.1/tcp/$R_BN_P2P_PORT/p2p/$id" --trusted-peers "$id"
}

bn_has_genesis() { bn_get "$1" /eth/v1/beacon/genesis > /dev/null 2>&1; }

# G3, as Lighthouse loaded it.
check_genesis_loaded() {
  local genesis state
  wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn genesis API" bn_has_genesis "$bn_url"
  genesis="$(bn_get "$bn_url" /eth/v1/beacon/genesis)"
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

check_same_genesis() {
  wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn-b genesis API" bn_has_genesis "$bn2_url"
  [[ "$(bn_get "$bn2_url" /eth/v1/beacon/genesis)" == "$(bn_get "$bn_url" /eth/v1/beacon/genesis)" ]] ||
    die "bn-b loaded another genesis than bn"
}

peer_count() { bn_get "$1" /eth/v1/node/peer_count | json_get data.connected; }
bns_peered() { [[ "$(peer_count "$bn_url")" == 1 && "$(peer_count "$bn2_url")" == 1 ]]; }

wait_bns_peered() {
  wait_until "$PEER_WAIT_SECONDS" "$POLL_SECONDS" "bn and bn-b peered" bns_peered
  check_bn_peers
  log "bn and bn-b peered with each other on loopback, and with nothing else"
}

# start_vc <set> <index> : keys copied from the root-only dir into the VC's own datadir.
# Lighthouse v8.3.3 refuses --datadir next to --validators-dir, and --http-address without
# --unencrypted-http-transport; the VC API listens on its default, 127.0.0.1 (host network).
start_vc() {
  local set="$1" port=$((R_VC_HTTP_PORT_BASE + $2)) dir="$REHEARSAL_DIR/vc-$1" nodes="$bn_url,$bn2_url"
  (($2 % 2)) && nodes="$bn2_url,$bn_url"
  r_running "vc-$set" && { log "validator client $set already runs"; return; }
  if [[ ! -d "$dir/validators" ]]; then
    run install -d -m 700 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$dir"
    run cp -a "$REHEARSAL_SECRETS_DIR/keys/$set/validators" "$REHEARSAL_SECRETS_DIR/keys/$set/secrets" "$dir/"
    run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$dir"
  fi
  docker rm "${R_CONTAINER_PREFIX}vc-$set" > /dev/null 2>&1 || true
  r_container "vc-$set" "$LIGHTHOUSE_IMAGE" --stop-timeout "$CL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" -v "$CC_DIR:/cc:ro" -- \
    lighthouse vc --testnet-dir /cc \
    --validators-dir /data/validators --secrets-dir /data/secrets \
    --beacon-nodes "$nodes" --init-slashing-protection --enable-doppelganger-protection \
    --suggested-fee-recipient "$(throwaway_address)" \
    --http --http-port "$port"
}

start_vcs() {
  local set i=0
  for set in $R_KEY_SETS; do
    start_vc "$set" "$i"
    i=$((i + 1))
  done
}

first_pos_block() { (($(el_head "$R_EL117_HTTP_PORT") > n || $(el_head "$R_EL117B_HTTP_PORT") > n)); }

step copy-second-datadir copy_second_datadir
step jwt-secret jwt_secret
step start-els start_els
step start-bn start_bn1
((DRY_RUN)) || step check-genesis-loaded check_genesis_loaded
step start-bn-b start_bn2
if ((!DRY_RUN)); then
  step check-same-genesis check_same_genesis
  step bns-peered wait_bns_peered
fi
step start-vcs start_vcs
((DRY_RUN)) && exit 0
check_rehearsal_containers
log "all started before genesis ($(date -u -d "@$genesis_time" +%FT%TZ)); waiting for block N+1 (G5)"
step first-pos-block wait_until $((genesis_time - $(date +%s) + WAIT_SECONDS)) "$SLOT_SECONDS" "block N+1" first_pos_block
log "first PoS block produced: heads $(el_head "$R_EL117_HTTP_PORT") / $(el_head "$R_EL117B_HTTP_PORT")"
