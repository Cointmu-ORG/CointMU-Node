#!/usr/bin/env bash
# Verification of the PoS chain (migration plan 4.9 items 1-3; gate G5):
#   1. finality: lag <= MAX_FINALITY_LAG_EPOCHS and all genesis validators live in the last epoch;
#      bn and bn-b agree and are peered with each other. Production: this server's geth and beacon
#      node have the other two servers as peers, and it custodies every data column
#   2. balances: the sample equal at N on geth 1.17; at the head, differences are listed
#   3. supply: deposit contract balance at N = validators x 32 CMU = the genesis balances, and every
#      genesis validator active
#   --after-e: after Osaka (E+2), each fork on its own epoch, on both layers:
#      beacon: fork_schedule has Deneb/Electra/Fulu at E/E+1/E+2 and the head state is Fulu
#      Cancun, Prague: the first block of the epoch has the fork's header fields, its parent has not
#      Osaka (no header field): eth_config reports it active since time(E+2), with BPO2's blob limit
# Read-only. Exit 1 when any check fails.
#   verify.sh [--dry-run] --rehearsal|--production [--after-e]
# Production: on every server, and compare the printed finalized roots.
# Items 4-6 (1.x RPC replay = G7, app 2.0, a deposit and a withdrawal request after E) are done by hand.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-forks.sh"
source "$(dirname "$0")/lib-pos.sh"

readonly MAX_FINALITY_LAG_EPOCHS=2
readonly CUSTODY_GROUPS=128

after_e=0 fails=0 mode=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal | --production) mode="${arg#--}" ;;
    --after-e) after_e=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal|--production [--after-e]" ;;
  esac
done
[[ -n "$mode" ]] || die "usage: $0 [--dry-run] --rehearsal|--production [--after-e]"
require_root
if [[ "$mode" == rehearsal ]]; then
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  pos_load r-a
  state_dir="$REHEARSAL_DIR/state"
else
  start_run_log "$MAINNET_LOG_DIR"
  pos_load mainnet
  state_dir="$MAINNET_STATE_DIR"
  # shellcheck disable=SC2034 # read by lib-forks.sh
  FORK_VERSION_PREFIX=""
fi
if ((DRY_RUN)) && ! pos_running geth; then
  log "DRY-RUN: geth 1.17 does not run yet (start.sh starts it); then read finality, balances, supply$( ((after_e)) && echo ', forks at E, E+1, E+2' || true)"
  exit 0
fi
el_url="$pos_el_url" bn_url="$pos_bn_url" bn2_url="$(r_url "$R_BN2_HTTP_PORT")"
freeze="$state_dir/freeze.json"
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

check_mesh() {
  local el bn groups
  el="$(rpc "$el_url" net_peerCount)" || el=0x0
  bn="$(peers_on_chain)" || bn=0
  ((el >= pos_peers_wanted && bn == pos_peers_wanted)) && ok "both other servers are peers on both layers" ||
    fail "geth has $((el)) and the beacon node $bn of $pos_peers_wanted peers"
  groups="$(bn_get "$bn_url" /lighthouse/custody/info | json_get custody_group_count)" || groups=0
  [[ "$groups" == "$CUSTODY_GROUPS" ]] && ok "custody of all $groups groups" || fail "custody of $groups groups, not $CUSTODY_GROUPS"
  log "finalized root: $(bn_get "$bn_url" /eth/v1/beacon/states/head/finality_checkpoints | json_get data.finalized)"
}

check_balances() {
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$el_url" --sample "$state_dir/balances-N.json" > /dev/null &&
    ok "balance sample equal at N on geth 1.17" || fail "balance sample differs at N on geth 1.17"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$el_url" --sample "$state_dir/balances-N.json" \
    --block "$(hex_to_dec "$(rpc "$el_url" eth_blockNumber)")" | sed 's/^/  head: /' >&2 || true
}

check_supply() {
  local deposits genesis_sum active
  deposits="$(hex_to_dec "$(rpc "$el_url" eth_getBalance "[\"$(json_get deposit_contract < "$freeze")\",\"$(to_block_tag "$(json_get block < "$freeze")")\"]")")"
  genesis_sum="$(python3 -I "$PY_DIR/beacon_state.py" show "$pos_cc_dir/genesis.ssz" | python3 -I -c '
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

check_finality
if [[ "$mode" == rehearsal ]]; then check_bn_pair; else check_mesh; fi
check_balances
check_supply
((after_e)) && check_forks
((fails == 0)) || die "verify: $fails check(s) FAILED"
log "verify: all checks OK"
