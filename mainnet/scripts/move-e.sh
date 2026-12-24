#!/usr/bin/env bash
# Moves E (Cancun), E+1 (Prague) and E+2 (Osaka) later on a running chain (migration plan 4.5 step 4),
# for when the four system contracts are not verified in time: without them every Prague block is
# invalid. Run it on EVERY server before the old E, one server after the other, with the same epoch.
#   move-e.sh [--dry-run] --production|--rehearsal --e <epoch> [--without-finality <reason>]
#   1. refuses an earlier E, an old E that is too close, and, without --without-finality, a chain that
#      does not finalize: while this server restarts, the other two are exactly 2/3
#   2. renders genesis.json, config.yaml and pins.txt with the new epochs. Only these change: the
#      genesis state and its root stay. Compare the printed sha256 between the servers
#   3. stops the validator client, the beacon node and geth, runs `geth init`, starts the nodes and
#      checks that both name the new E, then starts the validator client. It goes through its start
#      conditions and the doppelganger check as after any restart, so this server attests again about
#      3 epochs later
# Safe to repeat. A move that stopped half way has left this server's nodes down or restarting, so the same
# command goes on without the finality check, and the old E only has to be ahead. <state dir>/move-e marks it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-pos.sh"

readonly USAGE="usage: $0 [--dry-run] --production|--rehearsal --e <epoch> [--without-finality <reason>]"
readonly SECONDS_PER_EPOCH=$((SLOT_DURATION_MS / 1000 * SLOTS_PER_EPOCH))
readonly MAX_FINALITY_LAG_EPOCHS=2
# Three servers one after the other, each with a restart and a doppelganger check, and time to react.
readonly MIN_LEAD_SECONDS=7200
readonly R_MIN_LEAD_SECONDS=600
readonly WAIT_SECONDS=600
readonly POLL_SECONDS=6

mode="" new_e="" no_finality=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --production | --rehearsal) mode="${1#--}"; shift ;;
    --e) new_e="${2:?}"; shift 2 ;;
    --without-finality) no_finality="${2:?}"; shift 2 ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$mode" && "$new_e" =~ ^[1-9][0-9]*$ ]] || die "$USAGE"
require_root
if [[ "$mode" == rehearsal ]]; then
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  instances=("${REHEARSAL_INSTANCES[@]}") lead="$R_MIN_LEAD_SECONDS"
else
  start_run_log "$MAINNET_LOG_DIR"
  instances=(mainnet) lead="$MIN_LEAD_SECONDS"
fi
pos_load "${instances[0]}"
[[ -s "$pos_cc_dir/pins.txt" ]] || die "no chain config in $pos_cc_dir: nothing runs here yet"
old_e="$(pin e_epoch)" genesis_time="$(pin genesis_time)"
# The epoch of a move that has begun to stop this server and is not finished.
move_file="$pos_state_dir/move-e"

epoch_time() { echo $((genesis_time + $1 * SECONDS_PER_EPOCH)); }

check_time() {
  local left lag head final unfinished
  ((new_e >= old_e)) || die "E is $old_e: it can only move later, not to $new_e"
  left=$(($(epoch_time "$old_e") - $(date +%s)))
  if [[ -e "$move_file" ]]; then
    unfinished="$(cat "$move_file")"
    [[ "$unfinished" == "$new_e" ]] || die "the move to E=$unfinished is not finished on this server: finish it first (--e $unfinished)"
    ((left > 0)) || die "the E in place (epoch $old_e) has passed during an unfinished move: change nothing, a maintainer decides"
    log "going on with the unfinished move to E=$new_e"
    return
  fi
  ((left >= lead)) || die "the E in place (epoch $old_e) is $left s away, less than $lead s: too late to move it safely"
  if [[ -n "$no_finality" ]]; then warn "going on without the finality check: $no_finality"; return; fi
  head="$(head_epoch "$pos_bn_url" 2> /dev/null)" && final="$(finalized_epoch "$pos_bn_url" 2> /dev/null)" ||
    die "the beacon node does not answer, so finality is unknown: repair it first, or give --without-finality <reason>"
  lag=$((head - final))
  ((lag <= MAX_FINALITY_LAG_EPOCHS)) || die "finality is $lag epochs behind: wait for the server before this one, or give --without-finality <reason>"
}

