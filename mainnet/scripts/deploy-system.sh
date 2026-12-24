#!/usr/bin/env bash
# The four keyless system contracts (migration plan 4.5; gate G5): EIP-4788, EIP-2935, EIP-7002,
# EIP-7251, after Shanghai (epoch 1) and before E (Cancun). 4788 is first used at E, the other three
# at E+1 (Prague), so one deadline, E, covers all four.
#   fund    writes an UNSIGNED batch: exactly 0.25 CMU (250,000 gas x 1000 gwei) to each keyless sender that
#           has none. The maintainers sign it offline (offline-sign/) and send it themselves.
#           Production: from the deployer. Rehearsal: from the THROWAWAY key, never from the deployer: the
#           rehearsal chain has id 1912 too, so whatever the deployer signs there is valid on the
#           real 1912
#   deploy  submits the EIPs' presigned raw transactions (contracts/system-contracts.json; sha256 and
#           keccak = the EIP's tx hash are checked first) to this server's own geth, and verifies: code
#           keccak = the devnet genesis alloc code at that address, contract nonce 1, sender nonce 1
# E stands only when all four pass; otherwise E must move later (scripts/move-e.sh).
#   deploy-system.sh [--dry-run] --rehearsal  fund --batch <file> | deploy
#   deploy-system.sh [--dry-run] --production fund --batch <file> --nonce <the deployer's next> | deploy
# Production: on one server. geth refuses transactions without a chain id, so `deploy` restarts it with
# --rpc.allow-unprotected-txs and again without it at the end, also when it fails.
# No key is read here. Idempotent: a contract that verifies is skipped, a funded sender too.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-batch.sh"
source "$(dirname "$0")/lib-pos.sh"

readonly USAGE="usage: $0 [--dry-run] --rehearsal|--production fund --batch <file> [--nonce <n>] | deploy"
readonly SENDER_FUNDING_WEI=250000000000000000
readonly TRANSFER_GAS=21000
readonly SECONDS_PER_EPOCH=$((SLOT_DURATION_MS / 1000 * SLOTS_PER_EPOCH))
readonly MINE_WAIT_SECONDS=600
readonly POLL_SECONDS=6

mode="" action="" batch="" nonce=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal | --production) mode="${1#--}"; shift ;;
    --batch) batch="${2:?}"; shift 2 ;;
    --nonce) nonce="${2:?}"; shift 2 ;;
    fund | deploy) action="$1"; shift ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$mode" && -n "$action" && ("$action" == deploy || -n "$batch") ]] || die "$USAGE"
require_root
require_set DEPLOYER_ADDRESS
if [[ "$mode" == rehearsal ]]; then
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  pos_load r-a
  funder="$(throwaway_address)"
  [[ "${funder,,}" != "${DEPLOYER_ADDRESS,,}" ]] || die "the throwaway address is the deployer's: never sign for a rehearsal with it"
else
  start_run_log "$MAINNET_LOG_DIR"
  pos_load mainnet
  funder="$DEPLOYER_ADDRESS"
  require_address DEPLOYER_ADDRESS
  [[ "$action" == deploy || -n "$nonce" ]] || die "--nonce <the deployer's next nonce> is required"
fi
url="$pos_el_url"
if ((DRY_RUN)) && ! pos_running geth; then
  log "DRY-RUN: geth 1.17 does not run yet (start.sh starts it); then an unsigned batch to fund 4 keyless senders, and the 4 pinned deploys"
  exit 0
fi
pos_running geth || die "geth 1.17 is not running: run start.sh first"
genesis_time="$(pin genesis_time)"
e_epoch="$(pin e_epoch)"
contracts_count="$(python3 -I -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["contracts"]))' "$SYSTEM_CONTRACTS_FILE")"

# check_window : on the PoS chain only, after Shanghai and before E.
check_window() {
  local head head_time
  head="$(rpc "$url" eth_getBlockByNumber '["latest",false]')"
  [[ "$(json_get difficulty <<< "$head")" == 0x0 ]] || die "the head of $url is a proof-of-work block"
  head_time="$(hex_to_dec "$(json_get timestamp <<< "$head")")"
  ((head_time >= genesis_time + SECONDS_PER_EPOCH)) || die "Shanghai (epoch 1) is not active yet: wait, then re-run"
  ((head_time < genesis_time + e_epoch * SECONDS_PER_EPOCH)) ||
    die "epoch E=$e_epoch has started: the contracts are late; move E (plan 4.5 step 4)"
}

