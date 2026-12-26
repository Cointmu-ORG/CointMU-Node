#!/usr/bin/env bash
# Rollback to PoW (migration plan 4.10), one step per call, on every server. Possible until the public
# relaunch; afterwards every step refuses. All three servers finish a step before any starts the next.
#   rollback.sh [--dry-run] --production <step>
#   check       frozen, both P2P firewalls on, the start scripts can take the pin. --dry-run also works
#               before the freeze: run it on every server in Rehearsal 2
#   stop-pos [--pos-txs-unreadable]   holds the validator client, removes the TLS gateway, lists sender and
#               nonce of every PoS transaction (pos-txs-<server>.json), stops and disables the PoS stack. Data stay
#   restore --backup <dir> [--from-archive]   verifies the archive first, then checks the frozen datadirs at
#               N without a network. --from-archive, only when that failed: chain data from the archive
#   start-node  the old geth, with the other two servers as its only peers
#   start-miner the old miner too; a reboot starts both again
#   pin-file    once block N+1 is deep enough: pin-<server>.json
#   pin <pin file>...   the three files name the same block N+1: both geth restart with it pinned
#               (--eth.requiredblocks). N is not enough: an outside fork can share N
#   nonces --signed <signed batch>... [--batch-dir <dir>] <pos-txs file>...
#               refuses until every sender of a PoS transaction, mined, pending or only signed, has used
#               its nonces on PoW: both chains have id 1912, so it could be sent again there. Writes
#               the unsigned self-transactions for that. Sends nothing
#   open        P2P and RPC open again; the records and the PoS stack of this attempt move to *rolled-back-<time>
#   rollback.sh [--dry-run] --rehearsal   srv-c's isolated copy (rollback-rehearsal.sh)
set -euo pipefail
if [[ " $* " == *" --rehearsal "* ]]; then exec "$(dirname "$0")/rollback-rehearsal.sh" "$@"; fi
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"
source "$(dirname "$0")/lib-prod.sh"
source "$(dirname "$0")/lib-steps.sh"
source "$(dirname "$0")/lib-pos.sh"
source "$(dirname "$0")/lib-batch.sh"

readonly USAGE="usage: rollback.sh [--dry-run] --production check|stop-pos|restore|start-node|start-miner|pin-file|pin|nonces|open [arguments] | --rehearsal"
readonly STEPS=(check stop-pos restore start-node start-miner pin-file pin nonces open)
readonly DONE_DIR="$MAINNET_STATE_DIR/rollback-steps"
readonly POS_UNIT_FILE=/etc/systemd/system/cointmu-geth@.service
readonly GETH_WAIT_SECONDS=300
readonly POLL_SECONDS=2
readonly SELF_TX_GAS=21000

action="" production=0 backup="" from_archive=0 unreadable=0 batch_dir="" signed=() files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --production) production=1; shift ;;
    --backup) backup="$(realpath "${2:?}")"; shift 2 ;;
    --from-archive) from_archive=1; shift ;;
    --pos-txs-unreadable) unreadable=1; shift ;;
    --batch-dir) batch_dir="${2:?}"; shift 2 ;;
    --signed) signed+=("${2:?}"); shift 2 ;;
    -*) die "$USAGE" ;;
    *) if [[ -z "$action" ]]; then action="$1"; else files+=("$1"); fi; shift ;;
  esac
done
((production)) && [[ -n "$action" && " ${STEPS[*]} " == *" $action "* ]] || die "$USAGE"
require_root
require_set PROD_USER PROD_DIR PROD_GETH_BIN PROD_NODE_APP PROD_NODE_DATADIR PROD_MINER_APP PROD_MINER_DATADIR MESH_SERVERS
source "$(dirname "$0")/lib-rollback.sh"
[[ ! -e "$RELAUNCH_MARKER" ]] || die "the PoS chain was opened to users ($RELAUNCH_MARKER): a rollback would drop their transactions (plan 4.10)"
start_run_log "$MAINNET_LOG_DIR"
pos_load mainnet

