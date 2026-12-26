#!/usr/bin/env bash
# Offline tests of the rollback to PoW (migration plan 4.10): rollback.sh --production, the replay nonces,
# and the relaunch marker of host/gateway.sh that ends the rollback. geth, PM2, nginx, systemd, docker and
# the PoS host scripts are stubs; restoring and pinning a real geth 1.10.26 is in test-freeze.sh.
# No root, no network beyond 127.0.0.1. Needs zstd. Run: mainnet/test/test-rollback.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"
# shellcheck source=lib-test-prod.sh
source "$(dirname "$0")/lib-test-prod.sh"

readonly USER_1=0x00000000000000000000000000000000000000B1 USER_2=0x00000000000000000000000000000000000000B2
readonly CONTRACTS="$mainnet/contracts/system-contracts.json"

# ---- a frozen server with a PoS stack: PoW answers on $url, geth 1.17 on the second fake ----------------
sed -i "s#^readonly POS_UNIT_FILE=.*#readonly POS_UNIT_FILE=$work/pos-unit#" "$patched/scripts/rollback.sh"
sed -i 's/ && EUID != 0//; s/if ((DRY_RUN)); then return; fi # cannot become PROD_USER$//' "$patched/scripts/rollback.sh" # runuser is a stub
sed -i -e "s#^POS_DIR=.*#POS_DIR=$work/pos#" -e "s#^POS_GETH_HTTP_PORT=.*#POS_GETH_HTTP_PORT=$port2#" "$work/config/pos.env"
sed -i -e "s#^readonly ALERT_DIR=.*#readonly ALERT_DIR=$work/alert#" "$patched/scripts/lib-rollback.sh"
sed -i "s#^readonly MAINNET_SECRETS_DIR=.*#readonly MAINNET_SECRETS_DIR=$work/secrets#" "$patched/scripts/lib.sh"
for name in pos-vc tls-gateway; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\n' "$name" "$work" > "$patched/host/$name.sh"
done
printf '#!/usr/bin/env bash\necho "pos-units $*" >> "%s/calls"\nrm "%s/pos-unit"\n' "$work" "$work" > "$patched/host/pos-units.sh"
# Instead of an empty network namespace and a real geth: which datadir was checked, with which archive.
stub "$work/bin/unshare" << EOF
#!/usr/bin/env bash
datadir="\${*: -1}"
echo "check \$datadir" >> "$work/calls"
[[ ! -e "$work/bad-\$(cat "\$datadir/geth/chaindata/data")" ]]
EOF
for app in cointmu-node cointmu-miner; do printf '#!/usr/bin/env bash\n# geth of this server\nexec nice -n 10 geth \\\n  --syncmode full\n' > "$prod/start-$app.sh"; done
chmod 750 "$prod"/start-*.sh

# pow <head> <pin suffix> [<user 1's nonce>] [<keyless balance>] : the PoW chain, N = 10.
pow() {
  python3 -I -c '
import json, sys
out, head, fork, nonce, balance, contracts, user = sys.argv[1:]
keyless = json.load(open(contracts))["contracts"][0]["sender"].lower()
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % (n if n <= 10 else n + int(fork))} for n in range(int(head) + 1)}
json.dump({"block_number": hex(int(head)), "blocks": blocks,
           "accounts": {user.lower(): {"nonce": hex(int(nonce))}, keyless: {"balance": balance}}}, open(out, "w"))' \
    "$work/scenario.json" "$1" "$2" "${3:-0}" "${4:-0x0}" "$CONTRACTS" "$USER_1"
}
# The PoS chain after N: user 1 has nonce 4 in block 12; the pool holds user 1's nonce 5 and user 2's 0.
python3 -I - "$USER_1" "$USER_2" "$work/scenario2.json" "$work/docker/peers" << 'PY'
import json, sys
one, two, chain, pool = sys.argv[1:]
tx = lambda sender, nonce: {"from": sender.lower(), "nonce": hex(nonce), "hash": "0x%064x" % (nonce + 1)}
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % n, "transactions": [tx(one, 4)] if n == 12 else []} for n in range(13)}
json.dump({"block_number": "0xc", "blocks": blocks}, open(chain, "w"))
open(pool, "w").write(json.dumps(json.dumps({"pending": {one: {"5": tx(one, 5)}}, "queued": {two: {"0": tx(two, 0)}}})))
PY
write_freeze() {
  mkdir -p "$state/freeze-steps"
  printf '{"block": 10, "hash": "0x%064x"}\n' 10 > "$state/freeze.json"
  (cd "$state" && sha256sum freeze.json > freeze.json.sha256)
  touch "$state/freeze-steps/stop"
}
pow 10 0
rm "$work/geth-running"; echo stopped | tee "$work/pm2/cointmu-node" > "$work/pm2/cointmu-miner"
rollback() { "$patched/scripts/rollback.sh" --production "$@"; }
absent() { [[ ! -e "$1" ]]; }
tree_hash() { (cd "$work" && find server pm2 home nginx-site config -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum); }
printf 'server {\n  allow 192.0.2.0/24;\n  location / {\n    proxy_pass http://127.0.0.1:8545;\n  }\n}\n' > "$work/nginx-site"

