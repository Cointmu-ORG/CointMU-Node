#!/usr/bin/env bash
# The production freeze (migration plan 4.2 steps 1 to 8), one step per call, on every server.
# Run it as `freeze.sh --production <step>`. Each step refuses until the one before it is done here.
# Servers do not talk to each other: the runbook in mainnet/README.md says when all three must have
# finished a step, and which files the maintainers copy between them.
#   check --offline-key-backup-done --deployer-nonce <n> <deposit files>...
#               guard OK, 63 deposits verified, the deployer's next nonce is <n>, nothing pending
#   gateway     RPC front answers the migration error (host/gateway.sh)
#   close-p2p   firewall on, outside peers dropped, every geth checked, H3 recorded
#   stop-miner [--accept-pending]   mining and the miner app stopped, H4 recorded
#   head        waits 2 minutes, then writes head-<server>.json; the head must not move
#   agree <head file>...   the three head files: same block and hash, N = H4, and only server
#               etherbases from H3+1 to N. Writes n.json. It never sets a node back itself
#   record <deposit files>... [<0x sample address>...]   validators.txt, freeze.json, balances-N.json
#   stop        every geth stopped cleanly and saved as stopped in PM2, so a reboot starts none
# --dry-run only reads: for Rehearsal 2 on the production servers. It needs no earlier step.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"

readonly USAGE="usage: freeze.sh [--dry-run] --production check|gateway|close-p2p|stop-miner|head|agree|record|stop [arguments]"
readonly STEPS=(check gateway close-p2p stop-miner head agree record stop)
readonly FREEZE_SETTLE_SECONDS=120
readonly PEER_WAIT_SECONDS=120
readonly POLL_SECONDS=5
readonly DRY_RUN_ETHERBASE_BLOCKS=1000
readonly DONE_DIR="$MAINNET_STATE_DIR/freeze-steps"

action="" nonce="" keys_backed_up=0 accept_pending=0 files=() addresses=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --offline-key-backup-done) keys_backed_up=1; shift ;;
    --accept-pending) accept_pending=1; shift ;;
    --deployer-nonce) nonce="${2:?}"; shift 2 ;;
    -*) die "$USAGE" ;;
    0x*) addresses+=("$1"); shift ;;
    *) if [[ -z "$action" ]]; then action="$1"; else files+=("$1"); fi; shift ;;
  esac
done
[[ " ${STEPS[*]} " == *" $action "* && -n "$action" ]] || die "$USAGE"
require_root
require_set PROD_USER PROD_DIR PROD_GETH_BIN PROD_NODE_APP PROD_NODE_DATADIR PROD_MINER_APP PROD_MINER_DATADIR MESH_SERVERS SERVER_ETHERBASES
start_run_log "$MAINNET_LOG_DIR"

# attach <datadir> <javascript without single quotes> : over the local IPC of that geth process.
attach() { as_prod "'$PROD_GETH_BIN' attach --exec '$2' '$PROD_DIR/$1/geth.ipc'"; }

is_online() { [[ " $(prod_apps) " == *" $1=online "* ]]; }

# running_datadirs : the datadirs whose geth should answer now.
running_datadirs() {
  echo "$PROD_NODE_DATADIR"
  if is_online "$PROD_MINER_APP"; then echo "$PROD_MINER_DATADIR"; fi
}

require_previous_step() {
  local step previous=""
  ((DRY_RUN)) && return
  for step in "${STEPS[@]}"; do
    [[ "$step" != "$action" ]] || break
    previous="$step"
  done
  [[ -z "$previous" || -e "$DONE_DIR/$previous" ]] || die "step '$previous' is not done on this server"
}

load_deposit_env() {
  # shellcheck source=/dev/null
  source "$MAINNET_STATE_DIR/deposit-contract.env" || die "no deposit-contract.env in $MAINNET_STATE_DIR"
  # shellcheck source=../config/deposits.env.example
  source "$CONFIG_DIR/deposits.env" || die "$CONFIG_DIR/deposits.env missing"
}

do_check() {
  ((keys_backed_up)) || die "back up the key files offline first (list: backup.sh keys), then add --offline-key-backup-done"
  require_set nonce GUARD_ENV DEPLOYER_ADDRESS
  source "$MAINNET_DIR/scripts/lib-batch.sh"
  require_chain_1912 "$PROD_RPC_URL"
  GUARD_ENV="$GUARD_ENV" "$MAINNET_DIR/guard/guard-keyless.sh" --no-post || die "keyless-sender guard not OK (plan 4.5.1)"
  require_next_nonce "$PROD_RPC_URL" "$DEPLOYER_ADDRESS" "$nonce"
  "$MAINNET_DIR/scripts/verify-deposits.sh" --dry-run --rpc "$PROD_RPC_URL" \
    --contract-env "$MAINNET_STATE_DIR/deposit-contract.env" "${files[@]}"
}

