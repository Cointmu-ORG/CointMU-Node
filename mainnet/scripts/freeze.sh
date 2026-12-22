#!/usr/bin/env bash
# Freeze record (migration plan 4.2 steps 4-8) for Rehearsal 1, on the isolated copy:
#   4. stop the miner (miner.stop() over IPC); refuses while transactions are pending
#   5. wait FREEZE_SETTLE_SECONDS, read the head twice: it must not move. That block is N
#   6. freeze.json from geth 1.10.26: N, hash, stateRoot, timestamp, mixHash, TD(N), TD(N-1), and
#      from the deposit contract at N: get_deposit_count() (must be 63), get_deposit_root() and its
#      balance (must be 2,016 CMU). Prints its sha256. TTD = TD(N)
#   7. balances-N.json: the balance sample (py/balance_sample.py)
#   8. stop geth with its stop timeout and require "Blockchain stopped" in its log
#
#   freeze.sh [--dry-run] --rehearsal [<extra sample address>...]
# Production (Jan 5) adds steps 1-3 (guard, gateways, P2P) and several processes per server; those
# come with the Rehearsal 2 scripts, so this script refuses without --rehearsal for now.
# Idempotent: with freeze.json present and geth stopped it only checks the record's sha256.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly FREEZE_SETTLE_SECONDS=120
readonly STOP_TIMEOUT_SECONDS=120
readonly STATE_DIR="$REHEARSAL_DIR/state"

rehearsal=0 extra=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    0x*) extra+=("$arg") ;;
    *) die "usage: $0 [--dry-run] --rehearsal [<sample address>...]" ;;
  esac
done
((rehearsal)) || die "production freeze (plan 4.2 steps 1-3) is not in this script yet; use --rehearsal"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
if dry_without "$STATE_DIR/deposit-contract.env" deploy-deposit.sh; then
  log "DRY-RUN: stop the miner on the copy, N = its head after ${FREEZE_SETTLE_SECONDS}s, freeze.json, balances-N.json, stop geth"
  exit 0
fi
# shellcheck source=/dev/null
source "$STATE_DIR/deposit-contract.env" || die "no deposit contract recorded"
# shellcheck source=/dev/null
source "$STATE_DIR/deposits.env" || die "no rehearsal deposits.env"
url="$(r_url "$R_EL110_HTTP_PORT")"
container="${R_CONTAINER_PREFIX}el110"

if [[ -s "$STATE_DIR/freeze.json" ]] && ! r_running el110; then
  (cd "$STATE_DIR" && sha256sum -c freeze.json.sha256) || die "freeze.json changed since the freeze"
  log "already frozen: $(cat "$STATE_DIR/freeze.json.sha256")"
  exit 0
fi
r_running el110 || die "geth 1.10.26 on the copy is not running"

stop_miner() {
  local pending
  pending="$(rpc "$url" txpool_status | json_get pending)"
  [[ "$((pending))" == 0 ]] || die "$((pending)) transaction(s) pending: wait until they are mined"
  run docker exec "$container" geth attach --exec 'miner.stop()' /data/geth.ipc > /dev/null
}

head_block() { hex_to_dec "$(rpc "$url" eth_blockNumber)"; }

pick_n() {
  local first second
  first="$(head_block)"
  ((DRY_RUN)) || sleep "$FREEZE_SETTLE_SECONDS"
  second="$(head_block)"
  [[ "$first" == "$second" ]] || die "head moved from $first to $second after miner.stop(): re-run"
  ((DRY_RUN)) || echo "$second" > "$STATE_DIR/.n"
  log "N = $second"
}

record_freeze() {
  local n tag block parent count root balance
  n="$(cat "$STATE_DIR/.n")" tag="$(to_block_tag "$(cat "$STATE_DIR/.n")")"
  block="$(rpc "$url" eth_getBlockByNumber "[\"$tag\",false]")"
  parent="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag $((n - 1)))\",false]")"
  count="$(deposit_count "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag")"
  root="$(deposit_root "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag")"
  balance="$(hex_to_dec "$(rpc "$url" eth_getBalance "[\"$DEPOSIT_CONTRACT_ADDRESS\",\"$tag\"]")")"
  [[ "$count" == "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" ]] || die "get_deposit_count() = $count at N, expected $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"
  [[ "$balance" == "$(python3 -I -c 'import sys; print(int(sys.argv[1]) * 32 * int(sys.argv[2]))' \
    "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" "$WEI_PER_CMU")" ]] || die "deposit contract balance $balance wei at N"
  python3 -I -c '
import json, sys
b, p = json.loads(sys.argv[1]), json.loads(sys.argv[2])
print(json.dumps({
    "block": int(b["number"], 16), "hash": b["hash"], "state_root": b["stateRoot"],
    "timestamp": int(b["timestamp"], 16), "mix_hash": b["mixHash"],
    "total_difficulty": str(int(b["totalDifficulty"], 16)),
    "total_difficulty_parent": str(int(p["totalDifficulty"], 16)),
    "deposit_contract": sys.argv[3], "deposit_contract_block": int(sys.argv[4]),
    "deposit_count": int(sys.argv[5]), "deposit_root": sys.argv[6], "deposit_balance_wei": sys.argv[7],
}, indent=2))' "$block" "$parent" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK" "$count" "$root" "$balance" \
    > "$STATE_DIR/freeze.json"
  (cd "$STATE_DIR" && sha256sum freeze.json > freeze.json.sha256)
  log "freeze.json written, TTD = TD(N) = $(json_get total_difficulty < "$STATE_DIR/freeze.json"); sha256 $(cut -d' ' -f1 "$STATE_DIR/freeze.json.sha256")"
}

sample_balances() {
  python3 -I "$PY_DIR/balance_sample.py" take --rpc "$url" --block "$(cat "$STATE_DIR/.n")" \
    --out "$STATE_DIR/balances-N.json" --genesis "$MAINNET_DIR/../genesis.json" \
    "$DEPLOYER_ADDRESS" "$WITHDRAWAL_ADDRESS" $DEPOSIT_FUNDERS "$DEPOSIT_CONTRACT_ADDRESS" "${extra[@]}"
}

stop_geth() {
  local since
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  run docker stop -t "$STOP_TIMEOUT_SECONDS" "$container" > /dev/null
  ((DRY_RUN)) && return
  # Not a pipe: under pipefail, grep -q closing early can SIGPIPE docker logs and hide a match.
  grep -q 'Blockchain stopped' < <(docker logs --since "$since" "$container" 2>&1) ||
    die "geth did not log 'Blockchain stopped': the copy may be unclean (plan 4.2 step 8)"
  log "geth 1.10.26 on the copy stopped cleanly at N"
}

step stop-miner stop_miner
step pick-n pick_n
((DRY_RUN)) && { log "DRY-RUN: freeze.json, balances-N.json, stop geth"; exit 0; }
step record-freeze record_freeze
step sample-balances sample_balances
step stop-geth stop_geth
rm -f "$STATE_DIR/.n"
