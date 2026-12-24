#!/usr/bin/env bash
# Deposit contract (migration plan 4.5): the canonical creation code pinned in
# contracts/deposit-contract.json (solidity-deposit-contract, solc 0.6.11, no PUSH0).
#
#   deploy-deposit.sh [--dry-run] --rehearsal
#       srv-c only: the throwaway key deploys it on the isolated copy (geth 1.10.26), then the
#       contract is verified and its address and block go to state/deposit-contract.env.
#       Idempotent: a recorded, verified contract is not deployed again.
#   deploy-deposit.sh [--dry-run] --print --nonce <n> --rpc <1912 url> --batch <new file>
#       Production (Dec 23-31, rule R6): writes the unsigned creation for the offline signer
#       (offline-sign/) and prints its data hash and the contract address that follows from the
#       nonce. <n> must be the deployer's next nonce on the chain. No key on any server signs it.
#   deploy-deposit.sh --verify <address> --block <deploy block> --rpc <url> [--out <file>]
#       Read-only check on 1912, at any later time and without an archive node: the deploy block
#       holds the creation transaction with the pinned creation code, the runtime code keccak is
#       the pinned one (the devnet genesis alloc code), and get_deposit_count() and
#       get_deposit_root() match the deposits logged since the deploy block. --out records
#       DEPOSIT_CONTRACT_ADDRESS/BLOCK for the chain config, only while there are 0 deposits.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-batch.sh"

readonly STATE_FILE="$REHEARSAL_DIR/state/deposit-contract.env"
readonly RECEIPT_TIMEOUT_SECONDS=3600
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# geth 1.10.26 mines only tips >= 1 gwei by default (--miner.gasprice).

readonly USAGE="usage: $0 [--dry-run] --rehearsal | --print --nonce <n> --rpc <url> --batch <file> | --verify <address> --block <n> --rpc <url> [--out <file>]"

mode="" address="" block="" rpc_url="" out="" nonce="" batch=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) mode=rehearsal; shift ;;
    --print) mode=print; shift ;;
    --verify) mode=verify address="${2:?}"; shift 2 ;;
    --block) block="${2:?}"; shift 2 ;;
    --rpc) rpc_url="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    --nonce) nonce="${2:?}"; shift 2 ;;
    --batch) batch="${2:?}"; shift 2 ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$mode" ]] || die "$USAGE"

# creation_candidates <block json> : hashes of the block's transactions that create a contract with
# exactly the pinned creation code.
creation_candidates() {
  python3 -I -c '
import json, sys
code = json.load(open(sys.argv[1]))["bytecode"].lower()
for tx in json.load(sys.stdin)["transactions"]:
    if tx["to"] is None and tx["input"].lower() == code:
        print(tx["hash"])' "$DEPOSIT_CONTRACT_FILE" <<< "$1"
}

# created_in <rpc url> <address> <block> : prints the successful transaction of that block that
# created the address from the pinned creation code.
created_in() {
  local block_json hash receipt
  block_json="$(rpc "$1" eth_getBlockByNumber "[\"$(to_block_tag "$3")\",true]")" || die "cannot read block $3"
  [[ "$block_json" != null ]] || die "no block $3 on this node"
  while read -r hash; do
    [[ -n "$hash" ]] || continue
    receipt="$(rpc "$1" eth_getTransactionReceipt "[\"$hash\"]")" || die "cannot read the receipt of $hash"
    [[ "$receipt" != null ]] || die "the node has no receipt of $hash"
    [[ "$(json_get status <<< "$receipt")" == 0x1 ]] || continue
    [[ "$(json_get contractAddress <<< "$receipt" | tr 'A-F' 'a-f')" == "${2,,}" ]] || continue
    echo "$hash"
    return
  done <<< "$(creation_candidates "$block_json")"
  die "no transaction in block $3 created $2 from the canonical creation code"
}