# service <stop|start> <role> : through the unit where there is one, else the rehearsal's plain container.
service() {
  local unit="cointmu-$2@$pos_instance.service"
  if systemctl is-enabled --quiet "$unit" 2> /dev/null; then run systemctl "$1" "$unit"
  elif [[ "$1" == stop ]]; then run docker stop -t "$EL_STOP_SECONDS" "$(pos_name "$2")" > /dev/null
  else run docker start "$(pos_name "$2")" > /dev/null; fi
}

# each <stop|start> <role> : on every instance that has the role.
each() {
  local instance
  for instance in "${instances[@]}"; do
    pos_load "$instance"
    ! has_role "$2" || service "$1" "$2"
  done
}

stop_stack() { each stop vc; each stop bn; each stop geth; }
start_nodes() { each start geth; each start bn; }

# apply_config <dir with the new files> : nothing runs now.
apply_config() {
  local instance marker sha file
  # Whole files only, pins.txt last: after a failure in between, rendering again gives the same three files.
  for file in genesis.json config.yaml pins.txt; do
    run install -m 644 "$1/$file" "$pos_cc_dir/$file.new"
    run mv -f "$pos_cc_dir/$file.new" "$pos_cc_dir/$file"
  done
  sha="$(sha256sum < "$1/genesis.json" | cut -d' ' -f1)"
  for instance in "${instances[@]}"; do
    pos_load "$instance"
    has_role geth || continue
    run docker run --rm --network none --user "$(pos_owner geth)" -v "$pos_geth_dir:/data" -v "$pos_cc_dir:/cc:ro" \
      "$GETH_IMAGE" init --datadir /data /cc/genesis.json
    # start.sh compares these with the genesis.json in use.
    for marker in "$pos_geth_dir/.passed" "$pos_geth_dir/.copied"; do
      if [[ -e "$marker" ]] && ((!DRY_RUN)); then echo "$sha" > "$marker"; fi
    done
  done
}

names_new_e() {
  [[ "$(rpc "$pos_el_url" eth_config 2> /dev/null | json_get next.activationTime 2> /dev/null)" == "$(epoch_time "$new_e")" ]] &&
    [[ "$(bn_get "$pos_bn_url" /eth/v1/config/spec 2> /dev/null | json_get data.DENEB_FORK_EPOCH 2> /dev/null)" == "$new_e" ]]
}

# all_name_new_e : on every instance. Run it in a subshell: it loads them.
all_name_new_e() {
  local instance
  for instance in "${instances[@]}"; do
    pos_load "$instance"
    ! has_role geth || names_new_e || return 1
  done
}

begin_move() {
  # The rehearsal has this directory only after pos-units.sh --rehearsal adopt. An existing one keeps its mode.
  run mkdir -p -m 750 "$pos_state_dir"
  if ((!DRY_RUN)); then echo "$new_e" > "$move_file"; fi
}

check_nodes() {
  local instance
  for instance in "${instances[@]}"; do
    pos_load "$instance"
    has_role geth || continue
    wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "$instance: geth and the beacon node with E=$new_e" names_new_e
    # A restarted node has forgotten its trusted peers; the units have a timer, plain containers do not.
    wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "$instance: trusted peers" "$MAINNET_DIR/host/pos-peers.sh" "$instance"
  done
}

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
step check-time check_time
step render python3 -I "$PY_DIR/chain_config.py" move-e --dir "$pos_cc_dir" --out "$work" --e-epoch "$new_e"
log "E $old_e to $new_e ($(date -u -d "@$(epoch_time "$new_e")" +%FT%TZ)); must be equal on every server:"
(cd "$work" && sha256sum genesis.json config.yaml) >&2
if (all_name_new_e); then log "geth and the beacon node have E=$new_e already"
else
  step begin-move begin_move
  step stop-stack stop_stack
  step apply-config apply_config "$work"
  step start-nodes start_nodes
fi
((DRY_RUN)) || step check-nodes check_nodes
# Last: a validator client that finds no beacon node exits 1, and would then be held.
step start-validators each start vc
run rm -f "$move_file"
log "E is $new_e on $SERVER_LABEL. Next server only when finality is back: scripts/verify.sh"