field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["contracts"][int(sys.argv[2])][sys.argv[3]])' "$SYSTEM_CONTRACTS_FILE" "$1" "$2"; }
balance_of() { hex_to_dec "$(rpc "$url" eth_getBalance "[\"$1\",\"latest\"]")"; }
nonce_of() { rpc "$url" eth_getTransactionCount "[\"$1\",\"latest\"]"; }

deployed() {
  [[ "$(code_keccak "$url" "$2" latest)" == "$(field "$1" code_keccak)" ]] &&
    [[ "$(nonce_of "$2")" == 0x1 ]]
}

write_fundings() {
  local i sender balance targets=()
  for ((i = 0; i < contracts_count; i++)); do
    sender="$(field "$i" sender)"
    ! deployed "$i" "$(field "$i" address)" || continue
    [[ "$(nonce_of "$sender")" == 0x0 ]] || die "$(field "$i" eip) sender nonce spent without the contract: address LOST on this chain (stop, plan 4.5.1)"
    balance="$(balance_of "$sender")"
    [[ "$balance" == 0 || "$balance" == "$SENDER_FUNDING_WEI" ]] || die "$(field "$i" eip) sender holds $balance wei, neither 0 nor 0.25 CMU: check by hand"
    [[ "$balance" != 0 ]] || targets+=("$(field "$i" eip)=$sender")
  done
  ((${#targets[@]} > 0)) || { log "every sender is funded or done: go on with 'deploy'"; return; }
  [[ -n "$nonce" ]] || nonce="$(hex_to_dec "$(nonce_of "$funder")")"
  require_next_nonce "$url" "$funder" "$nonce"
  ((!DRY_RUN)) || { log "DRY-RUN: write ${#targets[@]} unsigned transfers of 0.25 CMU from $funder, first nonce $nonce, to $batch"; return; }
  require_new_file "$batch"
  python3 -I "$PY_DIR/tx_batch.py" fundings --from "$funder" --nonce "$nonce" --gas "$TRANSFER_GAS" \
    --gas-price "$BATCH_GAS_PRICE_WEI" --out "$batch" --value "$SENDER_FUNDING_WEI" "${targets[@]}"
  log "next: the maintainers sign $batch offline with the key of $funder and send it to $url, then: $0 --$mode deploy"
}

receipt_mined() { local r; r="$(rpc "$url" eth_getTransactionReceipt "[\"$1\"]")" && [[ "$r" != null ]]; }

# require_ready <index> : everything about this deploy is right before the first one is sent.
require_ready() {
  local i="$1" eip sender raw
  eip="$(field "$i" eip)" sender="$(field "$i" sender)" raw="$(field "$i" raw_tx)"
  ! deployed "$i" "$(field "$i" address)" || return 0
  [[ "$(nonce_of "$sender")" == 0x0 ]] || die "$eip sender nonce spent without the contract: address LOST on this chain (stop, plan 4.5.1)"
  [[ "$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1][2:])).hexdigest())' "$raw")" == "$(field "$i" raw_tx_sha256)" ]] ||
    die "$eip raw transaction does not match its pinned sha256"
  [[ "$(python3 -I "$PY_DIR/ethcodec.py" keccak "$raw")" == "$(field "$i" tx_hash)" ]] || die "$eip raw transaction is not the EIP's"
  [[ "$(balance_of "$sender")" == "$SENDER_FUNDING_WEI" ]] || die "$eip sender does not hold exactly 0.25 CMU: 'fund' first, and wait until it is mined"
}

deploy_one() {
  local i="$1" eip address hash
  eip="$(field "$i" eip)" address="$(field "$i" address)"
  deployed "$i" "$address" && { log "$eip at $address already deployed and verified"; return; }
  if ((DRY_RUN)); then log "DRY-RUN: submit the $eip deploy"; return; fi
  hash="$(rpc "$url" eth_sendRawTransaction "[\"$(field "$i" raw_tx)\"]")" || die "$eip deploy transaction refused"
  wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "$eip deploy mined" receipt_mined "$hash"
  deployed "$i" "$address" || die "$eip: code or contract nonce wrong after the deploy"
  [[ "$(nonce_of "$(field "$i" sender)")" == 0x1 ]] || die "$eip sender nonce is not 1"
  log "$eip deployed at $address: code = devnet alloc code, contract nonce 1, sender nonce 1"
}

geth_answers() { [[ "$(rpc "$url" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

# unprotected on|off : production only. The rehearsal's geth has the flag from the start.
unprotected() {
  [[ "$mode" == production ]] || return 0
  if [[ "$1" == on ]]; then run touch "$pos_state_dir/allow-unprotected-txs"; else run rm -f "$pos_state_dir/allow-unprotected-txs"; fi
  run systemctl restart cointmu-geth@mainnet.service
  ((DRY_RUN)) || wait_until "$MINE_WAIT_SECONDS" "$POLL_SECONDS" "geth after its restart" geth_answers
}

step check-window check_window
if [[ "$action" == fund ]]; then
  step write-funding-batch write_fundings
  exit 0
fi
for ((i = 0; i < contracts_count; i++)); do step "ready-$(field "$i" eip)" require_ready "$i"; done
trap 'unprotected off' EXIT
step allow-unprotected unprotected on
for ((i = 0; i < contracts_count; i++)); do
  step "deploy-$(field "$i" eip)" deploy_one "$i"
done
log "all $contracts_count system contracts verified: E=$e_epoch may stand"