frozen_block() { json_get block < "$MAINNET_STATE_DIR/freeze.json"; }
pos_installed() { [[ -e "$POS_UNIT_FILE" ]]; }

do_check() {
  local app
  if ((DRY_RUN && EUID != 0)); then return; fi # cannot become PROD_USER
  for app in "$PROD_NODE_APP" "$PROD_MINER_APP"; do
    start_script "$app" > /dev/null
    require_stop_time "$app"
  done
  log "the start scripts can take the pin"
  if ((DRY_RUN)); then return; fi
  [[ -e "$MAINNET_STATE_DIR/freeze-steps/stop" ]] || die "this server is not frozen: nothing to roll back"
  (cd "$MAINNET_STATE_DIR" && sha256sum --quiet -c freeze.json.sha256) || die "freeze.json does not match its sha256"
  ! prod_geth_running || die "the old geth runs already"
  "$MAINNET_DIR/host/p2p-fw.sh" check
  if pos_installed; then "$MAINNET_DIR/host/p2p-fw.sh" --pos check; fi
}

# collect_pos_txs : a second run, after the PoS stack is gone, keeps the first list.
collect_pos_txs() {
  local out="$MAINNET_STATE_DIR/pos-txs-$SERVER_LABEL.json" from=(--rpc "$pos_el_url")
  # A list from before the stack was stopped is better than none.
  if [[ -s "$out" ]] && { ! pos_installed || ((unreadable)); }; then return; fi
  if ! pos_installed; then
    printf '{"server": "%s", "after": %s, "head": %s, "transactions": []}\n' "$SERVER_LABEL" "$(frozen_block)" "$(frozen_block)" > "$out"
    return
  fi
  local pool='""'
  if ((unreadable)); then from=(); else pool="$(geth_attach "$pos_geth_name" 'JSON.stringify(txpool.content)')" || pool=""; fi
  python3 -I "$PY_DIR/replay_nonces.py" collect "${from[@]}" --after "$(frozen_block)" --server "$SERVER_LABEL" --out "$out" <<< "$pool" ||
    die "geth 1.17 does not give its transactions: start it again, or go on with --pos-txs-unreadable (another server must give its list)"
}

do_stop_pos() {
  local left
  if ((DRY_RUN)); then log "DRY-RUN: hold the validator client, remove the TLS gateway, list the PoS transactions, stop and disable the PoS stack"; return; fi
  if pos_installed; then
    "$MAINNET_DIR/host/pos-vc.sh" mainnet hold "rollback to PoW"
    systemctl stop cointmu-vc@mainnet
    # Before the list: a transaction that the gateway accepts after it would be in no server's list.
    "$MAINNET_DIR/host/tls-gateway.sh" remove
  fi
  collect_pos_txs
  if ! pos_installed; then return; fi
  "$MAINNET_DIR/host/pos-units.sh" remove mainnet
  left="$(docker ps --format '{{.Names}}' --filter 'name=^cmu-pos-')" || die "docker does not answer"
  [[ -z "$left" ]] || die "still running: $left"
  log "PoS stack stopped; its data and the slashing DB stay in $POS_DIR"
}

do_restore() {
  local datadir
  if ((DRY_RUN)); then log "DRY-RUN: verify the archive, then check $PROD_NODE_DATADIR and $PROD_MINER_DATADIR at N"; return; fi
  [[ -s "$backup/SHA256SUMS" ]] || die "restore needs --backup <dir of backup.sh>"
  ! prod_geth_running || die "the old geth runs"
  # geth writes to a datadir that it opens: first make sure that a good copy exists.
  "$MAINNET_DIR/scripts/backup.sh" verify "$backup" || die "the archive does not verify: the frozen data were not touched"
  cmp -s "$backup/freeze.json" "$MAINNET_STATE_DIR/freeze.json" || die "the archive is of another freeze"
  [[ -s "$backup/balances-N.json" ]] || die "no balances-N.json in $backup"
  unpack_kit
  for datadir in "$PROD_NODE_DATADIR" "$PROD_MINER_DATADIR"; do
    if ((from_archive)); then restore_chaindata "$datadir"; continue; fi
    check_at_n "$PROD_DIR/$datadir" "$RESTORE_DIR/bin/geth" || die "$datadir is not at N: run this step again with --from-archive"
  done
  rm -rf --one-file-system -- "${RESTORE_DIR:?}"
}

