#!/usr/bin/env bash
# Starts the PoS stack on one production server (migration plan 4.6). Run it as
# `start.sh --production <step>`; all three servers finish a step before any starts the next.
#   nodes                    preflight, firewall, units; geth at N, then the beacon node on the pinned genesis
#                            (G3). Writes this server's public identity file for the other two
#   peers <file> <file>      the other two servers' identity files: same genesis, addresses in
#                            MESH_SERVERS. Then waits until both layers have both peers
#   validators               the validator client, before genesis. It starts signing only when
#                            scripts/lib-vc.sh lets it, with doppelganger protection
# Each step can run again. Nothing here holds or sends a transaction.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-pos.sh"
source "$(dirname "$0")/lib-pos-host.sh"
source "$(dirname "$0")/lib-vc.sh"
source "$(dirname "$0")/lib-genesis.sh"

readonly USAGE="usage: start.sh [--dry-run] --production nodes | peers <file> <file> | validators"
readonly WAIT_SECONDS=1800
readonly PEER_WAIT_SECONDS=300
readonly POLL_SECONDS=6

action="" files=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -*) die "$USAGE" ;;
    *) if [[ -z "$action" ]]; then action="$arg"; else files+=("$arg"); fi ;;
  esac
done
[[ "$action" == nodes || "$action" == peers || "$action" == validators ]] || die "$USAGE"
require_root
require_set PROD_USER MESH_SERVERS
pos_load mainnet
start_run_log "$MAINNET_LOG_DIR"
readonly OWN_IDENTITY="$MAINNET_STATE_DIR/pos-identity-$SERVER_LABEL.json"

jwt_secret() {
  if [[ ! -s "$pos_jwt" ]]; then
    run install -d -m 700 "$MAINNET_SECRETS_DIR"
    run sh -c "umask 077 && openssl rand -hex 32 > '$pos_jwt'"
  fi
  run chgrp "$POS_GROUP" "$pos_jwt"
  run chmod 640 "$pos_jwt"
}

firewall() { if ((DRY_RUN)); then "$MAINNET_DIR/host/p2p-fw.sh" --dry-run --pos apply; else "$MAINNET_DIR/host/p2p-fw.sh" --pos apply; fi; }
units() { if ((DRY_RUN)); then "$MAINNET_DIR/host/pos-units.sh" --dry-run install; else "$MAINNET_DIR/host/pos-units.sh" install; fi; }

# geth_has_n : N is in its chain. Its head is N before genesis and later afterwards.
geth_has_n() {
  [[ "$(rpc "$pos_el_url" eth_getBlockByNumber "[\"$(to_block_tag "$(json_get block < "$FREEZE_JSON")")\",false]" 2> /dev/null |
    json_get hash 2> /dev/null)" == "$(json_get hash < "$FREEZE_JSON")" ]]
}

start_geth() {
  run systemctl enable --now cointmu-geth@mainnet.service
  ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "geth with block N" geth_has_n
}

start_bn() {
  run systemctl enable --now cointmu-bn@mainnet.service
  ((DRY_RUN)) || check_genesis_loaded "$pos_bn_url" "$pos_cc_dir" "$FREEZE_JSON"
}

identity() {
  write_identity "$OWN_IDENTITY" "$SERVER_LABEL"
  log "copy $OWN_IDENTITY to the other two servers (public data, but it holds internal addresses: not into git)"
}

nodes_step() {
  require_frozen
  [[ -e "$pos_vc_dir/.started" || ("$(cat "$PASSED_FILE" 2> /dev/null)" == "$(sha256sum < "$pos_cc_dir/genesis.json" | cut -d' ' -f1)") ]] ||
    die "geth's datadir was not upgraded for this genesis.json: upgrade-el.sh --production first"
  check_pins "$pos_cc_dir"
  step preflight "$MAINNET_DIR/scripts/preflight.sh" --pos
  step jwt-secret jwt_secret
  step units units
  step firewall firewall
  step start-geth start_geth
  step start-beacon-node start_bn
  ((DRY_RUN)) || step identity identity
}

both_layers_peered() {
  [[ "$(peers_on_chain)" == "$pos_peers_wanted" ]] && (($(rpc "$pos_el_url" net_peerCount) >= pos_peers_wanted))
}

install_peers() {
  local file
  [[ ${#files[@]} == "$pos_peers_wanted" ]] || die "give the identity files of the other $pos_peers_wanted servers"
  [[ -s "$OWN_IDENTITY" ]] || die "no $OWN_IDENTITY: run the step 'nodes' first"
  python3 -I "$PY_DIR/pos_peers.py" check --own "$OWN_IDENTITY" --mesh "$MESH_SERVERS" \
    --bn-port "$pos_bn_p2p" --geth-port "$pos_geth_p2p" "${files[@]}" || die "a peer file was refused: nothing changed"
  for file in "${files[@]}"; do run install -m 644 "$file" "$pos_peers_dir/$(json_get label < "$file").json"; done
}

connect_peers() {
  run systemctl enable --now cointmu-peers@mainnet.timer
  ((!DRY_RUN)) || return 0
  "$MAINNET_DIR/host/pos-peers.sh" mainnet
  wait_until "$PEER_WAIT_SECONDS" "$POLL_SECONDS" "both servers as peers on both layers" both_layers_peered
}

# install_keys : once. The unit is the only thing that starts them (rule R12).
install_keys() {
  local keys="$MAINNET_SECRETS_DIR/keys" count
  # shellcheck source=../config/deposits.env.example
  source "$CONFIG_DIR/deposits.env" || die "$CONFIG_DIR/deposits.env missing"
  require_address WITHDRAWAL_ADDRESS
  ((DRY_RUN)) || echo "$WITHDRAWAL_ADDRESS" > "$pos_state_dir/fee-recipient"
  [[ ! -e "$pos_state_dir/keys-installed" ]] || { log "keys are in place"; return; }
  [[ ! -e "$(vc_started_file)" ]] || die "the validator client has started before: its keys and slashing DB are never copied over"
  count="$(find "$keys/validators" -mindepth 1 -maxdepth 1 -type d -name '0x*' | wc -l)"
  ((count * (pos_peers_wanted + 1) == MIN_GENESIS_ACTIVE_VALIDATOR_COUNT)) || die "$keys holds $count keys, not a third of $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"
  run rsync -a "$keys/validators" "$keys/secrets" "$pos_vc_dir/"
  run chown -R "$POS_VC_USER:$POS_GROUP" "$pos_vc_dir"
  run touch "$pos_state_dir/keys-installed"
}

start_validators() {
  run systemctl enable --now cointmu-vc@mainnet.service cointmu-slashing-backup@mainnet.timer
  ((!DRY_RUN)) || { log "DRY-RUN: install the alert"; return; }
  "$MAINNET_DIR/host/pos-units.sh" alert mainnet
  wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "the validator client" pos_running vc
}

validators_step() {
  systemctl is-active --quiet cointmu-bn@mainnet.service || ((DRY_RUN)) || die "the beacon node does not run: step 'nodes' first"
  step keys install_keys
  step start-validators start_validators
}

case "$action" in
  nodes) nodes_step ;;
  peers)
    step install-peers install_peers
    step connect-peers connect_peers
    ;;
  validators) validators_step ;;
esac
log "step '$action' done on $SERVER_LABEL"
