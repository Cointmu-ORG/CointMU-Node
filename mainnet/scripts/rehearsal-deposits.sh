#!/usr/bin/env bash
# The 63 rehearsal deposits on the copy (migration plan section 5, "Deposits"). REHEARSAL ONLY:
# refuses on any other host. The throwaway key sends deposit() with 32 CMU for each entry of
# state/deposits-a/b/c.json, the same data check-deposit-data.sh passed (sha256 checked).
# Production deposits are never sent by a script: the maintainers sign them in their wallets.
#   rehearsal-deposits.sh [--dry-run]
# Idempotent: pubkeys already in the contract's logs are skipped; refuses while the throwaway key
# has pending transactions, so a re-run cannot deposit twice. Ends with verify-deposits.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly MINE_WAIT_SECONDS=3600
readonly POLL_SECONDS=10
readonly DEPOSIT_VALUE=32ether

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) die "usage: $0 [--dry-run]" ;;
  esac
done
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
if dry_without "$STATE_DIR/deposit-contract.env" deploy-deposit.sh ||
  dry_without "$STATE_DIR/deposits-checked.sha256" check-deposit-data.sh; then
  log "DRY-RUN: $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT deposits of $DEPOSIT_VALUE from the throwaway key on the copy, then verify-deposits.sh"
  exit 0
fi
# shellcheck source=/dev/null
source "$STATE_DIR/deposit-contract.env" || die "no deposit contract yet: run deploy-deposit.sh --rehearsal"
(cd / && sha256sum --quiet -c "$STATE_DIR/deposits-checked.sha256") ||
  die "deposit files changed or were never checked: run check-deposit-data.sh --rehearsal"
url="$(r_url "$R_EL110_HTTP_PORT")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

no_pending() {
  local address
  address="$(throwaway_address)"
  [[ "$(rpc "$url" eth_getTransactionCount "[\"$address\",\"latest\"]")" == \
    "$(rpc "$url" eth_getTransactionCount "[\"$address\",\"pending\"]")" ]]
}

send_missing() {
  local entry pubkey hash sent=0 nonce
  no_pending || die "the throwaway key has pending transactions: wait until they are mined, then re-run"
  # Explicit nonces: with --async, cast picks the same nonce for back-to-back sends.
  nonce="$(hex_to_dec "$(rpc "$url" eth_getTransactionCount "[\"$(throwaway_address)\",\"pending\"]")")"
  fetch_deposit_logs "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK" \
    "$(hex_to_dec "$(rpc "$url" eth_blockNumber)")" "$work/logs.json"
  python3 -I "$PY_DIR/deposits.py" logged-pubkeys "$work/logs.json" > "$work/done.txt"
  : > "$work/hashes.txt"
  while read -r entry; do
    read -r pubkey creds sig root <<< "$entry"
    if grep -qix -- "$pubkey" "$work/done.txt"; then continue; fi
    if ((DRY_RUN)); then log "DRY-RUN: deposit $pubkey"; continue; fi
    hash="$(cast_send --async --nonce "$nonce" --rpc-url "$url" --mnemonic /secrets/throwaway-mnemonic.txt \
      --mnemonic-index 0 --gas-limit "$DEPOSIT_GAS_LIMIT" --value "$DEPOSIT_VALUE" "$DEPOSIT_CONTRACT_ADDRESS" \
      'deposit(bytes,bytes,bytes,bytes32)' "$pubkey" "$creds" "$sig" "$root")"
    echo "$hash" >> "$work/hashes.txt"
    sent=$((sent + 1)) nonce=$((nonce + 1))
  done < <(python3 -I -c '
import json, sys
for path in sys.argv[1:]:
    for e in json.load(open(path)):
        print(*("0x" + e[k].lower().removeprefix("0x") for k in
                ("pubkey", "withdrawal_credentials", "signature", "deposit_data_root")))
' "$STATE_DIR"/deposits-*.json)
  log "sent $sent deposit(s), $(wc -l < "$work/done.txt") already in the contract"
}

all_mined() {
  local hash receipt
  while read -r hash; do
    receipt="$(rpc "$url" eth_getTransactionReceipt "[\"$hash\"]")" || return 1
    [[ "$receipt" != null ]] || return 1
    [[ "$(json_get status <<< "$receipt")" == 0x1 ]] || die "deposit $hash reverted"
  done < "$work/hashes.txt"
}

step send-deposits send_missing
((DRY_RUN)) && exit 0
step wait-deposits-mined wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "deposits mined" all_mined
"$MAINNET_DIR/scripts/verify-deposits.sh" --rehearsal
