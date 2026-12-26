#!/usr/bin/env bash
# Checks what users reach after the relaunch (migration plan 4.8). Reads only, sends no transaction.
#   check-services.sh server
#       on each server: geth 1.17 on this server's own chain across N, the pinned beacon genesis, the :8585
#       front, both TLS fronts, and the ports that the telemetry collector reads; after the relaunch also
#       that no P2P firewall of the freeze is left
#   check-services.sh client <gateway-endpoint file>...
#       from any machine that a gateway allows, without host.env: for each gateway the pin, TLS, the
#       allowlist and the chain id; then all of them on the same finalized root
# The explorer, the bot and the log agent are checked by hand (list in mainnet/README.md).
set -euo pipefail

readonly USAGE="usage: check-services.sh server | client <gateway-endpoint file>..."
CHECK_PROXY="$(dirname "$0")/../../devnet/scripts/check-proxy.sh"
readonly CHAIN_1912=0x778
readonly TIMEOUT_SECONDS=10
readonly FINALITY_TRIES=5
readonly FINALITY_WAIT_SECONDS=6
failures=0

# check <what> <command...>
check() {
  local what="$1" out status
  shift
  # Not `if out=$(...)`: that context would switch errexit off, and a failed read would compare as empty.
  set +e
  out="$(set -e; "$@" 2>&1)"
  status=$?
  set -e
  if ((status == 0)); then echo "OK   $what"; else
    echo "FAIL $what"
    [[ -z "$out" ]] || sed 's/^/       /' <<< "$out"
    failures=$((failures + 1))
  fi
}

finish() {
  ((failures == 0)) || { echo "$failures check(s) failed"; exit 1; }
  echo "all checks passed"
  exit 0
}

# front <beacon url> <pin> <rpc url> : prints only what failed.
front() {
  local out
  out="$(CHAIN_ID_HEX="$CHAIN_1912" "$CHECK_PROXY" "$@")" || { grep -vE '^(ok |-- |failures)' <<< "$out"; return 1; }
}

# endpoints <file>... : "<id> <beacon url> <first pin> <rpc url>" per gateway.
endpoints() {
  python3 -I -c '
import json, sys
for path in sys.argv[1:]:
    for e in json.load(open(path)):
        print(e["id"], e["beaconUrl"], e["pins"][0], e["rpcUrl"])' "$@"
}

# finalized <beacon url> <pin> : "<epoch> <root>"
finalized() {
  curl -sf -m "$TIMEOUT_SECONDS" --insecure --pinnedpubkey "sha256//$2" "$1/eth/v1/beacon/states/head/finality_checkpoints" |
    python3 -I -c 'import json, sys; f = json.load(sys.stdin)["data"]["finalized"]; print(f["epoch"], f["root"])'
}

# same_finalized <endpoint lines> : a new epoch may be finalized between two reads, so it tries again.
same_finalized() {
  local try beacon pin seen
  for ((try = 0; try < FINALITY_TRIES; try++)); do
    ((try == 0)) || sleep "$FINALITY_WAIT_SECONDS"
    seen=""
    while read -r _ beacon pin _; do seen+="$(finalized "$beacon" "$pin")"$'\n' || return 1; done <<< "$1"
    [[ "$(sort -u <<< "${seen%$'\n'}" | wc -l)" != 1 ]] || return 0
  done
  echo "different finalized checkpoints:"
  echo "$seen"
  return 1
}

