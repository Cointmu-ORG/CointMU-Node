#!/usr/bin/env bash
# Checks the beacon proxy allowlist from a LAN client. Read-only queries must reach Lighthouse
# (any status except 405/400 from nginx), and so must a small voluntary exit, the only write
# allowed; other write and keymanager endpoints must get 405, odd raw paths 400. Exits 1 on any
# mismatch.
# With a pin it checks a TLS front (Phase N): the certificate's SPKI pin, no TLS below 1.2, and
# when an RPC url is given, JSON-RPC through the TLS RPC front.
# Usage: check-proxy.sh [beacon url] [spki pin] [rpc url]
#   check-proxy.sh                                      HTTP beacon proxy, http://$HOST_IP:$BEACON_PORT
#   check-proxy.sh https://<host>:8589 <pin> https://<host>:8588
# CHAIN_ID_HEX=0x778 for a gateway of 1912 (mainnet/scripts/check-services.sh); the default is the devnet.
# Without a beacon url it reads HOST_IP and BEACON_PORT from config/host.env.
set -uo pipefail

HOST_ENV_FILE="$(dirname "$0")/../config/host.env"
# shellcheck source=../config/host.env.example
[[ -n "${1:-}" || ! -f "$HOST_ENV_FILE" ]] || source "$HOST_ENV_FILE"
readonly BASE="${1:-http://${HOST_IP:?pass the beacon url, or create config/host.env}:${BEACON_PORT:?BEACON_PORT missing in config/host.env}}"
readonly PIN="${2:-}"
readonly RPC="${3:-}"
readonly CHAIN_ID_HEX="${CHAIN_ID_HEX:-0x4ab9}"
failures=0
# Self-signed: curl skips CA checks and verifies the SPKI pin instead.
tls=()
[[ -n "$PIN" ]] && tls=(--insecure --pinnedpubkey "sha256//$PIN")

# request <method> <path> [json body] -> prints "<http code> <by>", where <by> is "nginx" for an
# nginx-generated error page and "beacon" otherwise.
request() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-s -m 8 -o - -w '\n%{http_code}' -X "$method" --path-as-is "${tls[@]}")
  [[ -n "$body" ]] && args+=(-H 'Content-Type: application/json' --data "$body")
  local out code
  out="$(curl "${args[@]}" "$BASE$path")"
  code="${out##*$'\n'}"
  if [[ "$out" == *"<center>nginx</center>"* ]]; then echo "$code nginx"; else echo "$code beacon"; fi
}

# expect <reaches|status code> <method> <path> [json body]
expect() {
  local want="$1" method="$2" path="$3" body="${4:-}" got label=FAIL
  got="$(request "$method" "$path" "$body")"
  case "$want" in
    reaches) [[ "$got" == *beacon && "$got" != 000* ]] && label=ok ;;
    *) [[ "$got" == "$want nginx" ]] && label=ok ;;
  esac
  printf '%-4s %-7s %-6s %-72s %s\n' "$label" "$want" "$method" "$path" "$got"
  [[ "$label" == ok ]] || failures=$((failures + 1))
}

head_slot="$(curl -s -m 8 "${tls[@]}" "$BASE/eth/v1/node/syncing" | sed -n 's/.*"head_slot":"\([0-9]*\)".*/\1/p')"
[[ -n "$head_slot" ]] || { echo "beacon proxy at $BASE not answering"; exit 1; }
readonly SLOTS_PER_EPOCH=32
epoch=$((head_slot / SLOTS_PER_EPOCH))

echo "-- read-only: must reach Lighthouse"
expect reaches GET /eth/v1/node/version
expect reaches GET /eth/v1/node/syncing
expect reaches GET /eth/v1/beacon/states/head/finality_checkpoints
expect reaches GET /eth/v1/beacon/states/head/validators
expect reaches GET "/eth/v1/validator/duties/proposer/$epoch"
expect reaches POST "/eth/v1/validator/duties/attester/$epoch" '["0"]'
expect reaches POST "/eth/v1/validator/duties/sync/$epoch" '["0"]'
expect reaches POST "/eth/v1/validator/liveness/$epoch" '["0"]'
expect reaches POST /eth/v1/beacon/states/head/validators '{"ids":["0"]}'
expect reaches POST /eth/v1/beacon/states/head/validator_balances '["0"]'
expect reaches POST /eth/v1/beacon/states/head/validator_identities '["0"]'
expect reaches POST "/eth/v1/beacon/rewards/attestations/$((epoch < 2 ? 0 : epoch - 2))" '["0"]'
expect reaches POST /eth/v1/beacon/rewards/sync_committee/head '["0"]'

