#!/usr/bin/env bash
# Lighthouse <-> Nimbus interop checks (doc 2.7 item 7). Run on the host as root. Exits 1 on any
# failure; low free disk is a warning only (status.sh has the same check).
#   - Lighthouse and Nimbus heads at most MAX_HEAD_SLOT_GAP apart, same finalized checkpoint
#   - finality no more than MAX_FINALITY_LAG_EPOCHS behind the head
#   - the moved validators are live on chain in the last finished epoch
#   - geth-nimbus at most MAX_EL_BLOCK_GAP blocks behind geth
#   - nimbus running and not stopped by a doppelganger exit (129)
# Usage: check-interop.sh [validator index...]   (default: 56 57)
set -uo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly MAX_HEAD_SLOT_GAP=1
readonly MAX_FINALITY_LAG_EPOCHS=3
readonly MAX_EL_BLOCK_GAP=2
readonly SLOTS_PER_EPOCH=32
readonly DOPPELGANGER_EXIT=129
readonly MIN_FREE_DISK_GB=5
readonly BYTES_PER_GB=$((1024 * 1024 * 1024))
readonly NIMBUS_REST=http://172.30.19.253:5052
indices=("$@")
[[ $# -gt 0 ]] || indices=(56 57)
failures=0

# verdict <exit status of the check> <ok message> <fail message>
verdict() {
  if [[ "$1" -eq 0 ]]; then printf 'ok   %s\n' "$2"; else printf 'FAIL %s\n' "$3"; failures=$((failures + 1)); fi
}
lighthouse() { curl -sf -m 5 "$(beacon_url)$1"; }
# Nimbus REST is only on the engine network; the proxy container sits there and has wget.
nimbus() { docker exec "${COMPOSE_PROJECT_NAME}-beacon-proxy-1" wget -qO- "$NIMBUS_REST$1"; }
el_block() { docker exec "${COMPOSE_PROJECT_NAME}-$1-1" geth attach --exec eth.blockNumber /data/geth.ipc; }

check_nimbus_container() {
  local state code
  state="$(docker inspect -f '{{.State.Status}}' "${COMPOSE_PROJECT_NAME}-nimbus-1" 2>/dev/null)"
  code="$(docker inspect -f '{{.State.ExitCode}}' "${COMPOSE_PROJECT_NAME}-nimbus-1" 2>/dev/null)"
  [[ "$state" == running ]]
  verdict $? "nimbus running" \
    "nimbus is $state (exit $code)"
  [[ "$code" != "$DOPPELGANGER_EXIT" ]]
  verdict $? "last exit not $DOPPELGANGER_EXIT" "nimbus last exit was $DOPPELGANGER_EXIT (doppelganger)"
}

check_heads() {
  local lh_slot nb_slot lh_fin nb_fin
  lh_slot="$(lighthouse /eth/v1/beacon/headers/head | json_get data.header.message.slot)"
  nb_slot="$(nimbus /eth/v1/beacon/headers/head | json_get data.header.message.slot)"
  local gap=$((lh_slot > nb_slot ? lh_slot - nb_slot : nb_slot - lh_slot))
  ((gap <= MAX_HEAD_SLOT_GAP))
  verdict $? "heads: lighthouse $lh_slot, nimbus $nb_slot" \
    "heads $gap slots apart: lighthouse $lh_slot, nimbus $nb_slot"
  lh_fin="$(lighthouse /eth/v1/beacon/states/head/finality_checkpoints | json_get data.finalized)"
  nb_fin="$(nimbus /eth/v1/beacon/states/head/finality_checkpoints | json_get data.finalized)"
  local same=0
  [[ "$lh_fin" == "$nb_fin" ]] || same=1
  verdict "$same" "same finalized checkpoint $lh_fin" \
    "finalized differs: lighthouse $lh_fin, nimbus $nb_fin"
  local fin_epoch head_epoch=$((lh_slot / SLOTS_PER_EPOCH))
  fin_epoch="$(json_get epoch <<<"$lh_fin")"
  ((head_epoch - fin_epoch <= MAX_FINALITY_LAG_EPOCHS))
  verdict $? "finality lag $((head_epoch - fin_epoch)) epochs" \
    "finality lags $((head_epoch - fin_epoch)) epochs (head epoch $head_epoch)"
}

check_liveness() {
  local head_slot epoch body live
  head_slot="$(lighthouse /eth/v1/node/syncing | json_get data.head_slot)"
  epoch=$((head_slot / SLOTS_PER_EPOCH - 1))
  body="[$(printf '"%s",' "${indices[@]}" | sed 's/,$//')]"
  live="$(curl -sf -m 5 -X POST -H 'Content-Type: application/json' --data "$body" \
    "$(beacon_url)/eth/v1/validator/liveness/$epoch" | python3 -c '
import json, sys
print(" ".join(v["index"] for v in json.load(sys.stdin)["data"] if v["is_live"]))')"
  [[ "$live" == "${indices[*]}" ]]
  verdict $? "live in epoch $epoch: ${indices[*]}" \
    "epoch $epoch live: [${live}], expected [${indices[*]}]"
}

check_execution() {
  local geth_block nimbus_block
  geth_block="$(el_block geth)"
  nimbus_block="$(el_block geth-nimbus)"
  ((geth_block - nimbus_block <= MAX_EL_BLOCK_GAP))
  verdict $? "geth $geth_block, geth-nimbus $nimbus_block" \
    "geth-nimbus $nimbus_block is $((geth_block - nimbus_block)) blocks behind geth $geth_block"
}

check_disk() {
  local free_bytes
  free_bytes="$(df --output=avail -B1 /var/lib/docker | tail -1)"
  ((free_bytes >= MIN_FREE_DISK_GB * BYTES_PER_GB)) || warn "free disk below ${MIN_FREE_DISK_GB} GB"
}

check_nimbus_container
check_heads
check_liveness
check_execution
check_disk
echo "failures: $failures"
((failures == 0))
