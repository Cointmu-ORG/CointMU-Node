#!/usr/bin/env bash
# Start order of the PoS stack (migration plan 4.6 "Start order"; gates G3 and G5), Rehearsal 1.
# Two pairs, because Lighthouse needs one execution node per beacon node (maintainer decision on
# PR #11: two beacon nodes peered with each other on loopback, no peer outside srv-c):
#   pair 1: el117 on the datadir upgrade-el.sh recorded + bn
#   pair 2: el117-b on the other upgraded datadir (direct or import), or a copy of pair 1's taken
#           before its first start + bn-b, which dials bn's loopback multiaddr
# Order:
#   1. both geth 1.17.11 nodes: JWT secret, engine API on loopback, no peer but each other; wait for head = N
#   2. bn: config.yaml + genesis.ssz, --prune-payloads=false, discovery off, listens on 127.0.0.1
#   3. G3: Lighthouse's own view of genesis.ssz = genesis time, hash(N), 63 validators, the
#      contract's deposit count; records genesis_validators_root in pins.txt
#   4. bn-b with bn as its only boot node (loopback multiaddr) and trusted peer; same genesis
#   5. the two pairs know each other as trusted peers (host/pos-peers.sh, as in production), and each
#      beacon node has exactly the other as its peer
#   6. three validator clients (sets a, b, c, 21 keys each), doppelganger protection on, new empty
#      slashing DBs, each started only here (rule R12); a and c use bn first, b uses bn-b first
# All before genesis_time. Then it waits for the first PoS block N+1 (G5).
#   start.sh [--dry-run] --rehearsal
#   start.sh [--dry-run] --production nodes|peers|validators ...     (start-production.sh)
# For the keyless system-contract transactions (deploy-system.sh) the rehearsal geth nodes run
# with --rpc.allow-unprotected-txs from the start: they are loopback-only and never peer.
# Production starts it with that flag only for that step (plan 4.5).
# Idempotent: a running container is left alone (its config is still checked by the guard).
set -euo pipefail
if [[ " $* " == *" --production "* ]]; then
  args=()
  for arg in "$@"; do [[ "$arg" == --production ]] || args+=("$arg"); done
  exec "$(dirname "$0")/start-production.sh" "${args[@]}"
fi
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-beacon.sh"
source "$(dirname "$0")/lib-pos.sh"
source "$(dirname "$0")/lib-genesis.sh"

readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly EL_STOP_TIMEOUT_SECONDS=300
readonly SLOT_SECONDS=$((SLOT_DURATION_MS / 1000))

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal" ;;
  esac
done
((${rehearsal:-0})) || die "usage: $0 [--dry-run] --rehearsal | --production nodes|peers|validators"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
if dry_without "$CC_DIR/pins.txt" render-chain-config.sh || dry_without "$STATE_DIR/el117-datadir" upgrade-el.sh; then
  datadir="$REHEARSAL_DIR/el117-direct" genesis_time=$(($(date +%s) + R_GENESIS_DELAY_SECONDS)) n="<N>"
else
  (cd "$CC_DIR" && grep -E '^[0-9a-f]{64} ' pins.txt | sha256sum --quiet -c) || die "chain config differs from its pins"
  [[ -s "$STATE_DIR/el117-datadir" ]] || die "no upgraded datadir: run upgrade-el.sh first"
  datadir="$(cat "$STATE_DIR/el117-datadir")"
  genesis_time="$(sed -n 's/^genesis_time=//p' "$CC_DIR/pins.txt")"
  n="$(json_get block < "$STATE_DIR/freeze.json")"
fi
((DRY_RUN)) || made_for_genesis "$datadir/.passed" ||
  die "$datadir was upgraded for another genesis.json (old fork times): run upgrade-el.sh again"
(($(date +%s) < genesis_time)) || r_running bn || die "genesis time $genesis_time has passed: re-render with --force"

# The other upgraded datadir when both upgrade paths passed for this genesis.json, else a copy of pair 1's.
second_datadir() {
  local other
  for other in "$REHEARSAL_DIR/el117-direct" "$REHEARSAL_DIR/el117-import"; do
    [[ "$other" != "$datadir" ]] && made_for_genesis "$other/.passed" && { echo "$other"; return; }
  done
  echo "$REHEARSAL_DIR/el117-b"
}
datadir2="$(second_datadir)"

