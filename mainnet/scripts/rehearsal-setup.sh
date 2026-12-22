#!/usr/bin/env bash
# Rehearsal setup on srv-c (migration plan section 5). REHEARSAL ONLY: refuses on any other host.
# Each step is idempotent; a finished step is skipped on the next run.
#
#   rehearsal-setup.sh [--dry-run]
#     1. pinned images pulled          2. rehearsal user and dirs
#     3. firewall (host/rehearsal-fw.sh apply + check)
#     4. production miner stopped (R11); it stays stopped until rehearsal-wipe.sh --restart-prod-miner
#     5. the copy: production node soft-stopped, node-data/geth/chaindata copied, node started
#        again (restarted also when the copy fails). Node key and peer lists are never copied.
#     6. throwaway key (root-only mnemonic) and the rehearsal deposits.env
#     7. geth 1.10.26 on the copy: --nodiscover --maxpeers 0, loopback only, mining to the
#        throwaway key, so the rehearsal transactions get blocks
#
#   rehearsal-setup.sh [--dry-run] --deployer-tx <file>
#     Submits the ONE deployer transaction of the rehearsal (rule R5) to the isolated copy only:
#     a transfer of R_DEPLOYER_TRANSFER_WEI (2,018 CMU) to the throwaway key, signed by the
#     maintainers in their own wallet and NOT broadcast anywhere. Refuses a second one. Prints the
#     nonce the maintainers must reuse for the self-transaction on real 1912 after the rehearsal.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly COPY_DIR="$REHEARSAL_DIR/el110"
readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly STOP_TIMEOUT_SECONDS=120
readonly RPC_WAIT_SECONDS=600
readonly MINE_WAIT_SECONDS=3600
readonly POLL_SECONDS=5
# The deployer's funding must be this deep on 1912 before the copy, so no reorg can drop it.
readonly FUNDING_DEPTH_BLOCKS=64

deployer_tx=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --deployer-tx) deployer_tx="${2:?--deployer-tx needs a file}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] [--deployer-tx <file>]" ;;
  esac
done
require_root
require_rehearsal_host
require_set PROD_USER PROD_PATH PROD_DIR PROD_NODE_APP PROD_NODE_DATADIR PROD_MINER_APP PROD_GETH_BIN \
  PROD_P2P_PORTS DEPLOYER_ADDRESS
require_address DEPLOYER_ADDRESS
[[ "$REHEARSAL_DIR" != "$PROD_DIR"* && "$PROD_DIR" != "$REHEARSAL_DIR"* ]] ||
  die "REHEARSAL_DIR and PROD_DIR overlap"
start_run_log "$REHEARSAL_LOG_DIR"

# Before anything of production is stopped: PM2 must answer, or it could not be started again.
check_prod_pm2() {
  [[ $EUID -eq 0 ]] || return 0 # --dry-run without root cannot become PROD_USER
  local apps
  apps="$(prod_apps)" || die "PM2 of $PROD_USER does not answer: check PROD_PATH in host.env (node and pm2 dirs)"
  [[ " $apps " == *" $PROD_NODE_APP="* && " $apps " == *" $PROD_MINER_APP="* ]] ||
    die "PM2 of $PROD_USER lacks $PROD_NODE_APP or $PROD_MINER_APP ($apps)"
  log "production PM2: $apps"
}

pull_images() {
  local image
  for image in "$GETH110_IMAGE" "$GETH_IMAGE" "$LIGHTHOUSE_IMAGE" "$GENESIS_IMAGE" "$FOUNDRY_IMAGE"; do
    docker image inspect "$image" > /dev/null 2>&1 || run docker pull -q "$image"
  done
}

make_user_and_dirs() {
  id "$REHEARSAL_USER" > /dev/null 2>&1 ||
    run useradd --system --no-create-home --shell /usr/sbin/nologin "$REHEARSAL_USER"
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$REHEARSAL_DIR" "$COPY_DIR"
  run install -d -m 700 "$STATE_DIR" "$REHEARSAL_SECRETS_DIR"
}

firewall() {
  if ((DRY_RUN)); then
    "$MAINNET_DIR/host/rehearsal-fw.sh" --dry-run apply
    return
  fi
  "$MAINNET_DIR/host/rehearsal-fw.sh" apply
  "$MAINNET_DIR/host/rehearsal-fw.sh" check
}

stop_prod_miner() {
  [[ -e "$STATE_DIR/prod-miner.stopped" ]] && { log "production miner already stopped by this rehearsal"; return; }
  run as_prod "cd '$PROD_DIR' && ./soft-shutdown.sh '$PROD_MINER_APP'"
  run touch "$STATE_DIR/prod-miner.stopped"
}

at_least() { python3 -I -c 'import sys; sys.exit(int(sys.argv[1]) < int(sys.argv[2]))' "$1" "$2"; }

