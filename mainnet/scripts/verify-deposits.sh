#!/usr/bin/env bash
# Read-only check of the genesis deposits (migration plan 4.6, deposits step 3). From the
# DepositEvent logs and the contract itself, at a block (default latest; N at the freeze):
#   every expected pubkey deposited once with 32 CMU and the expected credentials; every deposit
#   sent by a DEPOSIT_FUNDERS account; get_deposit_count() = MIN_GENESIS_ACTIVE_VALIDATOR_COUNT (63,
#   so a stranger's deposit fails it); get_deposit_root() = the root of the logged deposits; the
#   contract balance = count x 32 CMU.
# On success writes validators.txt (pubkey:credentials:gwei in deposit order, the genesis input)
# and its sha256 next to the state files.
#
#   verify-deposits.sh [--dry-run] --rehearsal [--at <block>]
#       srv-c only: the copy's RPC (the read-only node after the freeze), state/deposit-contract.env
#       and the rehearsal deposit files.
#   verify-deposits.sh [--dry-run] --rpc <url> --contract-env <file> [--at <block>] <deposit files>...
#       Production: funders from config/deposits.env (R24). --dry-run checks, writes nothing.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

rehearsal=0 url="" contract_env="" at=latest files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) rehearsal=1; shift ;;
    --rpc) url="${2:?}"; shift 2 ;;
    --contract-env) contract_env="${2:?}"; shift 2 ;;
    --at) at="${2:?}"; shift 2 ;;
    -*) die "usage: $0 [--dry-run] --rehearsal [--at <block>] | --rpc <url> --contract-env <file> [--at <block>] <files>..." ;;
    *) files+=("$1"); shift ;;
  esac
done

if ((rehearsal)); then
  require_root
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  # The copy until the freeze; after it (geth stopped at N) the read-only node serves N.
  url="$(r_url "$R_EL110_HTTP_PORT")" contract_env="$REHEARSAL_DIR/state/deposit-contract.env"
  r_running el110 || url="$(r_url "$R_RO_HTTP_PORT")"
  out_dir="$REHEARSAL_DIR/state"
  # shellcheck source=/dev/null
  source "$out_dir/deposits.env" || die "no rehearsal deposits.env"
  files=()
  for set in $R_KEY_SETS; do files+=("$out_dir/deposits-$set.json"); done
else
  # shellcheck source=../config/deposits.env.example
  source "$CONFIG_DIR/deposits.env" || die "$CONFIG_DIR/deposits.env missing (plan 4.6)"
  out_dir="$MAINNET_STATE_DIR"
fi
require_set url contract_env DEPOSIT_FUNDERS
for funder in $DEPOSIT_FUNDERS; do FUNDER="$funder" require_address FUNDER; done
((${#files[@]} > 0)) || die "no deposit files given"
# shellcheck source=/dev/null
source "$contract_env" || die "$contract_env missing"
require_set DEPOSIT_CONTRACT_ADDRESS DEPOSIT_CONTRACT_BLOCK
[[ "$(rpc "$url" eth_chainId)" == "$CHAIN_ID_1912" ]] || die "$url is not chain 1912"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

collect() {
  local to tag hash
  [[ "$at" == latest ]] && to="$(hex_to_dec "$(rpc "$url" eth_blockNumber)")" || to="$at"
  tag="$(to_block_tag "$to")"
  fetch_deposit_logs "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK" "$to" "$work/logs.json"
  echo '{}' > "$work/senders.json"
  while read -r hash; do
    python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); d[sys.argv[2]] = sys.argv[3]; json.dump(d, open(sys.argv[1], "w"))' \
      "$work/senders.json" "$hash" "$(rpc "$url" eth_getTransactionByHash "[\"$hash\"]" | json_get from)"
  done < <(python3 -I -c 'import json, sys; print("\n".join(sorted({l["transactionHash"] for l in json.load(open(sys.argv[1]))})))' "$work/logs.json")
  deposit_count "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag" > "$work/count"
  deposit_root "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag" > "$work/root"
  hex_to_dec "$(rpc "$url" eth_getBalance "[\"$DEPOSIT_CONTRACT_ADDRESS\",\"$tag\"]")" > "$work/balance"
  echo "$to" > "$work/block"
}

check() {
  local count balance want_balance
  count="$(cat "$work/count")" balance="$(cat "$work/balance")"
  want_balance="$(python3 -I -c 'import sys; print(int(sys.argv[1]) * 32 * int(sys.argv[2]))' "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" "$WEI_PER_CMU")"
  [[ "$count" == "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" ]] ||
    die "get_deposit_count() = $count, expected $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"
  [[ "$balance" == "$want_balance" ]] || die "deposit contract balance $balance wei, expected $want_balance"
  python3 -I "$PY_DIR/deposits.py" logs --logs "$work/logs.json" --senders "$work/senders.json" \
    --funders "$DEPOSIT_FUNDERS" --count "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" --root "$(cat "$work/root")" \
    "${files[@]}" > "$work/validators.txt"
  log "deposits verified at block $(cat "$work/block"): $count deposits, root $(cat "$work/root"), balance $balance wei"
}

write_output() {
  if ((DRY_RUN)); then log "DRY-RUN: write $out_dir/validators.txt"; return; fi
  install -m 644 "$work/validators.txt" "$out_dir/validators.txt"
  sha256sum "$out_dir/validators.txt" > "$out_dir/validators.txt.sha256"
  log "genesis validator list $out_dir/validators.txt ($(wc -l < "$out_dir/validators.txt") lines)"
}

step collect-deposits collect
step check-deposits check
step write-validators write_output
