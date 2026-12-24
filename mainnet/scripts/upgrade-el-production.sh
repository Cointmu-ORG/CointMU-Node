#!/usr/bin/env bash
# geth 1.10.26 -> 1.17.11 on one frozen production server (migration plan 4.3, path A). Run it as
# `upgrade-el.sh --production`. On srv-a first, then srv-b and srv-c.
#   1. refuses unless this server is frozen and stopped, and its backup verifies
#   2. the PoS users, directories and chain config
#   3. copies the frozen chaindata to POS_DIR/geth and runs `geth init` with the new genesis.json there.
#      The frozen datadir is only read (rule R10): a rollback never depends on 1.17
#   4. 1.17.11 alone, without peers: head = N, hash(N), stateRoot(N), the balance sample, old blocks
# Idempotent. After another render it runs `geth init` again with the new fork times.
# Path B (export and import) stays a rehearsal tool: path A passed on the copy of these data (G1).
#   upgrade-el.sh [--dry-run] --production [--backup <dir>]
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-pos.sh"
source "$(dirname "$0")/lib-pos-host.sh"
source "$(dirname "$0")/lib-el.sh"

readonly CHECK_NAME=cmu-pos-geth-check
readonly CHECK_WAIT_SECONDS=1800
readonly CHECK_POLL_SECONDS=10

backup="/var/backups/cointmu-mainnet/${SERVER_LABEL}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --backup) backup="${2:?}"; shift 2 ;;
    *) die "usage: upgrade-el.sh [--dry-run] --production [--backup <dir>]" ;;
  esac
done
require_root
require_set PROD_USER PROD_DIR PROD_NODE_DATADIR
pos_load mainnet
start_run_log "$MAINNET_LOG_DIR"
readonly SOURCE="$PROD_DIR/$PROD_NODE_DATADIR/geth/chaindata"

passed_for_genesis() { [[ -s "$PASSED_FILE" && "$(cat "$PASSED_FILE")" == "$(sha256sum < "$pos_cc_dir/genesis.json" | cut -d' ' -f1)" ]]; }

copy_chaindata() {
  [[ -d "$SOURCE" ]] || die "no $SOURCE"
  run install -d -m 700 "$pos_geth_dir/geth"
  run rsync -a --delete --exclude LOCK "$SOURCE/" "$pos_geth_dir/geth/chaindata/"
  run chown -R "$POS_GETH_USER:$POS_GROUP" "$pos_geth_dir"
}

geth_init() {
  run docker run --rm --network none --user "$(pos_owner geth)" -v "$pos_geth_dir:/data" -v "$pos_cc_dir:/cc:ro" \
    "$GETH_IMAGE" init --datadir /data /cc/genesis.json
}

check_up() { [[ "$(rpc "$pos_el_url" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

check_alone() {
  docker rm -f "$CHECK_NAME" > /dev/null 2>&1 || true
  docker run -d --name "$CHECK_NAME" --user "$(pos_owner geth)" --network host --restart no --stop-timeout "$EL_STOP_SECONDS" \
    -v "$pos_geth_dir:/data" "$GETH_IMAGE" --datadir /data --networkid 1912 --syncmode full --history.chain all \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$pos_geth_p2p" \
    --http --http.addr 127.0.0.1 --http.port "$pos_geth_http" --http.api eth,net,web3 \
    --authrpc.addr 127.0.0.1 --authrpc.port "$pos_geth_auth" > /dev/null
  wait_until "$CHECK_WAIT_SECONDS" "$CHECK_POLL_SECONDS" "geth 1.17 RPC" check_up
  check_at_n "$pos_el_url" "$MAINNET_STATE_DIR" "copied datadir"
  docker stop -t "$EL_STOP_SECONDS" "$CHECK_NAME" > /dev/null
  docker rm "$CHECK_NAME" > /dev/null
  sha256sum < "$pos_cc_dir/genesis.json" | cut -d' ' -f1 > "$PASSED_FILE"
}

((DRY_RUN)) && [[ ! -e "$MAINNET_STATE_DIR/freeze-steps/stop" ]] && {
  log "DRY-RUN: this server is not frozen yet; then: verify $backup, copy $SOURCE, geth init, check at N"
  exit 0
}
require_frozen
! pos_running geth || die "$pos_geth_name runs: its datadir is past N"
[[ ! -e "$pos_vc_dir/.started" ]] || die "this server's validators have started: the datadir is never made again from N"
step verify-backup "$MAINNET_DIR/scripts/backup.sh" verify "$backup"
step users create_users
step chain-config install_chain_config
((DRY_RUN)) && { log "DRY-RUN: copy $SOURCE to $pos_geth_dir, geth init, check at N"; exit 0; }
if [[ ! -e "$PASSED_FILE" ]]; then step copy-chaindata copy_chaindata; fi
passed_for_genesis || step geth-init geth_init
# A failed check must not leave the check node running on the datadir.
trap 'docker rm -f "$CHECK_NAME" > /dev/null 2>&1 || true' EXIT
step check-at-n check_alone
log "compare with the other servers: $(json_get hash < "$FREEZE_JSON") is hash(N) here"