# The copy must hold the deployer's balance (R5): read from the production node before it is stopped.
check_deployer_funded() {
  [[ -e "$STATE_DIR/copy.done" ]] && return
  [[ $EUID -eq 0 ]] || return 0 # --dry-run without root cannot reach the production IPC
  local balance
  balance="$(as_prod "'$PROD_GETH_BIN' attach --exec 'eth.getBalance(\"$DEPLOYER_ADDRESS\", eth.blockNumber - $FUNDING_DEPTH_BLOCKS).toFixed()' '$PROD_DIR/$PROD_NODE_DATADIR/geth.ipc'" | tr -d '"')"
  [[ "$balance" =~ ^[0-9]+$ ]] || die "cannot read the deployer's balance from the production node: '$balance'"
  at_least "$balance" "$R_DEPLOYER_TRANSFER_WEI" ||
    die "deployer $DEPLOYER_ADDRESS holds $balance wei $FUNDING_DEPTH_BLOCKS blocks below the head, needs more than $R_DEPLOYER_TRANSFER_WEI"
  log "deployer $DEPLOYER_ADDRESS holds $balance wei, $FUNDING_DEPTH_BLOCKS blocks deep"
}

# On the copy: the balance is there, and the nonce the maintainers must sign with.
report_deployer_on_copy() {
  local url balance
  url="$(r_url "$R_EL110_HTTP_PORT")"
  [[ ! -s "$STATE_DIR/deployer-tx.hash" ]] || return 0
  balance="$(hex_to_dec "$(rpc "$url" eth_getBalance "[\"$DEPLOYER_ADDRESS\",\"latest\"]")")"
  at_least "$balance" "$R_DEPLOYER_TRANSFER_WEI" || die "the copy lacks the deployer's funding ($balance wei): take it again"
  log "TO SIGN (not broadcast): from $DEPLOYER_ADDRESS to $(throwaway_address)," \
    "value $R_DEPLOYER_TRANSFER_WEI wei = $(dec_to_hex "$R_DEPLOYER_TRANSFER_WEI"), nonce $(hex_to_dec "$(rpc "$url" eth_getTransactionCount "[\"$DEPLOYER_ADDRESS\",\"latest\"]")"), chain id 1912"
}

restart_prod_node() {
  as_prod "pm2 start '$PROD_NODE_APP' > /dev/null" || { log "CRITICAL: production node did not start: pm2 start $PROD_NODE_APP as $PROD_USER"; return 1; }
  log "production node $PROD_NODE_APP started again"
}

take_copy() {
  [[ -e "$STATE_DIR/copy.done" ]] && { log "copy exists: $(cat "$STATE_DIR/copy.done")"; return; }
  local src="$PROD_DIR/$PROD_NODE_DATADIR" head
  ((DRY_RUN && EUID != 0)) || [[ -d "$src/geth/chaindata" ]] || die "no chaindata in $src"
  head="$(as_prod "'$PROD_GETH_BIN' attach --exec eth.blockNumber '$src/geth.ipc'" 2> /dev/null || echo unknown)"
  log "production node head before the copy: $head"
  ((DRY_RUN)) && { log "DRY-RUN: soft-stop $PROD_NODE_APP, rsync $src/geth/chaindata, start it again"; return; }
  as_prod "cd '$PROD_DIR' && ./soft-shutdown.sh '$PROD_NODE_APP'" || { restart_prod_node; die "soft stop not clean; copy not taken"; }
  trap 'restart_prod_node' EXIT
  # rsync creates only the last directory of the target.
  install -d -m 750 "$COPY_DIR/geth"
  rsync -a --delete --exclude LOCK "$src/geth/chaindata/" "$COPY_DIR/geth/chaindata/"
  restart_prod_node
  trap - EXIT
  chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$COPY_DIR"
  printf 'taken %s from %s at production head %s\n' "$(date -u +%FT%TZ)" "$src" "$head" > "$STATE_DIR/copy.done"
}

new_mnemonic() {
  docker run --rm --network none --entrypoint cast "$FOUNDRY_IMAGE" \
    wallet new-mnemonic --words 24 --accounts 1 --json | json_get data.mnemonic
}

throwaway_key() {
  local key="$REHEARSAL_SECRETS_DIR/throwaway-mnemonic.txt" address
  if [[ ! -s "$key" ]]; then
    ((DRY_RUN)) && { log "DRY-RUN: create throwaway mnemonic $key"; return; }
    (umask 077 && new_mnemonic > "$key")
  fi
  address="$(cast_run wallet address --mnemonic /secrets/throwaway-mnemonic.txt --mnemonic-index 0)"
  printf '%s\n' "$address" > "$REHEARSAL_SECRETS_DIR/throwaway-address.txt"
  printf 'WITHDRAWAL_ADDRESS=%s\nDEPOSIT_FUNDERS="%s"\n' "$address" "$address" > "$STATE_DIR/deposits.env"
  log "throwaway key $address (rehearsal deposits.env written)"
}

