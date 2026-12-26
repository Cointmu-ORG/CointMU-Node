#!/usr/bin/env bash
# Offline tests of rehearsal steps that Rehearsal 1 found wrong: the gas limit of the deposits, geth
# attach in the freeze, and an upgraded datadir after the chain config was rendered again. docker,
# id and sleep are stubs; no real geth or Lighthouse runs. No root, no network beyond 127.0.0.1.
# Run: mainnet/test/test-rehearsal-steps.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

# A copy whose require_root always passes: the real scripts have no such switch.
cp -R "$mainnet" "$work/mainnet"
sed -i 's/^require_root() {$/&\n  return 0/' "$work/mainnet/scripts/lib.sh"
patched="$work/mainnet"
printf '#!/usr/bin/env bash\n[[ "${*: -1}" == cmu-rehearsal ]] && { echo 995; exit; }\nexec %s "$@"\n' "$(command -v id)" > "$work/bin/id"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/sleep"
# nft stub: keeps the last loaded rules, accepts everything.
printf '#!/usr/bin/env bash\ncase "$*" in *list*) cat "$STUB_DIR/nft" ;; "-c -f -") cat > /dev/null ;; "-f "*) cp "$2" "$STUB_DIR/nft" ;; esac\n' > "$work/bin/nft"
chmod +x "$work/bin/"*
sed -i -e "s#^R_EL117_HTTP_PORT=.*#R_EL117_HTTP_PORT=$port#" \
  -e "s#^REHEARSAL_SECRETS_DIR=.*#REHEARSAL_SECRETS_DIR=$work/rehearsal-secrets#" "$work/config/rehearsal.env"
sed -i 's/^GENESIS_FORK_VERSION=.*/GENESIS_FORK_VERSION=0x01020304/' "$work/config/fork-schedule.env"
state="$work/rehearsal/state" cc="$work/rehearsal/chain-config"
mkdir -p "$state" "$cc" "$work/rehearsal-secrets"
echo 0x1111111111111111111111111111111111111111 > "$work/rehearsal-secrets/throwaway-address.txt"
fixture="$here/fixtures/lighthouse-hoodi-0x01-deposits.json"
: > "$work/docker/running"

# ---- deposits: a fixed gas limit ------------------------------------------------------------------
printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=5\n' "$DEPOSIT_CONTRACT" > "$state/deposit-contract.env"
cp "$fixture" "$state/deposits-a.json"
sha256sum "$state/deposits-a.json" > "$state/deposits-checked.sha256"
scenario '{"block_number": "0x80", "results": {"eth_getTransactionReceipt": {"status": "0x1"}}}'
echo "0x$(printf 'ab%.0s' {1..32})" > "$work/docker/send-hash"
: > "$work/docker/calls"
expect "rehearsal-deposits sends both deposits" 1 "sent 2 deposit" "$patched/scripts/rehearsal-deposits.sh"
expect "each deposit has the fixed gas limit" 0 "^2$" grep -cE -- ' send .*--gas-limit 200000 .*deposit\(' "$work/docker/calls"
expect "check-deposit-data tells the maintainers the gas limit" 0 "value 32 CMU and gas limit 200000 each" \
  "$patched/scripts/check-deposit-data.sh" --dry-run "$fixture" "$fixture" "$fixture"

# ---- freeze: geth attach works for the rehearsal uid ----------------------------------------------
cp "$work/config/deposits.env" "$state/deposits.env"
echo cmu-r1-el110 > "$work/docker/running"
expect "freeze stops the miner over IPC" 1 "step=stop-miner end status=ok" "$patched/scripts/freeze.sh" --rehearsal
: > "$work/docker/running"
rm -f "$state/.n" "$state"/freeze.json*

# ---- the chain config rendered again after an upgrade ---------------------------------------------
# render <marker> : another genesis.json with matching pins, as render-chain-config.sh --force leaves it.
render() {
  echo "{\"render\": \"$1\"}" > "$cc/genesis.json"
  (cd "$cc" && sha256sum genesis.json > pins.txt)
  echo "genesis_time=$(($(date +%s) + 900))" >> "$cc/pins.txt"
}
# upgraded <path> : that datadir passed upgrade-el.sh for the config rendered now.
upgraded() { mkdir -p "$work/rehearsal/el117-$1" && sha256sum < "$cc/genesis.json" | cut -d' ' -f1 > "$work/rehearsal/el117-$1/.passed"; }
python3 -I -c '
import json
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % n, "stateRoot": "0x%064x" % (n + 100),
                   "miner": "0x%040x" % 0xa0, "transactions": []} for n in range(1, 11)}