# ---- --dry-run, before and after the freeze -----------------------------------------------------------
before="$(tree_hash)"
for action in check stop-pos restore start-node start-miner pin-file pin nonces open; do
  expect "--dry-run $action before the freeze" 0 "step=rollback-$action end status=ok" rollback "$action" --dry-run
done
[[ "$before" == "$(tree_hash)" && ! -e "$work/calls" ]] && echo "ok   the dry runs changed nothing" ||
  { echo "FAIL a dry run changed a file or called a host script"; failures=$((failures + 1)); }
expect "no --production" 1 "usage" "$patched/scripts/rollback.sh" check
expect "an unknown step" 1 "usage" rollback thaw

# ---- check --------------------------------------------------------------------------------------------
expect "check refuses a server that is not frozen" 1 "not frozen: nothing to roll back" rollback check
write_freeze
touch "$work/pos-unit"
echo 'geth version' >> "$prod/start-cointmu-node.sh"
expect "check refuses a script with two geth lines" 1 "has 2 lines that start geth, not 1" rollback check
expect "so does its dry run" 1 "has 2 lines" rollback check --dry-run
sed -i '$d' "$prod/start-cointmu-node.sh"
echo ' ' >> "$state/freeze.json"
expect "check refuses a changed freeze.json" 1 "does not match its sha256" rollback check
write_freeze
touch "$work/fw-broken"
expect "check refuses without the firewall" 1 "status=fail" rollback check
rm "$work/fw-broken"
expect "stop-pos refuses before check" 1 "step 'check' is not done" rollback stop-pos
expect "check" 0 "can take the pin" rollback check

# ---- stop-pos ----------------------------------------------------------------------------------------
echo '{}' > "$work/scenario2.json.off"; mv "$work/scenario2.json" "$work/scenario2.json.on"; mv "$work/scenario2.json.off" "$work/scenario2.json"
expect "stop-pos stops nothing when the transactions cannot be read" 1 "go on with --pos-txs-unreadable" rollback stop-pos
expect "the gateway was closed before that read, and the PoS stack still runs" 0 "^pos-vc mainnet hold rollback to PoW,tls-gateway remove,$" bash -c "tr '\n' ',' < '$work/calls'"
mv "$work/scenario2.json.on" "$work/scenario2.json"
expect "stop-pos" 0 "slashing DB stay" rollback stop-pos
expect "holds the validator client, removes the gateway, and the units last" 0 "^pos-vc mainnet hold rollback to PoW,.*tls-gateway remove,pos-units remove mainnet,$" bash -c "tr '\n' ',' < '$work/calls'"
list="$state/pos-txs-srv-a.json"
expect "the list has the mined, the pending and the queued transaction" 0 "^3 mined,pending,queued$" python3 -I -c '
import json, sys
found = json.load(open(sys.argv[1]))["transactions"]
print(len(found), ",".join(t["state"] for t in found))' "$list"
cp "$list" "$work/list.first"
expect "stop-pos again keeps the list" 0 "" rollback stop-pos
expect "unchanged" 0 "" cmp "$list" "$work/list.first"