el110_up() { [[ "$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

start_el110() {
  r_running el110 && { log "geth 1.10.26 on the copy already runs"; return; }
  r_remove_stopped el110
  r_container el110 "$GETH110_IMAGE" --stop-timeout "$STOP_TIMEOUT_SECONDS" -v "$COPY_DIR:/data" -- \
    --datadir /data --networkid 1912 --syncmode full \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$R_EL110_P2P_PORT" \
    --http --http.addr 127.0.0.1 --http.port "$R_EL110_HTTP_PORT" --http.api eth,net,web3,txpool,debug \
    --authrpc.addr 127.0.0.1 --authrpc.port "$R_EL110_AUTH_PORT" \
    --mine --miner.threads "$R_MINER_THREADS" --miner.etherbase "$(throwaway_address)" \
    --ethash.dagdir /data/ethash
  ((DRY_RUN)) && return
  wait_until "$RPC_WAIT_SECONDS" "$POLL_SECONDS" "geth 1.10.26 RPC" el110_up
  check_rehearsal_containers
  log "geth 1.10.26 on the copy at block $(hex_to_dec "$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_blockNumber)"), 0 peers"
}

receipt_ok() {
  local receipt
  receipt="$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_getTransactionReceipt "[\"$1\"]")" || return 1
  [[ "$receipt" != null ]] || return 1
  [[ "$(json_get status <<< "$receipt")" == 0x1 ]] || die "transaction $1 mined but reverted"
}

# The node decodes the transaction for us; on a mismatch the rehearsal stops and the deployer
# nonce must still be burnt on real 1912.
check_deployer_tx() {
  local tx from to value
  tx="$(rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_getTransactionByHash "[\"$1\"]")"
  from="$(json_get from <<< "$tx")" to="$(json_get to <<< "$tx")" value="$(json_get value <<< "$tx")"
  [[ "${from,,}" == "${DEPLOYER_ADDRESS,,}" && "${to,,}" == "$(throwaway_address | tr 'A-F' 'a-f')" &&
    "$(hex_to_dec "$value")" == "$R_DEPLOYER_TRANSFER_WEI" ]] ||
    die "deployer transaction is not the expected transfer (from $from to $to value $value): stop the rehearsal"
  hex_to_dec "$(json_get nonce <<< "$tx")" > "$STATE_DIR/deployer-nonce"
}

submit_deployer_tx() {
  local raw hash sent
  [[ -s "$deployer_tx" ]] || die "$deployer_tx is empty or missing"
  raw="$(tr -d ' \n' < "$deployer_tx")"
  [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]] || die "$deployer_tx does not hold one 0x-hex raw transaction"
  hash="$(python3 -I "$PY_DIR/ethcodec.py" keccak "$raw")"
  if [[ -s "$STATE_DIR/deployer-tx.hash" ]]; then
    sent="$(cat "$STATE_DIR/deployer-tx.hash")"
    [[ "$sent" == "$hash" ]] || die "a different deployer transaction ($sent) was already used: rule R5 allows one"
    log "deployer transaction $hash already submitted"
  else
    ((DRY_RUN)) && { log "DRY-RUN: eth_sendRawTransaction $hash to the copy only"; exit 0; }
    el110_up || die "geth 1.10.26 on the copy is not running: run $0 first"
    check_rehearsal_containers
    install -m 600 "$deployer_tx" "$REHEARSAL_SECRETS_DIR/deployer-tx.hex"
    printf '%s\n' "$hash" > "$STATE_DIR/deployer-tx.hash"
    rpc "$(r_url "$R_EL110_HTTP_PORT")" eth_sendRawTransaction "[\"$raw\"]" > /dev/null ||
      die "the copy refused the deployer transaction"
  fi
  wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "deployer transaction mined" receipt_ok "$hash"
  check_deployer_tx "$hash"
  log "deployer transfer mined on the copy. AFTER THE REHEARSAL the maintainers send one" \
    "self-transaction from $DEPLOYER_ADDRESS with nonce $(cat "$STATE_DIR/deployer-nonce") on real 1912 (R5)"
}

if [[ -n "$deployer_tx" ]]; then
  step deployer-tx submit_deployer_tx
  exit 0
fi
step prod-pm2 check_prod_pm2
step pull-images pull_images
step user-and-dirs make_user_and_dirs
step firewall firewall
step deployer-funded check_deployer_funded
step stop-prod-miner stop_prod_miner
step copy take_copy
step throwaway-key throwaway_key
step start-el110 start_el110
((DRY_RUN)) || step deployer-on-copy report_deployer_on_copy
log "setup done. Next: the maintainers sign the deployer transfer offline; then $0 --deployer-tx <file>"
