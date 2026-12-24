#!/usr/bin/env bash
# Shared by the freeze, the read-only node and the backup (migration plan 4.2). Source it after
# lib.sh; do not run it.
# shellcheck disable=SC2034 # the constants below are read by the scripts that source this file

readonly PROD_RPC_URL="${PROD_RPC_URL:-http://127.0.0.1:8545}"
readonly READONLY_DIR=/var/lib/cointmu-readonly
readonly READONLY_USER=cmu-readonly
readonly READONLY_CONTAINER=cmu-readonly
readonly READONLY_HTTP_PORT=8549
readonly READONLY_AUTH_PORT=8559

# no_p2p_config : a geth 1.10.26 config without any P2P: no listener, no dialling, no discovery.
# Flags alone cannot do it: --maxpeers 0 still opens the port.
no_p2p_config() { printf '[Node.P2P]\nListenAddr = ""\nNoDial = true\nNoDiscovery = true\nMaxPeers = 0\n'; }

head_block() { hex_to_dec "$(rpc "$1" eth_blockNumber)"; }
block_hash() { rpc "$1" eth_getBlockByNumber "[\"$(to_block_tag "$2")\",false]" | json_get hash; }

# prod_geth_running : a geth process of the production user is alive.
prod_geth_running() { pgrep -u "$PROD_USER" -x geth > /dev/null; }

# write_freeze_json <rpc url> <N> <out dir> : freeze.json and its sha256 from geth 1.10.26, which
# still reports the total difficulty. Refuses unless the 63 deposits are in the contract at N.
write_freeze_json() {
  local url="$1" n="$2" out="$3" tag block parent count root balance want_balance
  tag="$(to_block_tag "$n")"
  block="$(rpc "$url" eth_getBlockByNumber "[\"$tag\",false]")"
  parent="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag $((n - 1)))\",false]")"
  count="$(deposit_count "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag")"
  root="$(deposit_root "$url" "$DEPOSIT_CONTRACT_ADDRESS" "$tag")"
  balance="$(hex_to_dec "$(rpc "$url" eth_getBalance "[\"$DEPOSIT_CONTRACT_ADDRESS\",\"$tag\"]")")"
  want_balance="$(python3 -I -c 'import sys; print(int(sys.argv[1]) * 32 * int(sys.argv[2]))' "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" "$WEI_PER_CMU")"
  [[ "$count" == "$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" ]] || die "get_deposit_count() = $count at N, expected $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT"
  [[ "$balance" == "$want_balance" ]] || die "deposit contract balance $balance wei at N"
  python3 -I -c '
import json, sys
b, p = json.loads(sys.argv[1]), json.loads(sys.argv[2])
print(json.dumps({
    "block": int(b["number"], 16), "hash": b["hash"], "state_root": b["stateRoot"],
    "timestamp": int(b["timestamp"], 16), "mix_hash": b["mixHash"],
    "total_difficulty": str(int(b["totalDifficulty"], 16)),
    "total_difficulty_parent": str(int(p["totalDifficulty"], 16)),
    "deposit_contract": sys.argv[3], "deposit_contract_block": int(sys.argv[4]),
    "deposit_count": int(sys.argv[5]), "deposit_root": sys.argv[6], "deposit_balance_wei": sys.argv[7],
}, indent=2))' "$block" "$parent" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK" "$count" "$root" "$balance" \
    > "$out/freeze.json"
  (cd "$out" && sha256sum freeze.json > freeze.json.sha256)
  log "freeze.json written, TTD = TD(N) = $(json_get total_difficulty < "$out/freeze.json"); sha256 $(cut -d' ' -f1 "$out/freeze.json.sha256")"
}

# write_balance_sample <rpc url> <N> <out file> <address>...
write_balance_sample() {
  local url="$1" n="$2" out="$3"
  shift 3
  python3 -I "$PY_DIR/balance_sample.py" take --rpc "$url" --block "$n" --out "$out" --genesis "$MAINNET_DIR/../genesis.json" "$@"
}
