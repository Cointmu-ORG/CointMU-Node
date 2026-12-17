#!/usr/bin/env bash
# Read-only guard for the four keyless deployer accounts of the EIP-4788/2935/7002/7251 system
# contracts on chain 1912 (migration plan, section 4.5.1). Their presigned deploy transactions are
# public. If one is funded and broadcast while 1912 runs London rules, the creation fails (PUSH0),
# nonce 0 is spent and the contract address is lost for good.
#
# Per account it reads the balance, the nonce (latest and pending) and the code at the target.
# It sends no transaction. Levels (exit code = worst level):
#   0 OK        nothing funded, nonces 0 (or the contract is deployed)
#   1 WARN      funded, but below the 0.25 CMU the deploy transaction needs
#   2 CRITICAL  funded with >= 0.25 CMU, or a deploy transaction is pending
#   3 LOST      nonce spent and no code at the target
#   4 ERROR     no configured RPC answers as chain 1912
#
# Usage: guard-keyless.sh [--daily | --no-post]
#   (none)     every 5 minutes: posts when the report changes at WARN or above, repeats
#              CRITICAL/LOST every hour, posts ERROR after it lasted an hour, and posts when it clears
#   --daily    posts the report at any level (a daily heartbeat)
#   --no-post  prints the report only: no webhook, no state change
# Config: $GUARD_ENV (default /etc/cointmu-guard/guard.env), see guard.env.example.
set -euo pipefail

readonly CHAIN_ID_1912=0x778
# 250,000 gas x 1000 gwei: the balance each presigned deploy transaction needs to be mined.
readonly DEPLOY_COST_WEI_HEX=3782dace9d90000
readonly REPEAT_SECONDS=3600
readonly ERROR_GRACE_SECONDS=3600
readonly HTTP_TIMEOUT_SECONDS=10
readonly LEVELS=(OK WARN CRITICAL LOST ERROR)
readonly LEVEL_CRITICAL=2
readonly LEVEL_ERROR=4
# <name> <keyless sender> <contract address>, from the EIP texts.
readonly ACCOUNTS=(
  "EIP-4788 0x0B799C86a49DEeb90402691F1041aa3AF2d3C875 0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02"
  "EIP-2935 0x3462413Af4609098e1E27A490f554f260213D685 0x0000F90827F1C53a10cb7A02335B175320002935"
  "EIP-7002 0x8646861A7cF453dDD086874d622b0696dE5b9674 0x00000961Ef480Eb55e80D19ad83579A64c007002"
  "EIP-7251 0x13d1913d623E6a9D8811736359E50fD31Fe54fCA 0x0000BBdDc7CE488642fb579F8B00f3a590007251"
)

mode="${1:-urgent}"
case "$mode" in
  urgent | --daily | --no-post) ;;
  *) echo "usage: $0 [--daily | --no-post]" >&2; exit 64 ;;
esac

GUARD_ENV="${GUARD_ENV:-/etc/cointmu-guard/guard.env}"
[[ -r "$GUARD_ENV" ]] || { echo "config $GUARD_ENV not readable" >&2; exit 64; }
# shellcheck source=guard.env.example
source "$GUARD_ENV"
: "${RPC_URLS:?RPC_URLS missing in $GUARD_ENV}"
WEBHOOK_FILE="${WEBHOOK_FILE:-/etc/cointmu-guard/discord-webhook-url}"
STATE_DIR="${STATE_DIR:-/var/lib/cointmu-guard-keyless}"

# rpc <url> <method> <params json> : prints the hex result, fails on an error or no answer.
rpc() {
  local reply result
  reply="$(curl -sf -m "$HTTP_TIMEOUT_SECONDS" -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1")" || return 1
  result="$(sed -n 's/.*"result":"\(0x[0-9a-fA-F]*\)".*/\1/p' <<< "$reply")"
  [[ -n "$result" ]] || return 1
  printf '%s\n' "${result,,}"
}

# Hex without 0x and leading zeros ("" for zero).
hex_digits() {
  local h="${1#0x}"
  while [[ "$h" == 0* ]]; do h="${h#0}"; done
  printf '%s' "$h"
}

