#!/usr/bin/env bash
# Isolated read-only node at N (migration plan 4.2 step 9 and 4.2.1, gate G10): geth 1.10.26 on its
# own copy of the frozen datadir, without any P2P (no listener, no dialling, no discovery), RPC on
# loopback only, no mining, no accounts, --http.api eth,net,web3 and --rpc.txfeecap 1e-18, so every
# send with a fee is refused and nothing in its pool can ever be mined. Ends with check-readonly.sh.
#   readonly-node.sh [--dry-run] --rehearsal
#   readonly-node.sh [--dry-run] --production
#       srv-a only, after `freeze.sh --production stop`. Then `host/gateway.sh readonly` on every
#       server. Restarts after a reboot. --remove at the relaunch deletes the node and its data.
#   readonly-node.sh [--dry-run] --production --remove
# Idempotent: an existing copy is reused, a running node is only checked.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"

readonly USAGE="usage: $0 [--dry-run] --rehearsal | --production [--remove]"
readonly STOP_TIMEOUT_SECONDS=120
readonly RPC_WAIT_SECONDS=600
readonly POLL_SECONDS=5
# The fee cap in ether: any non-zero fee exceeds it (plan 4.2.1, rule R18).
readonly TX_FEE_CAP=1e-18
readonly PRODUCTION_LABEL=srv-a

mode="" remove=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) mode=rehearsal ;;
    --production) mode=production ;;
    --remove) remove=1 ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$mode" && ("$mode" == production || "$remove" == 0) ]] || die "$USAGE"
require_root
if [[ "$mode" == rehearsal ]]; then
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  ro_dir="$REHEARSAL_DIR/ro" frozen_dir="$REHEARSAL_DIR/el110" state_dir="$REHEARSAL_DIR/state" user="$REHEARSAL_USER"
  container="${R_CONTAINER_PREFIX}ro" http_port="$R_RO_HTTP_PORT" auth_port="$R_RO_AUTH_PORT" restart=no
  [[ -s "$state_dir/freeze.json" ]] || dry_without "$state_dir/freeze.json" freeze.sh ||
    die "no freeze.json: run freeze.sh --rehearsal first"
  ! r_running el110 || die "geth 1.10.26 on the copy still runs: the copy is not frozen"
else
  require_set PROD_USER PROD_DIR PROD_NODE_DATADIR
  [[ "$SERVER_LABEL" == "$PRODUCTION_LABEL" ]] || die "the read-only node runs on $PRODUCTION_LABEL only, this is $SERVER_LABEL"
  start_run_log "$MAINNET_LOG_DIR"
  ro_dir="$READONLY_DIR" frozen_dir="$PROD_DIR/$PROD_NODE_DATADIR" state_dir="$MAINNET_STATE_DIR" user="$READONLY_USER"
  container="$READONLY_CONTAINER" http_port="$READONLY_HTTP_PORT" auth_port="$READONLY_AUTH_PORT" restart=unless-stopped
fi

remove_node() {
  docker inspect "$container" > /dev/null 2>&1 && run docker rm -f "$container" > /dev/null
  run rm -rf --one-file-system -- "$ro_dir"
  if id "$user" > /dev/null 2>&1; then run userdel "$user"; fi
  log "read-only node and its data removed"
}
if ((remove)); then
  step remove-readonly remove_node
  exit 0
fi
if [[ "$mode" == production ]] && ((!DRY_RUN)); then
  [[ -e "$state_dir/freeze-steps/stop" && -s "$state_dir/freeze.json" && -s "$state_dir/balances-N.json" ]] ||
    die "not frozen yet: freeze.sh --production record and stop come first"
  ! prod_geth_running || die "geth of $PROD_USER runs: a copy of a running database is not usable"
fi

copy_frozen() {
  [[ -e "$ro_dir/.copied" ]] && { log "read-only copy exists"; return; }
  if [[ "$mode" == production ]] && ! id "$user" > /dev/null 2>&1; then
    run useradd --system --no-create-home --shell /usr/sbin/nologin "$user"
  fi
  run install -d -m 750 "$ro_dir" "$ro_dir/geth"
  # Only the chain data: no node key, no static peers, no keystore.
  run rsync -a --delete --exclude LOCK "$frozen_dir/geth/chaindata/" "$ro_dir/geth/chaindata/"
  ((DRY_RUN)) || no_p2p_config > "$ro_dir/no-p2p.toml"
  run chown -R "$user:$user" "$ro_dir"
  run touch "$ro_dir/.copied"
}

ro_up() { [[ "$(rpc "$(r_url "$http_port")" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }
ro_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$container" 2> /dev/null)" == true ]]; }
id_or_name() { id "$1" "$user" 2> /dev/null || { ((DRY_RUN)) && echo "$user"; }; }

start_ro() {
  ro_running && { log "read-only node already runs"; return; }
  ((DRY_RUN)) || docker rm "$container" > /dev/null 2>&1 || true
  run docker run -d --name "$container" --user "$(id_or_name -u):$(id_or_name -g)" --network host --restart "$restart" \
    --log-opt max-size=50m --log-opt max-file=5 --stop-timeout "$STOP_TIMEOUT_SECONDS" -v "$ro_dir:/data" "$GETH110_IMAGE" \
    --config /data/no-p2p.toml --datadir /data --networkid 1912 --syncmode full \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 \
    --http --http.addr 127.0.0.1 --http.port "$http_port" --http.api eth,net,web3 --http.vhosts localhost \
    --authrpc.addr 127.0.0.1 --authrpc.port "$auth_port" --rpc.txfeecap "$TX_FEE_CAP" > /dev/null
  ((DRY_RUN)) && return
  wait_until "$RPC_WAIT_SECONDS" "$POLL_SECONDS" "read-only node RPC" ro_up
}

step copy-frozen copy_frozen
step start-readonly start_ro
((DRY_RUN)) || "$MAINNET_DIR/scripts/check-readonly.sh" "--$mode"