copy_second_datadir() {
  [[ "$datadir2" == "$REHEARSAL_DIR/el117-b" ]] || { log "pair 2 uses $datadir2"; return; }
  made_for_genesis "$datadir2/.copied" && return
  ! r_running el117 || die "el117 runs, so its datadir is past N: pair 2 can only be copied before the first start"
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$datadir2"
  run rsync -a --delete --exclude LOCK "$datadir/geth/" "$datadir2/geth/"
  run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$datadir2"
  ((DRY_RUN)) || chain_genesis_sha > "$datadir2/.copied"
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
  r_remove_stopped "$name"
  r_container "$name" "$GETH_IMAGE" --stop-timeout "$EL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" \
    -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    --datadir /data --networkid 1912 --syncmode full --history.chain all \
    --nodiscover --maxpeers 2 --netrestrict 127.0.0.1/32 --nat extip:127.0.0.1 --port "$p2p" \
    --http --http.addr 127.0.0.1 --http.port "$http" --http.api eth,net,web3 \
    --rpc.allow-unprotected-txs \
    --authrpc.addr 127.0.0.1 --authrpc.port "$auth" --authrpc.jwtsecret /secrets/jwt.hex
  ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "$name at N=$n" el_at_n "$http"
}

start_els() {
  ((DRY_RUN)) || echo "$datadir2" > "$STATE_DIR/el117-b-datadir"
  start_el el117 "$datadir" "$R_EL117_HTTP_PORT" "$R_EL117_P2P_PORT" "$R_EL117_AUTH_PORT"
  start_el el117-b "$datadir2" "$R_EL117B_HTTP_PORT" "$R_EL117B_P2P_PORT" "$R_EL117B_AUTH_PORT"
}

check_same_genesis() {
  wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn-b genesis API" bn_has_genesis "$bn2_url"
  [[ "$(bn_get "$bn2_url" /eth/v1/beacon/genesis)" == "$(bn_get "$bn_url" /eth/v1/beacon/genesis)" ]] ||
    die "bn-b loaded another genesis than bn"
}

# Without this neither beacon node finds the other again after a restart (Rehearsal 1). Run it again
# by hand after one: only the units have the timer (host/pos-units.sh --rehearsal adopt).
trust_each_other() {
  install -d -m 755 "$STATE_DIR/peers-a" "$STATE_DIR/peers-b"
  (pos_load r-a && write_identity "$STATE_DIR/peers-b/a.json" a)
  (pos_load r-b && write_identity "$STATE_DIR/peers-a/b.json" b)
  "$MAINNET_DIR/host/pos-peers.sh" r-a r-b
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
  r_remove_stopped "vc-$set"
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

# above_n <http port> : also false while that geth does not answer, as when the units take over.
above_n() { local head; head="$(el_head "$1")" && ((head > n)); }
first_pos_block() { above_n "$R_EL117_HTTP_PORT" || above_n "$R_EL117B_HTTP_PORT"; }

step copy-second-datadir copy_second_datadir
step jwt-secret jwt_secret
step start-els start_els
step start-bn start_bn1
((DRY_RUN)) || step check-genesis-loaded check_genesis_loaded "$bn_url" "$CC_DIR" "$STATE_DIR/freeze.json"
step start-bn-b start_bn2 loopback
if ((!DRY_RUN)); then
  step check-same-genesis check_same_genesis
  step trusted-peers trust_each_other
  step bns-peered wait_bns_peered
fi
step start-vcs start_vcs
((DRY_RUN)) && exit 0
check_rehearsal_containers
log "all started before genesis ($(date -u -d "@$genesis_time" +%FT%TZ)); waiting for block N+1 (G5)"
step first-pos-block wait_until $((genesis_time - $(date +%s) + WAIT_SECONDS)) "$SLOT_SECONDS" "block N+1" first_pos_block
log "first PoS block produced: heads $(el_head "$R_EL117_HTTP_PORT") / $(el_head "$R_EL117B_HTTP_PORT")"
