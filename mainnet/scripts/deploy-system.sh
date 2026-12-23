#!/usr/bin/env bash
# The four keyless system contracts (migration plan 4.5; gate G5): EIP-4788, EIP-2935, EIP-7002,
# EIP-7251, after Shanghai (epoch 1) and before E (Cancun). 4788 is first used at E, the other three
# at E+1 (Prague), so one deadline, E, covers all four. Per contract:
#   1. fund its keyless sender with exactly 0.25 CMU (250,000 gas x 1000 gwei) from the throwaway key
#   2. submit the EIP's presigned raw transaction (contracts/system-contracts.json; its sha256 and
#      keccak = the EIP's tx hash are checked first) to the rehearsal geth only
#   3. verify: code keccak = the devnet genesis alloc code at that address, contract nonce 1,
#      sender nonce 1
# E stands only when all four pass; otherwise E must move later (plan 4.5 step 4).
#   deploy-system.sh [--dry-run] --rehearsal
# Production (private window, deployer funds the senders) comes with the Rehearsal 2 scripts.
# Idempotent: a contract that already verifies is skipped; a funded sender is not funded again.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly SENDER_FUNDING_WEI=250000000000000000
readonly SECONDS_PER_EPOCH=$((SLOT_DURATION_MS / 1000 * SLOTS_PER_EPOCH))
readonly MINE_WAIT_SECONDS=600
readonly POLL_SECONDS=6

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    *) die "usage: $0 [--dry-run] --rehearsal" ;;
  esac
done
((${rehearsal:-0})) || die "production system-contract deploy is not in this script yet; use --rehearsal"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
url="$(r_url "$R_EL117_HTTP_PORT")"
if ((DRY_RUN)) && ! r_running el117; then
  log "DRY-RUN: geth 1.17 does not run yet (start.sh starts it); then fund 4 keyless senders and submit the 4 pinned deploys"
  exit 0
fi
r_running el117 || die "geth 1.17 is not running: run start.sh first"
genesis_time="$(sed -n 's/^genesis_time=//p' "$CC_DIR/pins.txt")"
e_epoch="$(sed -n 's/^e_epoch=//p' "$CC_DIR/pins.txt")"
contracts_count="$(python3 -I -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["contracts"]))' "$SYSTEM_CONTRACTS_FILE")"

check_window() {
  local head_time
  head_time="$(hex_to_dec "$(rpc "$url" eth_getBlockByNumber '["latest",false]' | json_get timestamp)")"
  ((head_time >= genesis_time + SECONDS_PER_EPOCH)) || die "Shanghai (epoch 1) is not active yet: wait, then re-run"
  ((head_time < genesis_time + e_epoch * SECONDS_PER_EPOCH)) ||
    die "epoch E=$e_epoch has started: the contracts are late; move E (plan 4.5 step 4)"
}

field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["contracts"][int(sys.argv[2])][sys.argv[3]])' "$SYSTEM_CONTRACTS_FILE" "$1" "$2"; }

deployed() {
  [[ "$(code_keccak "$url" "$2" latest)" == "$(field "$1" code_keccak)" ]] &&
    [[ "$(rpc "$url" eth_getTransactionCount "[\"$2\",\"latest\"]")" == 0x1 ]]
}

receipt_mined() { local r; r="$(rpc "$url" eth_getTransactionReceipt "[\"$1\"]")" && [[ "$r" != null ]]; }

# deploy_one <index>
deploy_one() {
  local i="$1" eip sender address raw balance hash
  eip="$(field "$i" eip)" sender="$(field "$i" sender)" address="$(field "$i" address)" raw="$(field "$i" raw_tx)"
  deployed "$i" "$address" && { log "$eip at $address already deployed and verified"; return; }
  [[ "$(rpc "$url" eth_getTransactionCount "[\"$sender\",\"latest\"]")" == 0x0 ]] ||
    die "$eip sender nonce spent without the contract: address LOST on this chain (stop, plan 4.5.1)"
  [[ "$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1][2:])).hexdigest())' "$raw")" == "$(field "$i" raw_tx_sha256)" ]] ||
    die "$eip raw transaction does not match its pinned sha256"
  [[ "$(python3 -I "$PY_DIR/ethcodec.py" keccak "$raw")" == "$(field "$i" tx_hash)" ]] || die "$eip raw transaction is not the EIP's"
  balance="$(hex_to_dec "$(rpc "$url" eth_getBalance "[\"$sender\",\"latest\"]")")"
  if ((DRY_RUN)); then log "DRY-RUN: fund $sender with 0.25 CMU (has $balance wei), submit $eip deploy"; return; fi
  if [[ "$balance" != "$SENDER_FUNDING_WEI" ]]; then
    [[ "$balance" == 0 ]] || die "$eip sender holds $balance wei, neither 0 nor 0.25 CMU: check by hand"
    cast_send --rpc-url "$url" --mnemonic /secrets/throwaway-mnemonic.txt --mnemonic-index 0 \
      --value "$SENDER_FUNDING_WEI" "$sender" > /dev/null
  fi
  hash="$(rpc "$url" eth_sendRawTransaction "[\"$raw\"]")" || die "$eip deploy transaction refused"
  wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "$eip deploy mined" receipt_mined "$hash"
  deployed "$i" "$address" || die "$eip: code or contract nonce wrong after the deploy"
  [[ "$(rpc "$url" eth_getTransactionCount "[\"$sender\",\"latest\"]")" == 0x1 ]] || die "$eip sender nonce is not 1"
  log "$eip deployed at $address: code = devnet alloc code, contract nonce 1, sender nonce 1"
}

step check-window check_window
for ((i = 0; i < contracts_count; i++)); do
  step "deploy-$(field "$i" eip)" deploy_one "$i"
done
log "all $contracts_count system contracts verified: E=$e_epoch may stand"
