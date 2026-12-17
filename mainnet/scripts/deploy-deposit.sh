#!/usr/bin/env bash
# Deposit contract (migration plan 4.5): the canonical creation code pinned in
# contracts/deposit-contract.json (solidity-deposit-contract, solc 0.6.11, no PUSH0).
#
#   deploy-deposit.sh [--dry-run] --rehearsal
#       srv-c only: the throwaway key deploys it on the isolated copy (geth 1.10.26), then the
#       contract is verified and its address and block go to state/deposit-contract.env.
#       Idempotent: a recorded, verified contract is not deployed again.
#   deploy-deposit.sh --print
#       Production (Dec 23-31, rule R6): prints the creation data for the deployer's own wallet.
#       No key on any server signs it.
#   deploy-deposit.sh --verify <address> --block <deploy block> --rpc <url> [--out <file>]
#       Read-only check on any chain: runtime code keccak equals the pinned one (the devnet
#       genesis alloc code), get_deposit_count() = 0 and get_deposit_root() = the empty-tree root
#       at the deploy block. --out records DEPOSIT_CONTRACT_ADDRESS/BLOCK for the chain config.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly STATE_FILE="$REHEARSAL_DIR/state/deposit-contract.env"
readonly RECEIPT_TIMEOUT_SECONDS=3600
# geth 1.10.26 mines only tips >= 1 gwei by default (--miner.gasprice).
readonly TIP=(--priority-gas-price 2gwei)

mode="" address="" block="" rpc_url="" out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) mode=rehearsal; shift ;;
    --print) mode=print; shift ;;
    --verify) mode=verify address="${2:?}"; shift 2 ;;
    --block) block="${2:?}"; shift 2 ;;
    --rpc) rpc_url="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] --rehearsal | --print | --verify <address> --block <n> --rpc <url> [--out <file>]" ;;
  esac
done
[[ -n "$mode" ]] || die "usage: $0 [--dry-run] --rehearsal | --print | --verify <address> --block <n> --rpc <url>"

# verify_contract <rpc url> <address> <deploy block>
verify_contract() {
  local tag want have count root
  tag="$(to_block_tag "$3")"
  want="$(pinned "$DEPOSIT_CONTRACT_FILE" runtime_code_keccak)"
  have="$(code_keccak "$1" "$2" "$tag")" || die "cannot read the code at $2"
  [[ "$have" == "$want" ]] || die "code at $2 has keccak $have, expected $want (not the canonical deposit contract)"
  count="$(deposit_count "$1" "$2" "$tag")" || die "get_deposit_count() failed at $2"
  [[ "$count" == 0 ]] || die "get_deposit_count() = $count at the deploy block, expected 0"
  root="$(deposit_root "$1" "$2" "$tag")" || die "get_deposit_root() failed at $2"
  [[ "$root" == "$(pinned "$DEPOSIT_CONTRACT_FILE" empty_deposit_root)" ]] || die "get_deposit_root() = $root, not the empty tree"
  log "deposit contract $2 (block $3) verified: canonical code, 0 deposits, empty root"
}

deploy_rehearsal() {
  local url receipt
  url="$(r_url "$R_EL110_HTTP_PORT")"
  if [[ -s "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
    log "deposit contract already deployed: $DEPOSIT_CONTRACT_ADDRESS"
    verify_contract "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK"
    return
  fi
  ((DRY_RUN)) && { log "DRY-RUN: throwaway key deploys the pinned creation code on the copy ($url)"; return; }
  receipt="$(cast_run send "${TIP[@]}" --rpc-url "$url" --mnemonic /secrets/throwaway-mnemonic.txt \
    --mnemonic-index 0 --timeout "$RECEIPT_TIMEOUT_SECONDS" --json \
    --create "$(pinned "$DEPOSIT_CONTRACT_FILE" bytecode)")"
  [[ "$(json_get status <<< "$receipt")" == 0x1 ]] || die "deposit contract creation reverted"
  address="$(json_get contractAddress <<< "$receipt")"
  block="$(hex_to_dec "$(json_get blockNumber <<< "$receipt")")"
  verify_contract "$url" "$address" "$block"
  printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=%s\n' "$address" "$block" > "$STATE_FILE"
}

case "$mode" in
  rehearsal)
    require_root
    require_rehearsal_host
    start_run_log "$REHEARSAL_LOG_DIR"
    step deploy-deposit-contract deploy_rehearsal
    ;;
  print)
    require_set DEPLOYER_ADDRESS
    require_address DEPLOYER_ADDRESS
    printf 'Deposit contract creation (plan 4.5), from the deployer %s on chain 1912:\n' "$DEPLOYER_ADDRESS"
    printf '  to:    (none, contract creation)\n  value: 0\n  data:  %s\n' "$(pinned "$DEPOSIT_CONTRACT_FILE" bytecode)"
    printf 'Then: %s --verify <address> --block <block> --rpc <1912 rpc> --out <file>\n' "$0"
    ;;
  verify)
    require_set address block rpc_url
    [[ "$(rpc "$rpc_url" eth_chainId)" == "$CHAIN_ID_1912" ]] || die "$rpc_url is not chain 1912"
    step verify-deposit-contract verify_contract "$rpc_url" "$address" "$block"
    if [[ -n "$out" ]] && ((DRY_RUN)); then log "DRY-RUN: record the contract in $out"
    elif [[ -n "$out" ]]; then printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=%s\n' "$address" "$block" > "$out"; fi
    ;;
esac
