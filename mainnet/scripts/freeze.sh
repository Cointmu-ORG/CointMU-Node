#!/usr/bin/env bash
# Freeze (migration plan 4.2). `freeze.sh --production <step> ...` runs one production step
# (freeze-production.sh). With --rehearsal, steps 3-8 on the isolated copy:
#   3. P2P firewall of the copy (host/p2p-fw.sh --rehearsal) on, records H3
#   4. stop the miner (miner.stop() over IPC); refuses while transactions are pending
#   5. wait FREEZE_SETTLE_SECONDS, read the head twice: it must not move. That block is N, and the
#      copy's own etherbase mined every block from H3+1 to N
#   6. freeze.json from geth 1.10.26: N, hash, stateRoot, timestamp, mixHash, TD(N), TD(N-1), and
#      from the deposit contract at N: get_deposit_count() (must be 63), get_deposit_root() and its
#      balance (must be 2,016 CMU). Prints its sha256. TTD = TD(N)
#   7. balances-N.json: the balance sample (py/balance_sample.py)
#   8. stop geth with its stop timeout and require "Blockchain stopped" in its log
#
#   freeze.sh [--dry-run] --rehearsal [<extra sample address>...]
# Idempotent: with freeze.json present and geth stopped it only checks the record's sha256.
set -euo pipefail
if [[ " $* " == *" --production "* ]]; then
  args=()
  for arg in "$@"; do [[ "$arg" == --production ]] || args+=("$arg"); done
  exec "$(dirname "$0")/freeze-production.sh" "${args[@]}"
fi
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"

readonly FREEZE_SETTLE_SECONDS=120
readonly STOP_TIMEOUT_SECONDS=120
readonly STATE_DIR="$REHEARSAL_DIR/state"

rehearsal=0 extra=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    0x*) extra+=("$arg") ;;
    *) die "usage: $0 [--dry-run] --rehearsal [<sample address>...] | --production <step> ..." ;;
  esac
done
((rehearsal)) || die "usage: $0 [--dry-run] --rehearsal [<sample address>...] | --production <step> ..."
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

close_p2p() {
  if ((DRY_RUN)); then "$MAINNET_DIR/host/p2p-fw.sh" --rehearsal --dry-run apply; return; fi
  "$MAINNET_DIR/host/p2p-fw.sh" --rehearsal apply
  head_block "$url" > "$STATE_DIR/.h3"
  log "H3 = $(cat "$STATE_DIR/.h3")"
}

stop_miner() {
  local pending
  pending="$(rpc "$url" txpool_status | json_get pending)"
  [[ "$((pending))" == 0 ]] || die "$((pending)) transaction(s) pending: wait until they are mined"
  run geth_attach "$container" 'miner.stop()' > /dev/null
}

pick_n() {
  local first second
  first="$(head_block "$url")"
  ((DRY_RUN)) || sleep "$FREEZE_SETTLE_SECONDS"
  second="$(head_block "$url")"
  [[ "$first" == "$second" ]] || die "head moved from $first to $second after miner.stop(): re-run"
  if ((!DRY_RUN)); then
    python3 -I "$PY_DIR/freeze_checks.py" etherbases --rpc "$url" --from $(($(cat "$STATE_DIR/.h3") + 1)) --to "$second" \
      --allowed "$(throwaway_address)" || die "a block after H3 was not mined by the copy"
    echo "$second" > "$STATE_DIR/.n"
  fi
  log "N = $second"
}

record_freeze() { write_freeze_json "$url" "$(cat "$STATE_DIR/.n")" "$STATE_DIR"; }

sample_balances() {
  # shellcheck disable=SC2086 # DEPOSIT_FUNDERS is a list
  write_balance_sample "$url" "$(cat "$STATE_DIR/.n")" "$STATE_DIR/balances-N.json" \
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

step close-p2p close_p2p
step stop-miner stop_miner
step pick-n pick_n
((DRY_RUN)) && { log "DRY-RUN: freeze.json, balances-N.json, stop geth"; exit 0; }
step record-freeze record_freeze
step sample-balances sample_balances
step stop-geth stop_geth
rm -f "$STATE_DIR/.n" "$STATE_DIR/.h3"
