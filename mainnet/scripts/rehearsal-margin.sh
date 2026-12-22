#!/usr/bin/env bash
# Gate G11, the finality margin with three servers (migration plan 4.6.1 and section 5).
# REHEARSAL ONLY: refuses on any other host. Phases, each over OBSERVE_EPOCHS epochs:
#   0. baseline     all 63 live, finality lag <= 2
#   1. one down     stop validator client c (21 keys): 42/63 = exactly 2/3 attest.
#                   PASS when the finalized epoch keeps advancing (the spec's ">=")
#   2. one more     disable one key of client a over the Lighthouse VC API (enabled: false):
#                   41/63. PASS when finality stops: the lag ends above 2 epochs
#   3. recovery     enable that key again and start client c. PASS when the lag is back to <= 2
#                   within RECOVERY_EPOCHS (doppelganger delays client c by ~3 epochs)
# Every epoch logs head, finalized epoch and live count. Writes state/g11.txt with the verdict.
# FAIL in phase 1 means the margin of plan 4.6.1 is wrong: stop and re-plan the validator count
# before any real deposit.
#   rehearsal-margin.sh [--dry-run]
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly OBSERVE_EPOCHS=4
readonly RECOVERY_EPOCHS=10
readonly MAX_FINALITY_LAG_EPOCHS=2
readonly DOWN_SET=c
readonly DISABLE_SET=a
readonly STATE_DIR="$REHEARSAL_DIR/state"

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) die "usage: $0 [--dry-run]" ;;
  esac
done
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
bn_url="$(r_url "$R_BN_HTTP_PORT")"
count="$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"
if ((DRY_RUN)) && ! r_running "vc-$DOWN_SET"; then
  log "DRY-RUN: the validator clients do not run yet (start.sh starts them); then stop vc-$DOWN_SET, disable one key of vc-$DISABLE_SET, recover"
  exit 0
fi
for set in $R_KEY_SETS; do r_running "vc-$set" || die "validator client $set is not running"; done

vc_port() {
  local set i=0
  for set in $R_KEY_SETS; do [[ "$set" == "$1" ]] && { echo $((R_VC_HTTP_PORT_BASE + i)); return; }; i=$((i + 1)); done
  die "unknown key set $1"
}

first_pubkey() { json_get 0.pubkey < "$STATE_DIR/deposits-$1.json" | sed 's/^\(0x\)\{0,1\}/0x/'; }

# set_enabled <true|false> : the first key of DISABLE_SET.
set_enabled() {
  run curl -sf -m "$HTTP_TIMEOUT_SECONDS" -X PATCH -H 'Content-Type: application/json' \
    -H "Authorization: Bearer $(cat "$REHEARSAL_DIR/vc-$DISABLE_SET/validators/api-token.txt")" \
    --data "{\"enabled\":$1}" "$(r_url "$(vc_port "$DISABLE_SET")")/lighthouse/validators/$(first_pubkey "$DISABLE_SET")" > /dev/null
}

# observe <phase> <epochs> : logs each finished epoch; prints "<finalized at start> <finalized at end>".
observe() {
  local phase="$1" epochs="$2" start end epoch final_start final live
  start="$(head_epoch "$bn_url")" final_start="$(finalized_epoch "$bn_url")"
  end=$((start + epochs))
  for ((epoch = start + 1; epoch <= end; epoch++)); do
    wait_for_epoch "$bn_url" $((epoch + 1))
    final="$(finalized_epoch "$bn_url")"
    # shellcheck disable=SC2046 # indices, one word each
    live="$(live_count "$bn_url" "$epoch" $(seq 0 $((count - 1))))"
    log "g11 phase=$phase epoch=$epoch live=$live/$count finalized=$final"
  done
  echo "$final_start $final"
}

verdicts=()
record() { verdicts+=("$1"); log "G11 $1"; }

baseline() {
  local head final
  head="$(head_epoch "$bn_url")" final="$(finalized_epoch "$bn_url")"
  ((head - final <= MAX_FINALITY_LAG_EPOCHS)) || die "baseline not healthy: head $head, finalized $final; wait and re-run"
  record "phase 0 baseline: OK (head $head, finalized $final)"
}

if ((DRY_RUN)); then
  log "DRY-RUN: stop vc-$DOWN_SET, observe $OBSERVE_EPOCHS epochs; disable $(first_pubkey "$DISABLE_SET"), observe; re-enable, start vc-$DOWN_SET, observe up to $RECOVERY_EPOCHS"
  exit 0
fi
trap 'set_enabled true || true; r_running "vc-$DOWN_SET" || docker start "${R_CONTAINER_PREFIX}vc-$DOWN_SET" > /dev/null || true' EXIT
baseline

docker stop -t 120 "${R_CONTAINER_PREFIX}vc-$DOWN_SET" > /dev/null
log "step=g11-one-down start (vc-$DOWN_SET stopped)"
read -r f0 f1 < <(observe one-down "$OBSERVE_EPOCHS")
((f1 > f0)) && record "phase 1 one server down (42/63): PASS, finalized $f0 -> $f1" ||
  record "phase 1 one server down (42/63): FAIL, finalized stuck at $f0 (STOP: re-plan the count)"

set_enabled false
log "step=g11-one-more start (1 key of vc-$DISABLE_SET disabled)"
read -r f0 f1 < <(observe one-more "$OBSERVE_EPOCHS")
# Already justified checkpoints can still finalize one step; what counts is the lag at the end.
lag=$(($(head_epoch "$bn_url") - f1))
((lag > MAX_FINALITY_LAG_EPOCHS)) && record "phase 2 41/63: PASS, finality stopped ($f0 -> $f1, lag $lag)" ||
  record "phase 2 41/63: FAIL, finality still advanced $f0 -> $f1"

set_enabled true
docker start "${R_CONTAINER_PREFIX}vc-$DOWN_SET" > /dev/null
trap - EXIT
log "step=g11-recovery start"
recovered=0
for ((i = 0; i < RECOVERY_EPOCHS; i++)); do
  read -r _ f1 < <(observe recovery 1)
  (($(head_epoch "$bn_url") - f1 <= MAX_FINALITY_LAG_EPOCHS)) && { recovered=1; break; }
done
((recovered)) && record "phase 3 recovery: PASS after $((i + 1)) epoch(s)" ||
  record "phase 3 recovery: FAIL, lag still > $MAX_FINALITY_LAG_EPOCHS after $RECOVERY_EPOCHS epochs"
printf '%s\n' "${verdicts[@]}" > "$STATE_DIR/g11.txt"
grep -q FAIL "$STATE_DIR/g11.txt" && die "gate G11 FAILED: see $STATE_DIR/g11.txt"
log "gate G11 passed"
