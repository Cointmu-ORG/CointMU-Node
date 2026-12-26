#!/usr/bin/env bash
# The rollback on srv-c's isolated copy, at the end of Rehearsal 2 (migration plan 4.10). REHEARSAL ONLY.
# Called by rollback.sh --rehearsal. It stops the PoS containers, starts geth 1.10.26 on the frozen copy
# again, mines past N, restarts it with block N+1 pinned and lists the nonces that would still be open.
# Afterwards the copy is past N: only rehearsal-wipe.sh --yes comes after it.
# Different from production: containers instead of PM2, one server, no archive, no signed batches.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"
source "$(dirname "$0")/lib-el110.sh"
source "$(dirname "$0")/lib-pos.sh"
source "$(dirname "$0")/lib-batch.sh"

readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly LIST="$STATE_DIR/pos-txs-rehearsal.json"
readonly MINE_WAIT_SECONDS=3600

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) ;;
    *) die "usage: rollback.sh [--dry-run] --rehearsal" ;;
  esac
done
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
pos_load r-a
url="$(r_url "$R_EL110_HTTP_PORT")"
if dry_without "$STATE_DIR/freeze.json" freeze.sh; then
  log "DRY-RUN: list the PoS transactions, stop the PoS containers, mine past N with geth 1.10.26, pin N+1"
  exit 0
fi
n="$(json_get block < "$STATE_DIR/freeze.json")"
pinned_block=$((n + 1))

collect() {
  local pool
  "$MAINNET_DIR/host/tls-gateway.sh" --rehearsal remove # as in production: nothing new comes in after the list
  [[ ! -s "$LIST" ]] || { log "keeping $LIST"; return; }
  pool="$(geth_attach "$pos_geth_name" 'JSON.stringify(txpool.content)')" || die "geth 1.17 does not answer"
  python3 -I "$PY_DIR/replay_nonces.py" collect --rpc "$pos_el_url" --after "$n" --server srv-c --out "$LIST" <<< "$pool"
}

stop_pos() {
  local role instance
  if [[ -n "$(find /etc/systemd/system -path '*.wants/cointmu-*@r-[abc].*' -print -quit 2> /dev/null)" ]]; then
    "$MAINNET_DIR/host/pos-units.sh" remove "${REHEARSAL_INSTANCES[@]}"
  fi
  for instance in "${REHEARSAL_INSTANCES[@]}"; do
    pos_load "$instance"
    for role in vc bn geth; do
      if has_role "$role" && pos_running "$role"; then docker stop -t "$EL_STOP_SECONDS" "$(pos_name "$role")" > /dev/null; fi
    done
  done
}

deep_enough() { (($(head_block "$url") >= pinned_block + CONFIRMATIONS)); }

mine_past_n() {
  start_el110
  [[ "$(block_hash "$url" "$n")" == "$(json_get hash < "$STATE_DIR/freeze.json")" ]] || die "the copy has another block N"
  wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "$CONFIRMATIONS blocks on top of N+1" deep_enough
}

pin() {
  local hash before
  hash="$(block_hash "$url" "$pinned_block")"
  docker stop -t "$STOP_TIMEOUT_SECONDS" "${R_CONTAINER_PREFIX}el110" > /dev/null
  start_el110 --eth.requiredblocks "$pinned_block=$hash"
  before="$(head_block "$url")"
  wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "a new block after the restart" head_above "$before"
  [[ "$(block_hash "$url" "$pinned_block")" == "$hash" ]] || die "block $pinned_block changed"
}
head_above() { (($(head_block "$url") > $1)); }

# Open nonces are the expected result here: nobody signs self-transactions with the throwaway key.
nonces() {
  local missing status=0
  wait_for_recent_state "$url" || die "the copy cannot read the nonces $CONFIRMATIONS blocks deep"
  missing="$(python3 -I "$PY_DIR/replay_nonces.py" missing --rpc "$url" --depth "$CONFIRMATIONS" --keyless "$SYSTEM_CONTRACTS_FILE" \
    --servers 1 "$LIST")" || status=$?
  ((status <= 1)) || die "the list cannot be checked"
  log "sender, first open nonce, count: ${missing:-none}"
}

if ((DRY_RUN)); then log "DRY-RUN: list the PoS transactions, stop the PoS containers, mine past N = $n, pin block $pinned_block"; exit 0; fi
step rollback-collect collect
step rollback-stop-pos stop_pos
step rollback-mine-past-n mine_past_n
step rollback-pin pin
step rollback-nonces nonces
log "rollback rehearsed. The copy is past N now: go on with rehearsal-wipe.sh --yes"