if [[ "${1:-}" == client && $# -ge 2 ]]; then
  shift
  list="$(endpoints "$@")" || { echo "cannot read the endpoint files" >&2; exit 1; }
  while read -r id beacon pin rpc; do check "$id: pin, TLS, allowlist, chain id" front "$beacon" "$pin" "$rpc"; done <<< "$list"
  check "$(wc -l <<< "$list") gateway(s) on the same finalized root" same_finalized "$list"
  finish
fi
[[ "${1:-}" == server && $# == 1 ]] || { echo "ERROR: $USAGE" >&2; exit 1; }

source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"
source "$(dirname "$0")/lib-pos.sh"
readonly LEGACY_URL=http://127.0.0.1:8585
readonly TELEMETRY_CONF=/etc/cointmu-chain/cointmu-chain.conf
readonly MAX_HEAD_LAG=2
readonly UNIT_DIR=/etc/systemd/system
require_root
pos_load mainnet

across_n() {
  local n hash next
  n="$(json_get block < "$MAINNET_STATE_DIR/freeze.json")" hash="$(json_get hash < "$MAINNET_STATE_DIR/freeze.json")"
  [[ "$(rpc "$pos_el_url" eth_chainId)" == "$CHAIN_1912" ]] || die "not chain 1912"
  [[ "$(block_hash "$pos_el_url" "$n")" == "$hash" ]] || die "hash(N) differs"
  next="$(rpc "$pos_el_url" eth_getBlockByNumber "[\"$(to_block_tag $((n + 1)))\",false]")"
  [[ "$(json_get parentHash <<< "$next")" == "$hash" && "$(json_get difficulty <<< "$next")" == 0x0 ]] || die "block N+1 is not a PoS block on N"
}

pinned_genesis() {
  local genesis key
  genesis="$(bn_get "$pos_bn_url" /eth/v1/beacon/genesis)" || die "the beacon node does not answer"
  for key in genesis_time genesis_validators_root; do
    grep -qxF -- "$key=$(json_get "data.$key" <<< "$genesis")" "$PINS_FILE" || die "$key is not the pinned one"
  done
}

# The old front: the PoS head after the relaunch, block N of the read-only node before it.
legacy_front() {
  local head want
  [[ "$(rpc "$LEGACY_URL" eth_chainId)" == "$CHAIN_1912" ]] || die "no answer as chain 1912"
  head="$(head_block "$LEGACY_URL")"
  if [[ -e "$RELAUNCH_MARKER" ]]; then
    want="$(head_block "$pos_el_url")"
    ((head + MAX_HEAD_LAG >= want)) || die "head $head, geth 1.17 is at $want"
  else
    want="$(json_get block < "$MAINNET_STATE_DIR/freeze.json")"
    [[ "$head" == "$want" ]] || die "head $head, before the relaunch it must stay at N = $want"
  fi
}

telemetry() {
  local nodes node
  nodes="$(sed -n 's/^NODES=//p' "$TELEMETRY_CONF")"
  [[ "$nodes" == *"=$pos_el_url"* ]] || die "NODES in $TELEMETRY_CONF does not name $pos_el_url"
  for node in $nodes; do
    [[ "$(rpc "${node#*=}" eth_chainId)" == "$CHAIN_1912" ]] || die "${node%%=*} does not answer: remove the old port from NODES"
  done
}

# After the relaunch neither table of host/p2p-fw.sh may be left, nor its boot unit: outside peers would get no answer.
p2p_open() {
  local tables table unit command left=0
  tables="$(nft list tables inet)" || die "cannot list the nftables tables"
  while read -r table unit command; do
    if grep -qxF "table inet $table" <<< "$tables" || [[ -e "$UNIT_DIR/$unit" ]]; then
      echo "$table still closes P2P: host/p2p-fw.sh $command"
      left=1
    fi
  done <<< "cmu_p2p cointmu-p2p-fw.service remove
cmu_p2p_pos cointmu-p2p-fw-pos.service --pos remove"
  return "$left"
}

pin="$(head -1 "$pos_secrets_dir/tls/pins.txt" 2> /dev/null || true)"
check "geth 1.17: chain 1912, PoS blocks on top of N" across_n
check "beacon node: the pinned genesis" pinned_genesis
check ":8585" legacy_front
check "TLS fronts: pin, TLS, allowlist, chain id" front "https://127.0.0.1:$POS_GATEWAY_BEACON_PORT" "${pin:-none}" "https://127.0.0.1:$POS_GATEWAY_RPC_PORT"
check "telemetry collector reads geth 1.17" telemetry
if [[ -e "$RELAUNCH_MARKER" ]]; then check "P2P is open to outside peers" p2p_open; fi
finish