hex_to_int() {
  local h
  h="$(hex_digits "$1")"
  echo $((16#${h:-0}))
}

# hex_ge <a> <b> : true when a >= b (any size).
hex_ge() {
  local a b
  a="$(hex_digits "$1")" b="$(hex_digits "$2")"
  ((${#a} != ${#b})) && { ((${#a} > ${#b})); return; }
  [[ "$a" > "$b" || "$a" == "$b" ]]
}

pick_rpc() {
  local url
  for url in $RPC_URLS; do
    [[ "$(rpc "$url" eth_chainId '[]' 2> /dev/null)" == "$CHAIN_ID_1912" ]] && { echo "$url"; return; }
  done
  return 1
}

worst=0
report=""

# check_account <url> <name> <sender> <target> : appends one report line, raises $worst.
check_account() {
  local balance nonce pending code level detail
  balance="$(rpc "$1" eth_getBalance "[\"$3\",\"latest\"]")" &&
    nonce="$(rpc "$1" eth_getTransactionCount "[\"$3\",\"latest\"]")" &&
    pending="$(rpc "$1" eth_getTransactionCount "[\"$3\",\"pending\"]")" &&
    code="$(rpc "$1" eth_getCode "[\"$4\",\"latest\"]")" || return 1
  nonce="$(hex_to_int "$nonce")" pending="$(hex_to_int "$pending")"
  detail="balance $balance wei, nonce $nonce, pending nonce $pending"
  if ((nonce > 0)) && [[ "$code" != 0x ]]; then
    level=0 detail="contract deployed; $detail"
  elif ((nonce > 0)); then
    level=3 detail="nonce spent, no code at $4: address lost; $detail"
  elif ((pending > 0)); then
    level=2 detail="deploy transaction pending; $detail"
  elif hex_ge "$balance" "$DEPLOY_COST_WEI_HEX"; then
    level=2 detail="funded with >= 0.25 CMU, deploy can be mined; $detail"
  elif [[ -n "$(hex_digits "$balance")" ]]; then
    level=1 detail="funded below 0.25 CMU; $detail"
  else
    level=0
  fi
  ((level > worst)) && worst=$level
  report+=$'\n'"${LEVELS[$level]} $2 $3: $detail"
}

run_checks() {
  local url entry
  url="$(pick_rpc)" || { worst=$LEVEL_ERROR report=$'\n'"no RPC in RPC_URLS answers as chain 1912"; return; }
  for entry in "${ACCOUNTS[@]}"; do
    # shellcheck disable=SC2086 # entry is three space-separated words by construction
    check_account "$url" $entry ||
      { worst=$LEVEL_ERROR report+=$'\n'"ERROR ${entry%% *}: RPC read failed"; return; }
  done
}

post() {
  local text="$1"
  printf '%s\n' "$text"
  [[ -s "$WEBHOOK_FILE" ]] || return 0
  text="${text//\\/\\\\}" text="${text//\"/\\\"}" text="${text//$'\n'/\\n}"
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" -H 'Content-Type: application/json' \
    --data "{\"content\":\"$text\"}" "$(cat "$WEBHOOK_FILE")" > /dev/null ||
    echo "webhook delivery failed" >&2
}

# Every-5-minute mode: decides from the saved state whether this report is posted.
post_urgent() {
  local message="$1" now last="" last_at=0 since
  now="$(date +%s)"
  install -d -m 700 "$STATE_DIR"
  [[ -s "$STATE_DIR/last" ]] && last="$(cat "$STATE_DIR/last")" last_at="$(stat -c %Y "$STATE_DIR/last")"
  if ((worst == LEVEL_ERROR)); then
    [[ -s "$STATE_DIR/error-since" ]] || echo "$now" > "$STATE_DIR/error-since"
    since="$(cat "$STATE_DIR/error-since")"
    ((now - since >= ERROR_GRACE_SECONDS)) || { printf '%s\n' "$message"; return; }
  else
    rm -f "$STATE_DIR/error-since"
  fi
  if ((worst == 0)); then
    [[ -n "$last" ]] && post "1912 keyless guard resolved: all OK"
    rm -f "$STATE_DIR/last"
    printf '%s\n' "$message"
    return
  fi
  if [[ "$message" != "$last" ]] || ((worst >= LEVEL_CRITICAL && now - last_at >= REPEAT_SECONDS)); then
    post "$message"
    printf '%s\n' "$message" > "$STATE_DIR/last"
  else
    printf '%s\n' "$message"
  fi
}

run_checks
message="1912 keyless guard: ${LEVELS[$worst]}$report"
case "$mode" in
  --no-post) printf '%s\n' "$message" ;;
  --daily) post "$message (daily report)" ;;
  urgent) post_urgent "$message" ;;
esac
exit "$worst"