# ---- restore -----------------------------------------------------------------------------------------
echo frozen | tee "$prod/node-data/geth/chaindata/data" > "$prod/miner-data/geth/chaindata/data"
echo node-key > "$prod/node-data/geth/nodekey"
archive="$work/archive"
mkdir -p "$work/stage/geth/chaindata" "$work/stage/bin" "$archive"
echo archived > "$work/stage/geth/chaindata/data"; echo geth > "$work/stage/bin/geth"
cp "$state/freeze.json" "$archive/"; echo '{}' > "$archive/balances-N.json"
for datadir in node-data miner-data; do tar --zstd -cf "$archive/$datadir.tar.zst" -C "$work/stage" geth/chaindata; done
tar --zstd -cf "$archive/kit.tar.zst" -C "$work/stage" ./bin/geth
sums() { (cd "$archive" && find . -type f ! -name SHA256SUMS -printf '%P\n' | sort | xargs sha256sum > SHA256SUMS); }
sums
data_is() { [[ "$(cat "$prod/$1/geth/chaindata/data")" == "$2" ]]; }
restore() { rollback restore --backup "$archive" "$@"; }
expect "restore needs an archive" 1 "needs --backup" rollback restore
: > "$work/calls"
echo x >> "$archive/node-data.tar.zst"
expect "restore refuses a damaged archive" 1 "the frozen data were not touched" restore
expect "before it opens a frozen datadir" 0 "" test ! -s "$work/calls"
tar --zstd -cf "$archive/node-data.tar.zst" -C "$work/stage" geth/chaindata
echo '{"block": 9}' > "$archive/freeze.json"; sums
expect "restore refuses the archive of another freeze" 1 "archive is of another freeze" restore
cp "$state/freeze.json" "$archive/"; sums
touch "$work/geth-running"
expect "restore refuses while the old geth runs" 1 "the old geth runs" restore
rm "$work/geth-running"
expect "restore checks the frozen datadirs" 0 "status=ok" restore
expect "both, in place" 0 "^check $prod/node-data,check $prod/miner-data,$" bash -c "tr '\n' ',' < '$work/calls'"
expect "and leaves no scratch dir" 0 "" absent "$prod/.rollback-restore"
touch "$work/bad-frozen"
expect "a frozen datadir that fails asks for the archive" 1 "run this step again with --from-archive" restore
touch "$work/bad-archived"
expect "an archive that fails too changes nothing" 1 "the old data are unchanged" restore --from-archive
expect "the frozen data are still there" 0 "" data_is node-data frozen
rm "$work/bad-archived"
expect "--from-archive" 0 "miner-data: chain data from the archive" restore --from-archive
expect "the archive's chain data are live" 0 "" data_is node-data archived
expect "the old ones are kept" 0 "frozen" bash -c "cat '$prod'/node-data/geth/chaindata.before-rollback-*/data"
expect "and so is the node key" 0 "node-key" cat "$prod/node-data/geth/nodekey"

# ---- start -------------------------------------------------------------------------------------------
touch "$work/fw-broken"
expect "start-node refuses without the firewall" 1 "status=fail" rollback start-node
expect "and started nothing" 0 "stopped" cat "$work/pm2/cointmu-node"
rm "$work/fw-broken"
expect "start-node" 0 "cointmu-node runs, head 10, 2 peer" rollback start-node
expect "the miner is still off" 0 "stopped" cat "$work/pm2/cointmu-miner"
echo true > "$work/geth/mining"
expect "start-miner" 0 "cointmu-miner runs" rollback start-miner
expect "a reboot starts both" 0 '"cointmu-miner","status":"online".*"cointmu-node","status":"online"' cat "$work/home/.pm2/dump.pm2"

# ---- pin ---------------------------------------------------------------------------------------------
pow 22 0
expect "pin-file waits until N+1 is deep enough" 1 "head 22: wait until 23" rollback pin-file
pow 23 0
expect "pin-file" 0 '"server": "srv-a", "number": 11, "hash": "0x0+b"' rollback pin-file
for label in srv-b srv-c; do sed "s/srv-a/$label/" "$state/pin-srv-a.json" > "$work/pin-$label.json"; done
pin() { rollback pin "$state/pin-srv-a.json" "$work/pin-srv-b.json" "$work/pin-${1:-srv-c}.json"; }
expect "pin refuses the same server twice" 1 "one pin file from each" pin srv-b
sed -i 's/0x00/0x01/' "$work/pin-srv-c.json"
expect "pin refuses servers on different chains" 1 "different chains" pin
sed -i 's/0x01/0x00/' "$work/pin-srv-c.json"
pow 23 5
expect "pin refuses when this server has another block now" 1 "has another block 11 now" pin
expect "the start script is unchanged" 1 "" grep -q requiredblocks "$prod/start-cointmu-node.sh"
pow 23 0
expect "pin" 0 "drop every peer with another block 11" pin
expect "the flag is right after geth" 0 "^exec nice -n 10 geth --eth.requiredblocks 11=0x0{62}0b \\\\$" cat "$prod/start-cointmu-miner.sh"
expect "the rest of the script stays" 0 "^4$" bash -c "wc -l < '$prod/start-cointmu-miner.sh'"
expect "with its mode" 0 "^750$" stat -c %a "$prod/start-cointmu-miner.sh"
expect "pin again adds it once" 0 "has the pin already" pin
expect "once" 0 "^1$" grep -o requiredblocks -c "$prod/start-cointmu-node.sh"
sed -i -E 's/(--eth.requiredblocks) 11=0x0+b/\1 7=0xabc/' "$prod"/start-cointmu-*.sh
expect "a second rollback" 0 "drop every peer with another block 11" pin
expect "keeps the pin of the first one" 0 "^exec nice -n 10 geth --eth.requiredblocks 11=0x0{62}0b,7=0xabc \\\\$" cat "$prod/start-cointmu-node.sh"