geth_answers() { [[ "$(attach "$1" eth.blockNumber 2> /dev/null)" =~ ^[0-9]+$ ]]; }

# start_app <app> <datadir> : only behind the firewall.
start_app() {
  "$MAINNET_DIR/host/p2p-fw.sh" check
  is_online "$1" || as_prod "pm2 start '$1' > /dev/null"
  wait_until "$GETH_WAIT_SECONDS" "$POLL_SECONDS" "geth of $1" geth_answers "$2" || die "$1 does not answer"
  log "$1 runs, head $(attach "$2" eth.blockNumber), $(attach "$2" net.peerCount) peer(s)"
}

do_start_node() {
  if ((DRY_RUN)); then log "DRY-RUN: pm2 start $PROD_NODE_APP"; return; fi
  start_app "$PROD_NODE_APP" "$PROD_NODE_DATADIR"
  [[ "$(block_hash "$PROD_RPC_URL" "$(frozen_block)")" == "$(json_get hash < "$MAINNET_STATE_DIR/freeze.json")" ]] || die "hash(N) differs"
}

is_mining() { [[ "$(attach "$PROD_MINER_DATADIR" eth.mining)" == true ]]; }

do_start_miner() {
  if ((DRY_RUN)); then log "DRY-RUN: pm2 start $PROD_MINER_APP, pm2 save"; return; fi
  start_app "$PROD_MINER_APP" "$PROD_MINER_DATADIR"
  wait_until "$GETH_WAIT_SECONDS" "$POLL_SECONDS" "the miner to mine" is_mining || die "$PROD_MINER_APP does not mine"
  as_prod 'pm2 save --force && pm2 save --force' > /dev/null
}

do_pin_file() {
  local number head out="$MAINNET_STATE_DIR/pin-$SERVER_LABEL.json"
  if ((DRY_RUN)); then log "DRY-RUN: write the hash of block N+1 to $out"; return; fi
  number=$(($(frozen_block) + 1)) head="$(head_block "$PROD_RPC_URL")"
  ((head >= number + CONFIRMATIONS)) || die "head $head: wait until $((number + CONFIRMATIONS)), so that block $number does not change any more"
  printf '{"server": "%s", "number": %s, "hash": "%s"}\n' "$SERVER_LABEL" "$number" "$(block_hash "$PROD_RPC_URL" "$number")" | tee "$out"
}

# agreed_pin : "<number>=<hash>" when the three files name the same block.
agreed_pin() {
  python3 -I -c '
import json, sys
pins = [json.load(open(path)) for path in sys.argv[1:]]
if len({p["server"] for p in pins}) != 3 or len(pins) != 3:
    sys.exit("need one pin file from each of the three servers")
if len({(p["number"], p["hash"]) for p in pins}) != 1:
    sys.exit("the servers are on different chains: " + ", ".join(p["server"] + " " + p["hash"] for p in pins))
print(str(pins[0]["number"]) + "=" + pins[0]["hash"])' "${files[@]}"
}

do_pin() {
  local pin number app datadir
  if ((DRY_RUN)); then log "DRY-RUN: add --eth.requiredblocks <N+1>=<hash> to both start scripts and restart both geth"; return; fi
  pin="$(agreed_pin)" || die "nothing pinned"
  number="${pin%%=*}"
  [[ "$pin" =~ ^[0-9]+=0x[0-9a-f]{64}$ && "$number" == "$(($(frozen_block) + 1))" ]] || die "'$pin' is not block N+1"
  [[ "$(block_hash "$PROD_RPC_URL" "$number")" == "${pin#*=}" ]] || die "this server has another block $number now"
  for app in "$PROD_MINER_APP" "$PROD_NODE_APP"; do
    datadir="$PROD_NODE_DATADIR"
    [[ "$app" == "$PROD_NODE_APP" ]] || datadir="$PROD_MINER_DATADIR"
    pin_script "$app" "$pin"
    stop_prod_app "$app" || die "$app did not stop cleanly"
    start_app "$app" "$datadir"
  done
  [[ "$(pgrep -a -u "$PROD_USER" -x geth | grep -cF -- "--eth.requiredblocks $pin")" == 2 ]] || die "not both geth processes run with the pin"
  log "both geth drop every peer with another block $number"
}