# verify_contract <rpc url> <address> <deploy block> : reads no old state, which a non-archive node
# drops after 128 blocks. The creation transaction proves that the contract started empty; the
# code, count and root are read at the head and must agree with every deposit logged since.
verify_contract() {
  local head tag want have count root logged_count logged_root tx
  head="$(hex_to_dec "$(rpc "$1" eth_blockNumber)")" || die "cannot read the head block"
  tag="$(to_block_tag "$head")"
  want="$(pinned "$DEPOSIT_CONTRACT_FILE" runtime_code_keccak)"
  have="$(code_keccak "$1" "$2" "$tag")" || die "cannot read the code at $2"
  [[ "$have" == "$want" ]] || die "code at $2 has keccak $have, expected $want (not the canonical deposit contract)"
  tx="$(created_in "$1" "$2" "$3")"
  fetch_deposit_logs "$1" "$2" "$3" "$head" "$work/logs.json" || die "cannot read the deposit logs of $2"
  read -r logged_count logged_root <<< "$(python3 -I "$PY_DIR/deposits.py" tree "$work/logs.json")"
  count="$(deposit_count "$1" "$2" "$tag")" || die "get_deposit_count() failed at $2"
  [[ "$count" == "$logged_count" ]] || die "deposit count is $count, but the logs show $logged_count since block $3"
  root="$(deposit_root "$1" "$2" "$tag")" || die "get_deposit_root() failed at $2"
  [[ "$root" == "$logged_root" ]] || die "get_deposit_root() = $root, but the logged deposits give $logged_root"
  log "deposit contract $2 (block $3, transaction $tx) verified: canonical code, $count deposits, root $root"
}

# require_unused <rpc url> <address> : before the contract is recorded for the first time.
require_unused() {
  local count
  count="$(deposit_count "$1" "$2" latest)" || die "get_deposit_count() failed at $2"
  [[ "$count" == 0 ]] || die "deposit contract $2 already has $count deposit(s), expected 0: not recorded"
}

# record_contract <address> <block> <file> : checksummed, because a receipt gives lowercase, the later
# scripts require EIP-55, and the rendered chain config, whose sha256 is pinned, copies the address.
record_contract() {
  local checksummed
  checksummed="$(python3 -I "$PY_DIR/ethcodec.py" checksum "$1")" || die "'$1' is not an address"
  printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=%s\n' "$checksummed" "$2" > "$3"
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
  receipt="$(cast_send --rpc-url "$url" --mnemonic /secrets/throwaway-mnemonic.txt \
    --mnemonic-index 0 --timeout "$RECEIPT_TIMEOUT_SECONDS" --json \
    --create "$(pinned "$DEPOSIT_CONTRACT_FILE" bytecode)")"
  [[ "$(json_get status <<< "$receipt")" == 0x1 ]] || die "deposit contract creation reverted"
  address="$(json_get contractAddress <<< "$receipt")"
  block="$(hex_to_dec "$(json_get blockNumber <<< "$receipt")")"
  verify_contract "$url" "$address" "$block"
  require_unused "$url" "$address"
  record_contract "$address" "$block" "$STATE_FILE"
}

print_batch() {
  require_chain_1912 "$rpc_url"
  require_next_nonce "$rpc_url" "$DEPLOYER_ADDRESS" "$nonce"
  if ((DRY_RUN)); then log "DRY-RUN: write the unsigned creation with nonce $nonce to $batch"; return; fi
  require_new_file "$batch"
  python3 -I "$PY_DIR/tx_batch.py" deposit-contract --from "$DEPLOYER_ADDRESS" --nonce "$nonce" \
    --gas "$DEPOSIT_CONTRACT_GAS_LIMIT" --gas-price "$BATCH_GAS_PRICE_WEI" --out "$batch" "$DEPOSIT_CONTRACT_FILE"
}

case "$mode" in
  rehearsal)
    require_root
    require_rehearsal_host
    start_run_log "$REHEARSAL_LOG_DIR"
    step deploy-deposit-contract deploy_rehearsal
    ;;
  print)
    require_set DEPLOYER_ADDRESS nonce rpc_url batch
    require_address DEPLOYER_ADDRESS
    step write-creation-batch print_batch
    log "next: sign it offline (offline-sign/), then: $0 --verify <address> --block <block> --rpc <url> --out <file>"
    ;;
  verify)
    require_set address block rpc_url
    require_chain_1912 "$rpc_url"
    step verify-deposit-contract verify_contract "$rpc_url" "$address" "$block"
    [[ -z "$out" ]] || step check-unused require_unused "$rpc_url" "$address"
    if [[ -n "$out" ]] && ((DRY_RUN)); then log "DRY-RUN: record the contract in $out"
    elif [[ -n "$out" ]]; then record_contract "$address" "$block" "$out"; fi
    ;;
esac
