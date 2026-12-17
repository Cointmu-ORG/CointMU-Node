#!/usr/bin/env bash
# Read-only RPC check (migration plan 4.2.1, gate G10). Read-only itself, except one transaction
# sent to the read-only node on purpose: signed by a fresh, UNFUNDED throwaway key, so even a bug
# could not move funds. Exit 1 when any check fails.
#   1. eth_chainId 0x778, head = N, hash(N) = freeze.json, the balance sample equal at N
#   2. eth_sendRawTransaction with a non-zero fee is refused by the fee cap
#   3. eth_sendTransaction is refused
#   4. no peers (net_peerCount and admin.peers over IPC), and the node runs with the isolation flags
#
#   check-readonly.sh [--dry-run] --rehearsal
#   check-readonly.sh [--dry-run] --rpc <url> --container <name> --freeze <freeze.json> --sample <balances-N.json>
# --dry-run runs the reads and skips the two sends.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly FEE_CAP_ERROR='exceeds the configured cap'
readonly REQUIRED_FLAGS=(--nodiscover '--maxpeers 0' '--rpc.txfeecap 1e-18')
readonly BURN_ADDRESS=0x000000000000000000000000000000000000dEaD

url="" container="" freeze="" sample="" fails=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal)
      url="$(r_url "$R_RO_HTTP_PORT")" container="${R_CONTAINER_PREFIX}ro"
      freeze="$REHEARSAL_DIR/state/freeze.json" sample="$REHEARSAL_DIR/state/balances-N.json"
      require_root
      require_rehearsal_host
      start_run_log "$REHEARSAL_LOG_DIR"
      shift ;;
    --rpc) url="${2:?}"; shift 2 ;;
    --container) container="${2:?}"; shift 2 ;;
    --freeze) freeze="${2:?}"; shift 2 ;;
    --sample) sample="${2:?}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] --rehearsal | --rpc <url> --container <name> --freeze <file> --sample <file>" ;;
  esac
done
require_set url container freeze sample

ok() { log "OK   $*"; }
fail() { log "FAIL $*"; fails=$((fails + 1)); }

check_reads() {
  local n hash head block_hash
  n="$(json_get block < "$freeze")" hash="$(json_get hash < "$freeze")"
  [[ "$(rpc "$url" eth_chainId)" == "$CHAIN_ID_1912" ]] && ok "chain 1912" || fail "eth_chainId is not 0x778"
  head="$(hex_to_dec "$(rpc "$url" eth_blockNumber)")"
  [[ "$head" == "$n" ]] && ok "head = N = $n" || fail "head $head, N is $n"
  block_hash="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$n")\",false]" | json_get hash)"
  [[ "$block_hash" == "$hash" ]] && ok "hash(N) matches freeze.json" || fail "hash(N) $block_hash, freeze.json has $hash"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$url" --sample "$sample" > /dev/null &&
    ok "balance sample equal at N" || fail "balance sample differs at N (balance_sample.py compare)"
}

unfunded_raw_tx() {
  local key
  key="$(docker run --rm --network none --entrypoint cast "$FOUNDRY_IMAGE" wallet new --json | json_get data.0.private_key)"
  docker run --rm --network none --entrypoint cast "$FOUNDRY_IMAGE" mktx --private-key "$key" \
    --chain 1912 --nonce 0 --gas-limit 21000 --gas-price 1gwei --legacy "$BURN_ADDRESS"
}

check_sends() {
  local error
  if ((DRY_RUN)); then log "DRY-RUN: skip the two refused sends"; return; fi
  error="$(rpc "$url" eth_sendRawTransaction "[\"$(unfunded_raw_tx)\"]" 2>&1 > /dev/null)" &&
    { fail "eth_sendRawTransaction was ACCEPTED: the fee cap does not work"; return; }
  [[ "$error" == *"$FEE_CAP_ERROR"* ]] && ok "raw send refused: $error" || fail "raw send refused, but not by the fee cap: $error"
  error="$(rpc "$url" eth_sendTransaction "[{\"from\":\"$BURN_ADDRESS\",\"to\":\"$BURN_ADDRESS\",\"value\":\"0x0\"}]" 2>&1 > /dev/null)" &&
    { fail "eth_sendTransaction was ACCEPTED"; return; }
  ok "eth_sendTransaction refused: $error"
}

check_isolation() {
  local args flag peers
  [[ "$(rpc "$url" net_peerCount)" == 0x0 ]] && ok "net_peerCount 0" || fail "net_peerCount is not 0"
  peers="$(docker exec "$container" geth attach --exec 'admin.peers.length' /data/geth.ipc 2> /dev/null || echo unknown)"
  [[ "$peers" == 0 ]] && ok "admin.peers empty" || fail "admin.peers: $peers"
  args=" $(docker inspect -f '{{join .Args " "}}' "$container") "
  for flag in "${REQUIRED_FLAGS[@]}"; do
    [[ "$args" == *" $flag "* ]] && ok "runs with $flag" || fail "runs without $flag"
  done
  [[ "$args" != *" --mine "* && "$args" != *" --unlock"* ]] && ok "no mining, no unlocked account" || fail "mining or an unlocked account"
}

# Not through step(): the checks count failures in this shell instead of stopping at the first.
check_reads
check_sends
check_isolation
((fails == 0)) || die "read-only check: $fails FAILED (gate G10)"
log "read-only check passed (gate G10)"