do_nonces() {
  local missing status=0 sender first count args=() file
  if ((DRY_RUN)); then log "DRY-RUN: compare the nonces of all PoS transactions with PoW"; return; fi
  ((${#signed[@]})) || die "give every signed batch file with --signed, the deposits too: a transaction that was never mined counts as well"
  for file in "${signed[@]}"; do args+=(--signed "$file"); done
  wait_for_recent_state "$PROD_RPC_URL" || die "the node cannot read the nonces $CONFIRMATIONS blocks deep: do the miners run?"
  missing="$(python3 -I "$PY_DIR/replay_nonces.py" missing --rpc "$PROD_RPC_URL" --depth "$CONFIRMATIONS" \
    --keyless "$SYSTEM_CONTRACTS_FILE" "${args[@]}" "${files[@]}")" || status=$?
  ((status != 0)) || { log "every nonce is used on PoW: no PoS transaction can be sent again there"; return; }
  ((status == 1)) || die "the lists cannot be checked"
  while read -r sender first count; do
    log "$sender must still use nonces $first to $((first + count - 1)) on PoW"
    [[ -n "$batch_dir" ]] || continue
    install -d -m 700 "$batch_dir"
    require_new_file "$batch_dir/self-$sender.json"
    python3 -I "$PY_DIR/tx_batch.py" self --from "$sender" --nonce "$first" --count "$count" --gas "$SELF_TX_GAS" \
      --gas-price "$BATCH_GAS_PRICE_WEI" --out "$batch_dir/self-$sender.json"
  done <<< "$missing"
  die "the maintainers sign self-transactions for these nonces (--batch-dir writes them) and send them; then run this step again"
}

# archive_records : a second attempt starts from a new freeze. The deposit contract stays known.
archive_records() {
  local dest file
  dest="$MAINNET_STATE_DIR/rolled-back-$(date -u +%Y%m%dT%H%M%SZ)"
  install -d -m 755 "$dest"
  for file in "$MAINNET_STATE_DIR"/{freeze-steps,rollback-steps,n.json,freeze.json,freeze.json.sha256,balances-N.json,validators.txt,gateway-original.conf} \
    "$MAINNET_STATE_DIR"/{head,pin,pos-txs,pos-identity}-*.json; do
    [[ ! -e "$file" ]] || mv "$file" "$dest/"
  done
  log "records of this attempt: $dest"
}

do_open() {
  if ((DRY_RUN)); then log "DRY-RUN: remove both P2P firewalls, restore the RPC front, remove the read-only node, set the PoS stack aside, archive the records"; return; fi
  "$MAINNET_DIR/host/p2p-fw.sh" remove
  "$MAINNET_DIR/host/p2p-fw.sh" --pos remove
  "$MAINNET_DIR/host/gateway.sh" restore
  if [[ -e "$READONLY_DIR" ]]; then "$MAINNET_DIR/scripts/readonly-node.sh" --production --remove; fi
  set_pos_stack_aside
  archive_records
  log "PoW 1912 is open again. Turn the keyless guard on again (plan 4.5.1)"
}

require_previous_step
((DRY_RUN)) || install -d -m 755 "$MAINNET_STATE_DIR" "$DONE_DIR"
# `check` only reads: called again half way, it must not throw away what was done.
if ((!DRY_RUN)) && [[ "$action" != check ]]; then
  rm -f "$DONE_DIR/$action"
  forget_later_steps
fi
step "rollback-$action" "do_${action//-/_}"
((DRY_RUN)) || [[ "$action" == open ]] || touch "$DONE_DIR/$action"