print(json.dumps({"block_number": "0xa", "blocks": blocks, "accounts": {"0x%040x" % 0xa0: {"balance": "0x1"}}}))' > "$work/scenario.json"
printf '{"block": 10, "hash": "0x%064x", "state_root": "0x%064x"}\n' 10 110 > "$state/freeze.json"
python3 -I "$mainnet/scripts/py/balance_sample.py" take --rpc "$url" --block 10 --out "$state/balances-N.json" --random 1 --scan-blocks 5 > /dev/null 2>&1
upgrade() { "$patched/scripts/upgrade-el.sh" --rehearsal --path direct; }
start() { "$patched/scripts/start.sh" --rehearsal "$@"; }
inits() { grep -c -- ' init --datadir ' "$work/docker/calls" || true; }

render first; upgraded direct; upgraded import
echo "$work/rehearsal/el117-direct" > "$state/el117-datadir"
: > "$work/docker/calls"
expect "a datadir upgraded for this config is only re-checked" 0 "head N=10" upgrade
expect "and not initialised again" 0 "^0$" inits
expect "start uses both upgraded datadirs" 0 "el117-import:/data" start --dry-run

render second
expect "start refuses a datadir upgraded for another config" 1 "run upgrade-el.sh again" start
expect "upgrade-el accepts the new config" 0 "head N=10" upgrade
expect "after one geth init" 0 "^1$" inits
expect "start no longer refuses, and copies pair 1 instead of the outdated import" 0 "el117-b:/data" start --dry-run

# ---- the rollback on the copy, at the end of Rehearsal 2 -------------------------------------------
readonly SENDER=0x00000000000000000000000000000000000000B1
python3 -I - "$work/scenario.json" "$work/docker/peers" "$SENDER" << 'PY'
import json, sys
chain, pool, sender = sys.argv[1:]
tx = {"from": sender.lower(), "nonce": "0x2", "hash": "0x01"}
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % n, "transactions": [tx] if n == 11 else []} for n in range(9, 200)}
# The restart with the pin happens at block 26: it loses the states since N.
json.dump({"block_number": "0xb", "blocks": blocks, "lost_states": [11, 24]}, open(chain, "w"))
open(pool, "w").write(json.dumps(json.dumps({"pending": {}, "queued": {}})))
PY
# The copy mines while a script waits.
cat > "$work/bin/sleep" << EOF
#!/usr/bin/env python3
import json
path = "$work/scenario.json"
s = json.load(open(path))
s["block_number"] = hex(int(s["block_number"], 16) + 5)
json.dump(s, open(path, "w"))
EOF
rm -f "$state"/peers-*/* ; rm -rf "$state/pos-txs-rehearsal.json"
printf 'cmu-r1-%s\n' vc-a el117 > "$work/docker/running"
rehearse_rollback() { "$patched/scripts/rollback.sh" --rehearsal "$@"; }
: > "$work/docker/calls"
expect "rollback --rehearsal --dry-run" 0 "mine past N = 10, pin block 11" rehearse_rollback --dry-run
expect "stops and starts nothing" 1 "" grep -E '^(run|stop|rm) ' "$work/docker/calls"
expect "rollback --rehearsal" 0 "rollback rehearsed" rehearse_rollback
cp "$work/out" "$work/out.rollback"
expect "after the restart it waits for the state that the nonces need" 0 "waiting for up to 12 new blocks" cat "$work/out.rollback"
expect "it lists the open nonces" 0 "$SENDER 0 3" cat "$work/out.rollback"
expect "stops the gateway and the PoS containers first" 0 "^cmu-r1-gateway cmu-r1-vc-a cmu-r1-el117 cmu-r1-el110 $" \
  bash -c "grep '^stop' '$work/docker/calls' | sed 's/.* //' | tr '\n' ' '"
expect "then restarts geth 1.10.26 with block N+1 pinned" 0 "run -d --name cmu-r1-el110 .*--maxpeers 0 .*--eth.requiredblocks 11=0x0{62}0b$" cat "$work/docker/calls"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
