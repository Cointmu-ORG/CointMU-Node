#!/usr/bin/env bash
# The two rehearsal beacon nodes, shared by start.sh and g12-window.sh. Source it after lib.sh.
# shellcheck disable=SC2034 # the constants below are read by the scripts that source this file

readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly CL_STOP_TIMEOUT_SECONDS=120
readonly WAIT_SECONDS=1800
readonly PEER_WAIT_SECONDS=300
readonly POLL_SECONDS=6
bn_url="$(r_url "$R_BN_HTTP_PORT")" bn2_url="$(r_url "$R_BN2_HTTP_PORT")"

# start_bn <container suffix> <http port> <p2p port> <quic port> <el auth port> [P2P flags...]
start_bn() {
  local name="$1" http="$2" p2p="$3" quic="$4" auth="$5" dir="$REHEARSAL_DIR/$1"
  shift 5
  r_running "$name" && { log "$name already runs"; return; }
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$dir"
  r_remove_stopped "$name"
  r_container "$name" "$LIGHTHOUSE_IMAGE" --stop-timeout "$CL_STOP_TIMEOUT_SECONDS" -v "$dir:/data" \
    -v "$CC_DIR:/cc:ro" -v "$REHEARSAL_SECRETS_DIR/jwt.hex:/secrets/jwt.hex:ro" -- \
    lighthouse bn --testnet-dir /cc --datadir /data \
    --execution-endpoint "http://127.0.0.1:$auth" --execution-jwt /secrets/jwt.hex \
    --prune-payloads=false --supernode \
    --port "$p2p" --quic-port "$quic" --disable-upnp --disable-enr-auto-update \
    --http --http-address 127.0.0.1 --http-port "$http" "$@"
}

readonly LOOPBACK_P2P=(--listen-address 127.0.0.1 --disable-discovery --enr-address 127.0.0.1)

bn_up() { bn_get "$1" /eth/v1/node/identity > /dev/null 2>&1; }
bn_peer_id() { bn_get "$1" /eth/v1/node/identity | json_get data.peer_id; }

start_bn1() {
  start_bn bn "$R_BN_HTTP_PORT" "$R_BN_P2P_PORT" "$R_BN_QUIC_PORT" "$R_EL117_AUTH_PORT" "${LOOPBACK_P2P[@]}"
}

# start_bn2 loopback | <host IPv4> : bn-b always dials bn over loopback. With a host address (gate
# G12 only) it has the flags of plan 4.7 item 7: discovery on and an ENR with that address, TCP and
# UDP on the same port, no QUIC. The firewall still decides who reaches it.
start_bn2() {
  local id="<peer id of bn>" net=("${LOOPBACK_P2P[@]}")
  [[ "$1" == loopback ]] || net=(--listen-address 0.0.0.0 --enr-address "$1" --disable-quic)
  if ((!DRY_RUN)); then
    wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn API" bn_up "$bn_url"
    id="$(bn_peer_id "$bn_url")"
  fi
  start_bn bn-b "$R_BN2_HTTP_PORT" "$R_BN2_P2P_PORT" "$R_BN2_QUIC_PORT" "$R_EL117B_AUTH_PORT" \
    "${net[@]}" --boot-nodes "/ip4/127.0.0.1/tcp/$R_BN_P2P_PORT/p2p/$id" --trusted-peers "$id"
}

peer_count() { bn_get "$1" /eth/v1/node/peer_count | json_get data.connected; }
bns_peered() { [[ "$(peer_count "$bn_url")" == 1 && "$(peer_count "$bn2_url")" == 1 ]]; }

wait_bns_peered() {
  wait_until "$PEER_WAIT_SECONDS" "$POLL_SECONDS" "bn and bn-b peered" bns_peered
  check_bn_peers
  log "bn and bn-b peered with each other on loopback, and with nothing else"
}
