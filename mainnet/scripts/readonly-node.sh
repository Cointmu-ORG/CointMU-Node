#!/usr/bin/env bash
# Isolated read-only node at N (migration plan 4.2 step 9 and 4.2.1, gate G10) for Rehearsal 1:
# geth 1.10.26 on its own copy of the frozen datadir, --nodiscover --maxpeers 0, loopback only, no
# mining, no accounts, --http.api eth,net,web3 and --rpc.txfeecap 1e-18, so every send with a fee
# is refused and nothing in its pool can ever be mined. Ends with check-readonly.sh.
#   readonly-node.sh [--dry-run] --rehearsal
# Production (freeze step 9: srv-a's datadir, gateways) comes with the Rehearsal 2 scripts.
# Idempotent: an existing copy is reused, a running node is only checked.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly RO_DIR="$REHEARSAL_DIR/ro"
readonly FROZEN_DIR="$REHEARSAL_DIR/el110"
readonly STOP_TIMEOUT_SECONDS=120
readonly RPC_WAIT_SECONDS=600
readonly POLL_SECONDS=5
# The fee cap in ether: any non-zero fee exceeds it (plan 4.2.1, rule R18).
readonly TX_FEE_CAP=1e-18

rehearsal=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal" ;;
  esac
done
((rehearsal)) || die "production read-only node (freeze step 9) is not in this script yet; use --rehearsal"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
[[ -s "$REHEARSAL_DIR/state/freeze.json" ]] || dry_without "$REHEARSAL_DIR/state/freeze.json" freeze.sh ||
  die "no freeze.json: run freeze.sh --rehearsal first"
! r_running el110 || die "geth 1.10.26 on the copy still runs: the copy is not frozen"

copy_frozen() {
  [[ -e "$RO_DIR/.copied" ]] && { log "read-only copy exists"; return; }
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$RO_DIR" "$RO_DIR/geth"
  run rsync -a --delete --exclude LOCK "$FROZEN_DIR/geth/chaindata/" "$RO_DIR/geth/chaindata/"
  run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$RO_DIR"
  run touch "$RO_DIR/.copied"
}

ro_up() { [[ "$(rpc "$(r_url "$R_RO_HTTP_PORT")" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

start_ro() {
  r_running ro && { log "read-only node already runs"; return; }
  r_remove_stopped ro
  r_container ro "$GETH110_IMAGE" --stop-timeout "$STOP_TIMEOUT_SECONDS" -v "$RO_DIR:/data" -- \
    --datadir /data --networkid 1912 --syncmode full \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$R_RO_P2P_PORT" \
    --http --http.addr 127.0.0.1 --http.port "$R_RO_HTTP_PORT" --http.api eth,net,web3 --http.vhosts localhost \
    --authrpc.addr 127.0.0.1 --authrpc.port "$R_RO_AUTH_PORT" --rpc.txfeecap "$TX_FEE_CAP"
  ((DRY_RUN)) && return
  wait_until "$RPC_WAIT_SECONDS" "$POLL_SECONDS" "read-only node RPC" ro_up
}

step copy-frozen copy_frozen
step start-readonly start_ro
((DRY_RUN)) || "$MAINNET_DIR/scripts/check-readonly.sh" --rehearsal
