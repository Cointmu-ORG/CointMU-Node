#!/usr/bin/env bash
# Verification of the PoS chain (migration plan 4.9 items 1-3; gate G5), Rehearsal 1:
#   1. finality: lag <= MAX_FINALITY_LAG_EPOCHS and all genesis validators live in the last epoch;
#      bn and bn-b agree and are peered with each other
#   2. balances: the sample equal at N on geth 1.17; at the head, differences are listed
#   3. supply: deposit contract balance at N = validators x 32 CMU = the genesis balances, and every
#      genesis validator active
#   --after-e: Cancun, Prague and Osaka active (block fields of time(E) and later)
# Read-only. Exit 1 when any check fails.
#   verify.sh [--dry-run] --rehearsal [--after-e]
# Items 4-6 (1.x RPC replay = G7, app 2.0, a deposit and a withdrawal request after E) are in the
# Rehearsal 1 checklist; production verify comes with the Rehearsal 2 scripts.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly MAX_FINALITY_LAG_EPOCHS=2
readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly STATE_DIR="$REHEARSAL_DIR/state"

after_e=0 fails=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    --after-e) after_e=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal [--after-e]" ;;
  esac
done
((${rehearsal:-0})) || die "production verify is not in this script yet; use --rehearsal"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
if ((DRY_RUN)) && ! r_running el117; then
  log "DRY-RUN: geth 1.17 does not run yet (start.sh starts it); then read finality, balances, supply$( ((after_e)) && echo ', forks at E' || true)"
  exit 0
fi
el_url="$(r_url "$R_EL117_HTTP_PORT")" bn_url="$(r_url "$R_BN_HTTP_PORT")" bn2_url="$(r_url "$R_BN2_HTTP_PORT")"
freeze="$STATE_DIR/freeze.json"
count="$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"

ok() { log "OK   $*"; }
fail() { log "FAIL $*"; fails=$((fails + 1)); }

check_finality() {
  local head final live
  head="$(head_epoch "$bn_url")" final="$(finalized_epoch "$bn_url")"
  ((head - final <= MAX_FINALITY_LAG_EPOCHS)) && ok "finality: head epoch $head, finalized $final" ||
    fail "finality lag $((head - final)) epochs (head $head, finalized $final)"
  # shellcheck disable=SC2046 # indices 0..count-1, one word each
  live="$(live_count "$bn_url" $((head - 1)) $(seq 0 $((count - 1))))"
  [[ "$live" == "$count" ]] && ok "$live of $count validators live in epoch $((head - 1))" ||
    fail "$live of $count validators live in epoch $((head - 1))"
}

# The two beacon nodes agree and are peered with each other only (the guard checks the "only").
check_bn_pair() {
  local f1 f2 p1 p2
  f1="$(finalized_epoch "$bn_url")" f2="$(finalized_epoch "$bn2_url")"
  ((f1 - f2 <= 1 && f2 - f1 <= 1)) && ok "bn and bn-b finalized epochs $f1 / $f2" ||
    fail "bn and bn-b disagree on finality: $f1 / $f2"
  p1="$(bn_get "$bn_url" /eth/v1/node/peer_count | json_get data.connected)"
  p2="$(bn_get "$bn2_url" /eth/v1/node/peer_count | json_get data.connected)"
  [[ "$p1" == 1 && "$p2" == 1 ]] && ok "bn and bn-b peered with each other" || fail "peer counts bn $p1, bn-b $p2 (want 1 and 1)"
}

check_balances() {
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$el_url" --sample "$STATE_DIR/balances-N.json" > /dev/null &&
    ok "balance sample equal at N on geth 1.17" || fail "balance sample differs at N on geth 1.17"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$el_url" --sample "$STATE_DIR/balances-N.json" \
    --block "$(hex_to_dec "$(rpc "$el_url" eth_blockNumber)")" | sed 's/^/  head: /' >&2 || true
}

check_supply() {
  local deposits genesis_sum active
  deposits="$(hex_to_dec "$(rpc "$el_url" eth_getBalance "[\"$(json_get deposit_contract < "$freeze")\",\"$(to_block_tag "$(json_get block < "$freeze")")\"]")")"
  genesis_sum="$(python3 -I "$PY_DIR/beacon_state.py" show "$CC_DIR/genesis.ssz" | python3 -I -c '
import json, sys
s = json.load(sys.stdin)
assert len(s["balances"]) == 1, "unequal genesis balances"
print(s["balances"][0] * s["validators"] * 10**9)')"
  [[ "$deposits" == "$genesis_sum" ]] && ok "supply: deposit contract at N = genesis balances = $deposits wei" ||
    fail "deposit contract at N holds $deposits wei, genesis balances sum to $genesis_sum wei"
  active="$(bn_get "$bn_url" /eth/v1/beacon/states/genesis/validators |
    python3 -I -c 'import json, sys; print(sum(1 for v in json.load(sys.stdin)["data"] if v["status"].startswith("active")))')"
  [[ "$active" == "$count" ]] && ok "$active genesis validators active at epoch 0" || fail "$active of $count active at genesis"
}

check_forks() {
  local block field
  block="$(rpc "$el_url" eth_getBlockByNumber '["latest",false]')"
  for field in withdrawalsRoot blobGasUsed parentBeaconBlockRoot requestsHash; do
    [[ -n "$(json_get "$field" <<< "$block" 2> /dev/null)" ]] && ok "head block has $field" ||
      fail "head block lacks $field: a fork at E is not active"
  done
}

check_finality
check_bn_pair
check_balances
check_supply
((after_e)) && check_forks
((fails == 0)) || die "verify: $fails check(s) FAILED"
log "verify: all checks OK"