echo "-- voluntary exit: the only write, small bodies only"
readonly EXIT_PATH=/eth/v1/beacon/pool/voluntary_exits
# Not a valid exit: the beacon node refuses it, so a live devnet is safe.
expect reaches POST "$EXIT_PATH" '{}'
printf -v big_body '%2000s' ''
expect 413 POST "$EXIT_PATH" "\"${big_body// /1}\""
for method in PUT DELETE PATCH; do
  expect 405 "$method" "$EXIT_PATH" '{}'
done
expect 405 POST "$EXIT_PATH/" '{}'
expect 405 POST "$EXIT_PATH/1" '{}'
expect 405 POST "${EXIT_PATH^^}" '{}'
expect 405 POST /eth/v2/beacon/pool/voluntary_exits '{}'
expect 400 POST "/eth/v1/beacon/pool/attestations/../voluntary_exits" '{}'

echo "-- other writes, block production, keymanager: must be 405"
for pool in attestations attester_slashings proposer_slashings bls_to_execution_changes \
  sync_committees payload_attestations; do
  expect 405 POST "/eth/v1/beacon/pool/$pool" '[]'
  expect 405 POST "/eth/v2/beacon/pool/$pool" '[]'
done
expect 405 POST /eth/v1/beacon/blocks '{}'
expect 405 POST /eth/v2/beacon/blocks '{}'
expect 405 POST /eth/v1/beacon/blinded_blocks '{}'
expect 405 POST /eth/v2/beacon/blinded_blocks '{}'
for path in aggregate_and_proofs beacon_committee_subscriptions sync_committee_subscriptions \
  contribution_and_proofs prepare_beacon_proposer register_validator beacon_committee_selections; do
  expect 405 POST "/eth/v1/validator/$path" '[]'
done
expect 405 POST /eth/v2/validator/aggregate_and_proofs '[]'
expect 405 GET /eth/v3/validator/blocks/1
expect 405 GET /eth/v1/validator/attestation_data?slot=1\&committee_index=0
expect 405 GET /eth/v1/validator/aggregate_attestation?slot=1\&attestation_data_root=0x00
for method in GET POST DELETE; do
  expect 405 "$method" /eth/v1/keystores
  expect 405 "$method" /eth/v1/remotekeys
done
expect 405 POST /eth/v1/validator/0xaa/feerecipient '{}'
expect 405 DELETE /eth/v1/validator/0xaa/gas_limit
expect 405 PUT /eth/v1/node/version
expect 405 POST /lighthouse/database/reconstruct

echo "-- raw-path tricks: must be 400"
expect 400 POST /eth/v1/beacon/states/head/validators/../../../pool/attestations '[]'
expect 400 POST /eth/v1/beacon/states/head%2Fvalidators '[]'
expect 400 GET //eth/v1/node/version

# check <label> <command...>: the command must succeed.
check() {
  local label="$1"; shift
  if "$@" > /dev/null 2>&1; then printf 'ok   %s\n' "$label"; else
    printf 'FAIL %s\n' "$label"; failures=$((failures + 1)); fi
}

rpc_chain_id() {
  grep -q "\"result\":\"$CHAIN_ID_HEX\"" <<< "$(curl -s -m 8 "${tls[@]}" \
    -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$RPC")"
}

if [[ -n "$PIN" ]]; then
  echo "-- TLS"
  check "beacon TLS 1.1 refused" bash -c "! curl -s -m 8 --insecure --tlsv1.1 --tls-max 1.1 '$BASE/eth/v1/node/version'"
  check "beacon wrong pin refused" bash -c "! curl -s -m 8 --insecure --pinnedpubkey sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= '$BASE/eth/v1/node/version'"
  if [[ -n "$RPC" ]]; then
    check "rpc eth_chainId $CHAIN_ID_HEX" rpc_chain_id
    check "rpc GET is 405" bash -c "[[ \$(curl -s -m 8 -o /dev/null -w '%{http_code}' ${tls[*]} '$RPC') == 405 ]]"
  fi
fi

echo "failures: $failures"
((failures == 0))