# ---- nonces ------------------------------------------------------------------------------------------
for label in srv-b srv-c; do printf '{"server": "%s", "after": 10, "head": null, "transactions": null}\n' "$label" > "$work/txs-$label.json"; done
# signed <file> <sender> <nonce> : as offline-sign/ writes it; the raw bytes only have to match the hash.
signed() {
  python3 -I -c '
import json, sys
sys.path.insert(0, sys.argv[1])
from ethcodec import keccak256
raw = bytes([int(sys.argv[4]) + 1])
json.dump({"chainId": 1912, "from": sys.argv[3], "transactions": [{"nonce": int(sys.argv[4]), "raw": "0x" + raw.hex(), "hash": "0x" + keccak256(raw).hex()}]}, open(sys.argv[2], "w"))' \
    "$mainnet/scripts/py" "$1" "$2" "$3"
}
signed "$work/deposits.signed.json" "$FUNDER" 1
nonces() { rollback nonces --signed "$work/deposits.signed.json" "$@" "$list" "$work/txs-srv-b.json" "$work/txs-srv-c.json"; }
expect "nonces refuses without a signed batch" 1 "give every signed batch file" rollback nonces "$list" "$work/txs-srv-b.json" "$work/txs-srv-c.json"
expect "nonces refuses two lists" 1 "need one list from each of the 3 servers" rollback nonces --signed "$work/deposits.signed.json" "$list" "$work/txs-srv-b.json"
expect "nonces refuses when no server could read the PoS chain" 1 "transactions are unknown" rollback nonces --signed "$work/deposits.signed.json" \
  <(sed 's/srv-b/srv-a/' "$work/txs-srv-b.json") "$work/txs-srv-b.json" "$work/txs-srv-c.json"
echo '{"chainId": 1912, "from": "0x01", "transactions": [{"nonce": 0}]}' > "$work/unsigned.json"
expect "nonces refuses an unsigned batch" 1 "give the signer's output" nonces --signed "$work/unsigned.json"
pow 23 0 4 0x3782dace9d90000
expect "nonces refuses while a keyless sender can deploy" 1 "holds 0.25 CMU or more on PoW" nonces
pow 23 0 4
# Right after `pin`: the states since N are lost, but N itself is on the disk. Every wait brings one block.
python3 -I -c 'import json, sys; p = sys.argv[1]; s = json.load(open(p)); s["lost_states"] = [12, 21]; json.dump(s, open(p, "w"))' "$work/scenario.json"
cat > "$work/bin/sleep" << EOF
#!/usr/bin/env python3
import json
s = json.load(open("$work/scenario.json"))
s["block_number"] = hex(int(s["block_number"], 16) + 1)
json.dump(s, open("$work/scenario.json", "w"))
EOF
chmod +x "$work/bin/sleep"
expect "nonces right after the restart" 1 "$USER_1 must still use nonces 4 to 5" nonces
cp "$work/out" "$work/out.wait"
expect "  waits for new blocks" 0 "waiting for up to 12 new blocks" cat "$work/out.wait"
expect "  until the state of each of the last 12 is there" 0 '"block_number": "0x22"' cat "$work/scenario.json"
rm "$work/bin/sleep"
pow 23 0 4
expect "nonces: mined and pending of user 1" 1 "$USER_1 must still use nonces 4 to 5" nonces --batch-dir "$work/batches"
cp "$work/out" "$work/out.nonces"
expect "the queued one of user 2" 0 "0x00000000000000000000000000000000000000b2 must still use nonces 0 to 0" cat "$work/out.nonces"
expect "the deposit that was only signed" 0 "$FUNDER must still use nonces 0 to 1" cat "$work/out.nonces"
expect "a self-transaction for each nonce, without value" 0 "^4 $USER_1 0 5 $USER_1 0$" python3 -I -c '
import json, sys
batch = json.load(open(sys.argv[1]))
print(*(x for t in batch["transactions"] for x in (t["nonce"], t["to"], t["value"])))' "$work/batches/self-$USER_1.json"
expect "nonces does not overwrite a batch" 1 "exists already" nonces --batch-dir "$work/batches"
expect "open refuses while nonces are open" 1 "step 'nonces' is not done" rollback open
python3 -I -c '
import json, sys
s = json.load(open(sys.argv[1]))
for address in sys.argv[2:]: s["accounts"][address.lower()] = {"nonce": "0x6"}
json.dump(s, open(sys.argv[1], "w"))' "$work/scenario.json" "$USER_1" "$USER_2" "$FUNDER"
expect "nonces passes when all are used" 0 "no PoS transaction can be sent again" nonces

