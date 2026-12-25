#!/usr/bin/env bash
# geth 1.10.26 on the rehearsal's isolated copy, mining to the throwaway key: rehearsal-setup.sh starts it
# before the freeze, rollback-rehearsal.sh after the PoS steps. Source it after lib.sh; do not run it.
# shellcheck disable=SC2034 # the constants are also read by the scripts that source this file

readonly COPY_DIR="$REHEARSAL_DIR/el110"
readonly STOP_TIMEOUT_SECONDS=120
readonly RPC_WAIT_SECONDS=600
readonly POLL_SECONDS=5

el110_up() { [[ "$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

# start_el110 [<more geth arguments>...]
start_el110() {
  r_running el110 && { log "geth 1.10.26 on the copy already runs"; return; }
  r_remove_stopped el110
  r_container el110 "$GETH110_IMAGE" --stop-timeout "$STOP_TIMEOUT_SECONDS" -v "$COPY_DIR:/data" -- \
    --datadir /data --networkid 1912 --syncmode full \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$R_EL110_P2P_PORT" \
    --http --http.addr 127.0.0.1 --http.port "$R_EL110_HTTP_PORT" --http.api eth,net,web3,txpool,debug \
    --authrpc.addr 127.0.0.1 --authrpc.port "$R_EL110_AUTH_PORT" \
    --mine --miner.threads "$R_MINER_THREADS" --miner.etherbase "$(throwaway_address)" \
    --ethash.dagdir /data/ethash "$@"
  ((DRY_RUN)) && return
  wait_until "$RPC_WAIT_SECONDS" "$POLL_SECONDS" "geth 1.10.26 RPC" el110_up
  check_rehearsal_containers
  log "geth 1.10.26 on the copy at block $(hex_to_dec "$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_blockNumber)"), 0 peers"
}
