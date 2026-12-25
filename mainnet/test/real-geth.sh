#!/usr/bin/env bash
# Sourced by test-freeze.sh when GETH110 is set: a throwaway chain made by a real geth 1.10.26 (chain
# id 1912, fake proof of work, no peers), frozen, backed up, restored, and served read-only. All of
# it in empty network namespaces: the chain can never meet the real 1912.
# shellcheck disable=SC2154 # work, patched, prod, state and here come from test-freeze.sh

export GETH110
rm "$work/bin/sleep" # real time from here on
sed -i -e "s#^PROD_GETH_BIN=.*#PROD_GETH_BIN=$GETH110#" "$work/config/host.env"
chmod 600 "$prod/boot.key" "$prod/miner.key"
rm -rf "$prod/node-data" "$prod/miner-data"

cat > "$work/make-chain.sh" << 'EOF'
#!/usr/bin/env bash
# <datadir> <genesis> <out dir> : a few blocks, then freeze.json and the balance sample at the head.
set -euo pipefail
ip link set lo up
"$GETH110" --datadir "$1" init "$2" 2> /dev/null
"$GETH110" --datadir "$1" --networkid 1912 --nodiscover --maxpeers 0 --fakepow --mine --miner.threads 1 \
  --miner.etherbase 0x00000000000000000000000000000000000000a1 --http --http.port 28545 --authrpc.port 28551 2> "$1/log" &
pid=$!
attach() { "$GETH110" attach --exec "$1" "$datadir/geth.ipc" 2> /dev/null; }
datadir="$1"
trap 'kill -INT "$pid" 2> /dev/null || true' EXIT
# Until its IPC is there, attach prints "Fatal: ...".
until [[ "$(attach eth.blockNumber)" =~ ^([3-9]|[1-9][0-9]+)$ ]]; do sleep 0.5; done
attach 'miner.stop()' > /dev/null
sleep 1
n="$(attach eth.blockNumber)"
python3 -I "$PY/balance_sample.py" take --rpc http://127.0.0.1:28545 --block "$n" --out "$3/balances-N.json" --genesis "$2"
echo "{\"block\": $n, \"hash\": $(attach "eth.getBlock($n).hash")}" > "$3/freeze.json"
kill -INT "$pid"
wait "$pid"
trap - EXIT
grep -q "Blockchain stopped" "$1/log"
EOF
python3 -I -c '
import json, sys
genesis = json.load(open(sys.argv[1]))
genesis["difficulty"] = "0x1"
json.dump(genesis, open(sys.argv[2], "w"))' "$here/../../genesis.json" "$work/throwaway-genesis.json"
export PY="$here/../scripts/py"
expect "real geth: a throwaway chain" 0 "accounts sampled" \
  unshare -n bash "$work/make-chain.sh" "$prod/node-data" "$work/throwaway-genesis.json" "$state"
cp -R "$prod/node-data" "$prod/miner-data"

expect "real geth: backup" 0 "backup in" "$patched/scripts/backup.sh" create --out "$work/real-backup"
restore() { unshare -n "$patched/scripts/backup.sh" restore-test "$work/real-backup" --sample "$1"; }
expect "real geth: both restored nodes are at N with the same balances" 0 "miner-data: restored, head N" restore "$state/balances-N.json"
expect "and the scratch dir is gone" 1 "" compgen -G "$work/restore-test.*"
python3 -I -c '
import json, sys
sample = json.load(open(sys.argv[1]))
next(iter(sample["accounts"].values()))["balance"] += 1
json.dump(sample, open(sys.argv[2], "w"))' "$state/balances-N.json" "$work/wrong-sample.json"
expect "real geth: the restore test finds a wrong balance" 1 "balances differ" restore "$work/wrong-sample.json"

# ---- rollback.sh restore and the pin -----------------------------------------------------------------
# The datadirs belong to an ordinary user, as on the servers: a file of root in them would stop the old geth.
chmod 755 "$work"
chown -R nobody "$prod/node-data" "$prod/miner-data"
mkdir -p "$state/rollback-steps" && touch "$state/rollback-steps/stop-pos"
no_root_file() { [[ -z "$(find "$prod/node-data" "$prod/miner-data" -not -user nobody | tee /dev/stderr)" ]]; }
real_restore() { "$patched/scripts/rollback.sh" --production restore --backup "$work/real-backup" "$@"; }
expect "real geth: rollback restore accepts the frozen datadirs" 0 "miner-data: restored, head N" real_restore
expect "and leaves no file of root in them" 0 "" no_root_file
rm -rf "$prod/node-data/geth/chaindata"
"$GETH110" --datadir "$prod/node-data" init "$work/throwaway-genesis.json" 2> /dev/null
chown -R nobody "$prod/node-data"
expect "real geth: a datadir that lost its blocks is found" 1 "head 0, N is .*" real_restore
expect "real geth: and restored from the archive" 0 "node-data: chain data from the archive" real_restore --from-archive
expect "real geth: after that it is at N" 0 "node-data: restored, head N" real_restore
expect "again without a file of root" 0 "" no_root_file
mkdir "$work/pinned"
expect "real geth: the pin drops a fork that shares N and keeps the servers" 0 "with the pin only the node with the same block" \
  unshare -n bash -c 'ip link set lo up && exec "$@"' _ "$here/pinned-peers.sh" "$GETH110" "$prod/node-data" \
  "$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["block"])' "$state/freeze.json")" "$work/pinned"

# The read-only node's own flags, taken from its --dry-run, and check-readonly.sh against it.
"$patched/scripts/readonly-node.sh" --production --dry-run 2>&1 | sed -n 's/.*DRY-RUN: docker run .* \(--config \/data\)/\1/p' > "$work/ro-args"
mkdir -p "$work/readonly" && cp -R "$prod/node-data/geth" "$work/readonly/" && rm -f "$work/readonly/geth/nodekey"
(source "$patched/scripts/lib-freeze.sh" && no_p2p_config) > "$work/readonly/no-p2p.toml"
cat > "$work/serve-readonly.sh" << 'EOF'
#!/usr/bin/env bash
# <work dir> <check-readonly.sh> [more geth flags] : docker's inspect and exec answer for a real geth.
set -euo pipefail
work="$1" check="$2"; shift 2
ip link set lo up
args="$(cat "$work/ro-args") $*"
printf '#!/usr/bin/env bash\ncase "$1" in inspect) echo "%s" ;; exec) "%s" attach --exec "${*: -2:1}" "%s/readonly/geth.ipc" ;; esac\n' \
  "$args" "$GETH110" "$work" > "$work/bin/docker"
# shellcheck disable=SC2086 # a list of flags
"$GETH110" ${args//\/data/$work/readonly} 2> "$work/ro.log" &
pid=$!
trap 'kill -INT "$pid"; wait "$pid"' EXIT
for _ in $(seq 60); do curl -sf -o /dev/null -H 'Content-Type: application/json' --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' http://127.0.0.1:8549 && break; sleep 0.5; done
"$check" --production
EOF
serve_readonly() { unshare -n bash "$work/serve-readonly.sh" "$work" "$patched/scripts/check-readonly.sh" "$@"; }
expect "real geth: the read-only node passes, the fee cap refuses the test transaction" 0 "raw send refused: tx fee .* exceeds the configured cap" serve_readonly

sed -i 's/^ListenAddr = .*/ListenAddr = "127.0.0.1:30399"/' "$work/readonly/no-p2p.toml"
expect "real geth: with a P2P listener it sends nothing" 1 "no transaction was sent" serve_readonly