# ---- the relaunch ends it, open finishes it ------------------------------------------------------------
gateway() { "$patched/host/gateway.sh" "$@"; }
cp "$work/nginx-site" "$work/nginx-site.first"
cp "$state/freeze.json" "$work/freeze.keep"
expect "gateway pos needs --relaunch" 1 "no rollback is possible after it" gateway pos
printf '{"block": 10, "hash": "0x%064x"}\n' 99 > "$state/freeze.json"
expect "gateway pos refuses a geth 1.17 with another block N" 1 "another block N" gateway pos --relaunch
printf '{"block": 12, "hash": "0x%064x"}\n' 12 > "$state/freeze.json"
expect "and one that is not past N" 1 "no block after N = 12" gateway pos --relaunch
cp "$work/freeze.keep" "$state/freeze.json"
expect "no marker yet" 0 "" absent "$state/relaunched"
expect "its dry run writes none" 0 "DRY-RUN" gateway pos --relaunch --dry-run
expect "no marker after the dry run" 0 "" absent "$state/relaunched"
cp -R "$state" "$work/state.keep"
expect "gateway pos --relaunch" 0 "RPC front: pos" gateway pos --relaunch
expect "forwards to geth 1.17" 0 "proxy_pass http://127.0.0.1:$port2;" cat "$work/nginx-site"
expect "every rollback step refuses then" 1 "was opened to users" rollback open
expect "also a dry run" 1 "was opened to users" rollback check --dry-run
expect "the front cannot go back to the old chain" 1 "would show users the old chain" gateway restore
expect "nor to the read-only node" 1 "would show users the old chain" gateway readonly
expect "maintenance still works" 0 "RPC front: maintenance" gateway maintenance
rm -r "$state"; mv "$work/state.keep" "$state"; cp "$work/nginx-site.first" "$state/gateway-original.conf"

# The PoS stack of the first attempt, as stop-pos leaves it: a stopped container, data, a raised alert.
mkdir -p "$work/pos/vc" "$work/pos/state" "$work/secrets/slashing-backup" "$work/alert"
touch "$work/pos/vc/.started" "$work/secrets/slashing-backup/mainnet-1.sqlite" "$work/alert/active.head" "$work/alert/head"
stub "$work/bin/docker" << EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "ps -a") cat "$work/docker/stopped" ;;
  ps*) cat "$work/docker/running" 2> /dev/null || true ;;
  logs*) echo "log of \$2" ;;
  rm*) sed -i "/^\$2\$/d" "$work/docker/stopped" ;;
esac
EOF
echo cmu-pos-vc | tee "$work/docker/stopped" > "$work/docker/running"
expect "open refuses while a PoS container runs" 1 "still running: cmu-pos-vc" rollback open
rm "$work/docker/running"
aside() { ls -d "$work"/pos.rolled-back-*/"$1"; }

: > "$work/fw-calls"
expect "open" 0 "PoW 1912 is open again" rollback open
expect "both firewalls are removed" 0 "^p2p-fw remove,p2p-fw --pos remove,$" bash -c "tr '\n' ',' < '$work/fw-calls'"
expect "the front is the first file" 0 "" cmp "$work/nginx-site" "$work/nginx-site.first"
expect "the records are archived" 0 "" bash -c "ls '$state'/rolled-back-*/{freeze.json,freeze-steps/stop,rollback-steps/nonces,pos-txs-srv-a.json}"
expect "a second freeze starts clean" 0 "" absent "$state/freeze.json"
expect "a second PoS stack too" 0 "" absent "$work/pos"
expect "the slashing DB of the first is kept" 0 "" aside vc/.started
expect "with its copies" 0 "" aside slashing-backup/mainnet-1.sqlite
expect "and the last log" 0 "log of cmu-pos-vc" bash -c "cat '$work'/pos.rolled-back-*/logs/cmu-pos-vc.log"
expect "its container is gone: it would hold the next first start" 0 "" test ! -s "$work/docker/stopped"
expect "the alert can speak again" 0 "" absent "$work/alert/active.head"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