do_gateway() {
  if ((DRY_RUN)); then "$MAINNET_DIR/host/gateway.sh" --dry-run maintenance; else "$MAINNET_DIR/host/gateway.sh" maintenance; fi
}

# outside_peers <datadir> : enodes of its peers that are not a server process. Fails when geth
# does not answer, so an unreadable peer list never counts as empty.
outside_peers() {
  local listed
  listed="$(attach "$1" 'admin.peers.map(function(p){return p.network.remoteAddress+" "+p.enode}).join("\n")')" || return 1
  python3 -I "$PY_DIR/freeze_checks.py" outside-peers --mesh "$MESH_SERVERS" <<< "$listed"
}

drop_outside_peers() {
  local datadir enode outside clean=0
  for datadir in $(running_datadirs); do
    outside="$(outside_peers "$datadir")" || die "cannot read the peers of $datadir"
    while read -r enode; do
      [[ -n "$enode" ]] || continue
      clean=1
      log "$datadir: outside peer $enode"
      # The enode comes from the network: only its plain form may enter the shell and geth's console.
      [[ "$enode" =~ ^enode://[0-9a-f]{128}@[][0-9a-fA-F.:]+(\?discport=[0-9]+)?$ ]] || die "unexpected enode, not passed on"
      run attach "$datadir" "admin.removePeer(\"$enode\")" > /dev/null
    done <<< "$outside"
  done
  return "$clean"
}

do_close_p2p() {
  if ((DRY_RUN)); then
    "$MAINNET_DIR/host/p2p-fw.sh" --dry-run apply
    drop_outside_peers || true
    local head
    head="$(head_block "$PROD_RPC_URL")"
    python3 -I "$PY_DIR/freeze_checks.py" etherbases --rpc "$PROD_RPC_URL" --from $((head - DRY_RUN_ETHERBASE_BLOCKS + 1)) \
      --to "$head" --allowed "$SERVER_ETHERBASES" || log "outside miners are still active: expected before the freeze, not after"
    return
  fi
  "$MAINNET_DIR/host/p2p-fw.sh" apply
  wait_until "$PEER_WAIT_SECONDS" "$POLL_SECONDS" "outside peers to be gone" drop_outside_peers ||
    die "an outside peer is still connected"
  head_block "$PROD_RPC_URL" > "$DONE_DIR/h3"
  log "H3 = $(cat "$DONE_DIR/h3"): only server processes are peers"
}

do_stop_miner() {
  local datadir pending
  for datadir in $(running_datadirs); do
    pending="$(attach "$datadir" 'txpool.status.pending')" || die "cannot read the pool of $datadir"
    [[ "$pending" =~ ^[0-9]+$ ]] || die "unexpected pool answer of $datadir: $pending"
    ((pending == 0 || accept_pending || DRY_RUN)) ||
      die "$datadir has $pending pending transaction(s): wait for the next blocks, or accept their loss with --accept-pending"
    log "$datadir: $pending pending transaction(s)"
  done
  if ((DRY_RUN)); then log "DRY-RUN: miner.stop() and soft-shutdown of $PROD_MINER_APP"; return; fi
  if is_online "$PROD_MINER_APP"; then
    attach "$PROD_MINER_DATADIR" 'miner.stop()' > /dev/null
    as_prod "cd '$PROD_DIR' && ./soft-shutdown.sh '$PROD_MINER_APP'" || die "$PROD_MINER_APP did not stop cleanly"
  fi
  [[ "$(attach "$PROD_NODE_DATADIR" 'eth.mining')" == false ]] || die "$PROD_NODE_APP mines too"
  head_block "$PROD_RPC_URL" > "$DONE_DIR/h4"
  log "H4 = $(cat "$DONE_DIR/h4"): this server mines no more"
}

do_head() {
  local first last hash
  if ((DRY_RUN)); then log "DRY-RUN: head $(head_block "$PROD_RPC_URL"), wait ${FREEZE_SETTLE_SECONDS}s, read it again"; return; fi
  "$MAINNET_DIR/host/p2p-fw.sh" check
  first="$(head_block "$PROD_RPC_URL")"
  sleep "$FREEZE_SETTLE_SECONDS"
  last="$(head_block "$PROD_RPC_URL")"
  [[ "$first" == "$last" ]] || die "the head moved from $first to $last: a miner still runs or an outside path is open"
  hash="$(block_hash "$PROD_RPC_URL" "$last")"
  printf '{"server": "%s", "h3": %s, "h4": %s, "head": %s, "hash": "%s"}\n' \
    "$SERVER_LABEL" "$(cat "$DONE_DIR/h3")" "$(cat "$DONE_DIR/h4")" "$last" "$hash" | tee "$MAINNET_STATE_DIR/head-$SERVER_LABEL.json"
}

do_agree() {
  local n h3 agreed
  if ((DRY_RUN)); then log "DRY-RUN: compare the three head files, check the etherbases, write n.json"; return; fi
  ((${#files[@]} == 3)) || die "give the three servers' head files"
  agreed="$(python3 -I "$PY_DIR/freeze_checks.py" agree "${files[@]}")" || die "no common N: do not go on (plan 4.2 step 5)"
  n="$(json_get block <<< "$agreed")" h3="$(json_get h3 <<< "$agreed")"
  [[ "$(head_block "$PROD_RPC_URL")" == "$n" && "$(block_hash "$PROD_RPC_URL" "$n")" == "$(json_get hash <<< "$agreed")" ]] ||
    die "this server is not at the agreed block any more"
  python3 -I "$PY_DIR/freeze_checks.py" etherbases --rpc "$PROD_RPC_URL" --from $((h3 + 1)) --to "$n" --allowed "$SERVER_ETHERBASES" ||
    die "an outside path was open after H3: find and close it, then the maintainers set every server back by hand (plan 4.2 step 5)"
  printf '%s\n' "$agreed" > "$MAINNET_STATE_DIR/n.json"
  log "N = $n, $(json_get hash <<< "$agreed")"
}

do_record() {
  local n
  if ((DRY_RUN)); then log "DRY-RUN: verify the deposits at N, write freeze.json and balances-N.json"; return; fi
  load_deposit_env
  n="$(json_get block < "$MAINNET_STATE_DIR/n.json")"
  [[ "$(block_hash "$PROD_RPC_URL" "$n")" == "$(json_get hash < "$MAINNET_STATE_DIR/n.json")" ]] || die "block $n here is not the agreed N"
  "$MAINNET_DIR/scripts/verify-deposits.sh" --rpc "$PROD_RPC_URL" --contract-env "$MAINNET_STATE_DIR/deposit-contract.env" --at "$n" "${files[@]}"
  write_freeze_json "$PROD_RPC_URL" "$n" "$MAINNET_STATE_DIR"
  # shellcheck disable=SC2086 # DEPOSIT_FUNDERS is a list
  write_balance_sample "$PROD_RPC_URL" "$n" "$MAINNET_STATE_DIR/balances-N.json" \
    "$DEPLOYER_ADDRESS" "$WITHDRAWAL_ADDRESS" $DEPOSIT_FUNDERS "$DEPOSIT_CONTRACT_ADDRESS" "${addresses[@]}"
}

# saved_apps : "<name>=<status>" of the PM2 dump that a reboot starts from; nothing else of it.
saved_apps() {
  as_prod 'cat .pm2/dump.pm2' | python3 -I -c '
import json, sys
print(" ".join(a["name"] + "=" + a["status"] for a in json.load(sys.stdin)))'
}

do_stop() {
  local app saved
  if ((DRY_RUN)); then log "DRY-RUN: soft-shutdown of $PROD_NODE_APP, save PM2, check that nothing starts at boot"; return; fi
  [[ "$(head_block "$PROD_RPC_URL")" == "$(json_get block < "$MAINNET_STATE_DIR/n.json")" ]] || die "the head is not N"
  as_prod "cd '$PROD_DIR' && ./soft-shutdown.sh '$PROD_NODE_APP'" || die "$PROD_NODE_APP did not stop cleanly (no 'Blockchain stopped')"
  ! prod_geth_running || die "a geth process of $PROD_USER still runs"
  # Twice: PM2 falls back to dump.pm2.bak, the save before, when the dump is broken.
  as_prod 'pm2 save --force && pm2 save --force' > /dev/null
  saved="$(saved_apps)"
  for app in "$PROD_NODE_APP" "$PROD_MINER_APP"; do
    [[ " $saved " == *" $app=stopped "* ]] || die "PM2 would start $app after a reboot ($saved)"
  done
  log "all geth stopped at N; PM2 starts none of them after a reboot"
}

# forget_later_steps : a repeated step makes everything after it out of date.
forget_later_steps() {
  local step later=0
  for step in "${STEPS[@]}"; do
    ((!later)) || rm -f "$DONE_DIR/$step"
    [[ "$step" != "$action" ]] || later=1
  done
}

require_previous_step
((DRY_RUN)) || install -d -m 755 "$MAINNET_STATE_DIR" "$DONE_DIR"
[[ "$action" == stop || ! -e "$DONE_DIR/stop" ]] || die "this server is frozen and stopped already"
((DRY_RUN)) || { rm -f "$DONE_DIR/$action"; forget_later_steps; }
step "freeze-$action" "do_${action//-/_}"
((DRY_RUN)) || touch "$DONE_DIR/$action"
