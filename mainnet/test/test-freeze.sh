#!/usr/bin/env bash
# Offline tests of the production freeze: freeze.sh --production, host/gateway.sh, backup.sh,
# readonly-node.sh --production and preflight's firewall check. geth, PM2, nginx, systemd, runuser
# and docker are stubs. No root, no network beyond 127.0.0.1. Needs zstd.
# With GETH110=<path of a geth 1.10.26 binary>, as root, the backup and its restore test, and the
# read-only flags, also run for real on a throwaway chain in an empty network namespace (CI does).
# Run: mainnet/test/test-freeze.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

# ---- a server: a copy of the scripts without the root check, its state and logs in the work dir ----
mkdir -p "$work/repo" "$work/server/prod/node-data/geth/chaindata" "$work/server/prod/miner-data/geth/chaindata" \
  "$work/server/state" "$work/home/.pm2" "$work/prod-bin" "$work/geth"
cp -R "$mainnet" "$work/repo/mainnet"
cp "$mainnet/../genesis.json" "$work/repo/"
patched="$work/repo/mainnet" state="$work/server/state" prod="$work/server/prod"
sed -i -e 's/^require_root() {$/&\n  return 0/' -e "s#^readonly MAINNET_STATE_DIR=.*#readonly MAINNET_STATE_DIR=$state#" \
  -e "s#^readonly MAINNET_LOG_DIR=.*#readonly MAINNET_LOG_DIR=$work/logs#" "$patched/scripts/lib.sh"
sed -i "s#^readonly READONLY_DIR=.*#readonly READONLY_DIR=$work/readonly#" "$patched/scripts/lib-freeze.sh"
printf '#!/usr/bin/env bash\n[[ ! -e "%s/guard-alert" ]]\n' "$work" > "$patched/guard/guard-keyless.sh"
printf '#!/usr/bin/env bash\necho "p2p-fw $*" >> "%s/fw-calls"\n[[ ! -e "%s/fw-broken" ]]\n' "$work" "$work" > "$patched/host/p2p-fw.sh"
export PROD_RPC_URL="$url"

readonly SERVER_1=0x00000000000000000000000000000000000000A1 SERVER_2=0x00000000000000000000000000000000000000a2
readonly STRANGER=0x00000000000000000000000000000000000000ee
prod_env() {
  host_env "$1"
  cat >> "$work/config/host.env" << EOF
PROD_USER=$(id -un)
PROD_PATH=$work/prod-bin
PROD_DIR=$prod
PROD_GETH_BIN=$work/prod-bin/geth
PROD_NODE_APP=cointmu-node
PROD_NODE_DATADIR=node-data
PROD_MINER_APP=cointmu-miner
PROD_MINER_DATADIR=miner-data
MESH_SERVERS="192.0.2.11 192.0.2.12 192.0.2.13"
SERVER_ETHERBASES="$SERVER_1 $SERVER_2"
NGINX_RPC_SITE=$work/nginx-site
READONLY_UPSTREAM=127.0.0.1:$port
GUARD_ENV=/dev/null
EOF
}
prod_env srv-a

stub() { cat > "$1" && chmod +x "$1"; }
stub "$work/bin/runuser" << 'EOF'
#!/usr/bin/env bash
shift 3; exec "$@"
EOF
stub "$work/bin/getent" << EOF
#!/usr/bin/env bash
echo "x:x:1:1::$work/home:/bin/sh"
EOF
stub "$work/bin/pgrep" << EOF
#!/usr/bin/env bash
[[ "\$*" == *geth* && -e "$work/geth-running" ]]
EOF
# sleep: returns at once; moves the head when the test asked for that.
stub "$work/bin/sleep" << EOF
#!/usr/bin/env bash
[[ ! -e "$work/head-moves" ]] || sed -i 's/"block_number": "0xa"/"block_number": "0xb"/' "$work/scenario.json"
EOF
stub "$work/bin/nginx" << EOF
#!/usr/bin/env bash
[[ ! -e "$work/nginx-refuses" ]]
EOF
stub "$work/bin/systemctl" << EOF
#!/usr/bin/env bash
echo "\$*" >> "$work/systemctl-calls"
EOF
stub "$work/prod-bin/geth" << EOF
#!/usr/bin/env bash
datadir="\$(basename "\$(dirname "\${*: -1}")")"
case "\$3" in
  *admin.peers*) cat "$work/geth/peers.\$datadir" 2> /dev/null || echo '""' ;;
  *removePeer*) echo "\$3" >> "$work/geth/removed"; [[ -e "$work/geth/sticky" ]] || rm "$work/geth/peers.\$datadir"; echo true ;;
  *txpool*) cat "$work/geth/pending" 2> /dev/null || echo 0 ;;
  *eth.mining*) echo false ;;
  *miner.stop*) echo null ;;
esac
EOF
# PM2: the state of the two apps in pm2/<app>; save writes the dump a reboot starts from; stop makes geth
# log a clean stop, unless the test says "unclean".
mkdir -p "$work/pm2" "$work/pm2-logs"
stub "$work/prod-bin/pm2" << EOF
#!/usr/bin/env bash
apps() { for f in "$work"/pm2/*; do n="\$(basename "\$f")"; printf '%s{%s"name":"%s",%s"status":"%s"%s}' "\$sep" "\$1" "\$n" "\$2" "\$(cat "\$f")" "\${3//@/\$n}"; sep=,; done; }
case "\$1" in
  jlist) echo "[\$(apps '' '"pm2_env":{' ",\"pm_err_log_path\":\"$work/pm2-logs/@\",\"kill_timeout\":\$(cat "$work/kill-timeout" 2> /dev/null || echo 60000)}")]" ;;
  save) [[ -e "$work/pm2-save-broken" ]] || echo "[\$(apps '' '' '')]" > "$work/home/.pm2/dump.pm2" ;;
  stop)
    echo stopped > "$work/pm2/\$2"
    [[ "\$2" != cointmu-node ]] || rm -f "$work/geth-running"
    [[ -e "$work/unclean" ]] || echo "INFO Blockchain stopped" >> "$work/pm2-logs/\$2" ;;
esac
EOF
# srv-a's own script: it ignores its arguments and stops both. The freeze must not use it.
stub "$prod/soft-shutdown.sh" << EOF
#!/usr/bin/env bash
echo stopped | tee "$work/pm2/cointmu-node" > "$work/pm2/cointmu-miner"
EOF
online() { echo online > "$work/pm2/cointmu-node"; echo online > "$work/pm2/cointmu-miner"; echo "INFO Blockchain stopped" | tee "$work/pm2-logs/cointmu-node" > "$work/pm2-logs/cointmu-miner"; touch "$work/geth-running"; }
online

# chain [miner of block 9] : head 10, two deposits in the contract, blocks mined by the servers.
chain() {
  python3 -I - "$here" "$DEPOSIT_CONTRACT" "$FUNDER" "$SERVER_1" "${1:-$SERVER_2}" > "$work/scenario.json" << 'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
sys.path.insert(0, sys.argv[1] + "/../scripts/py")
import deposits, ethcodec
from test_py import event_log, vector_entries
entries = vector_entries()
count = len(entries)
count_hex = "0x" + (32).to_bytes(32, "big").hex() + (8).to_bytes(32, "big").hex() + count.to_bytes(8, "little").hex().ljust(64, "0")
root = "0x" + deposits.deposit_tree_root([ethcodec.unhex(e["deposit_data_root"]) for e in entries]).hex()
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % n, "stateRoot": "0x%064x" % (n + 100), "timestamp": hex(1000 + n),
                   "mixHash": "0x%064x" % 7, "totalDifficulty": hex(5000 + n), "miner": sys.argv[5] if n == 9 else sys.argv[4],
                   "transactions": []} for n in range(0, 12)}
logs = [dict(event_log(e, i, f"0x{i:064x}"), blockNumber="0x6") for i, e in enumerate(entries)]
print(json.dumps({"block_number": "0xa", "blocks": blocks, "logs": logs,
    "txs": {f"0x{i:064x}": {"from": sys.argv[3]} for i in range(count)},
    "calls": {"0x621fd130": count_hex, "0xc5f2892f": root},
    "accounts": {sys.argv[2].lower(): {"balance": hex(count * 32 * 10**18)},
                 "0x000000000000000000000000000000000000dead": {"nonce": "0x2"}}}))
PY
}
chain
printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=5\n' "$DEPOSIT_CONTRACT" > "$state/deposit-contract.env"
fixture="$here/fixtures/lighthouse-hoodi-0x01-deposits.json"
freeze() { "$patched/scripts/freeze.sh" --production "$@"; }
file_is() { [[ "$(cat "$1")" == "$2" ]] || { echo "$1: $(cat "$1")"; return 1; }; }
absent() { [[ ! -e "$1" ]]; }

# ---- --dry-run reads only -------------------------------------------------------------------------
cat > "$work/nginx-site" << 'EOF'
server {
  listen 8585;
  allow 127.0.0.1;
  deny all;
  location / {
    proxy_pass http://127.0.0.1:8545;
    proxy_set_header Host 'localhost';
  }
}
EOF
cp "$work/nginx-site" "$work/nginx-site.first"
before="$(cd "$work" && find server pm2 home nginx-site -type f -print0 | sort -z | xargs -0 sha256sum)"
for action in gateway close-p2p stop-miner head agree record stop; do
  expect "--dry-run $action needs no earlier step" 0 "DRY-RUN|step=freeze" freeze "$action" --dry-run
done
[[ "$before" == "$(cd "$work" && find server pm2 home nginx-site -type f -print0 | sort -z | xargs -0 sha256sum)" ]] &&
  echo "ok   the dry runs changed nothing" || { echo "FAIL a dry run changed a file"; failures=$((failures + 1)); }

# ---- the steps, in order, with their refusals ------------------------------------------------------
expect "an unknown step is refused" 1 "usage" freeze thaw
expect "gateway refuses before check" 1 "step 'check' is not done" freeze gateway
expect "check refuses without the offline key backup" 1 "back up the key files offline first" freeze check --deployer-nonce 2 "$fixture"
expect "check refuses a wrong deployer nonce" 1 "is 2 on the chain, not 1" freeze check --offline-key-backup-done --deployer-nonce 1 "$fixture"
touch "$work/guard-alert"
expect "check refuses when the keyless guard is not OK" 1 "guard not OK" freeze check --offline-key-backup-done --deployer-nonce 2 "$fixture"
rm "$work/guard-alert"
expect "check passes" 0 "step=freeze-check end status=ok" freeze check --offline-key-backup-done --deployer-nonce 2 "$fixture"

touch "$work/nginx-refuses"
expect "gateway puts the file back when nginx refuses it" 1 "previous one is back" freeze gateway
expect "the site file is the first one" 0 "" cmp "$work/nginx-site" "$work/nginx-site.first"
rm "$work/nginx-refuses"
expect "gateway answers the migration error" 0 "RPC front: maintenance" freeze gateway
expect "with a JSON-RPC error and no proxy" 0 'return 503 .*"code":-32000' cat "$work/nginx-site"
expect "and keeps the client list for later" 0 "deny all" cat "$work/nginx-site"
expect "a repeated gateway step gives the same file" 0 "" freeze gateway
expect "one return line" 0 "^1$" grep -c 'return 503' "$work/nginx-site"

enode="enode://$(printf 'ab%.0s' {1..64})@198.51.100.7:30303"
printf '"192.0.2.12:41000 %s\\n198.51.100.7:30303 %s"\n' "${enode/198.51.100.7/192.0.2.12}" "$enode" > "$work/geth/peers.miner-data"
expect "close-p2p drops the outside peer" 0 "H3 = 10" freeze close-p2p
expect "that one and no server" 0 "^admin.removePeer\(\"$enode\"\)$" cat "$work/geth/removed"
expect "once" 0 "^1$" grep -c removePeer "$work/geth/removed"
expect "after the firewall was on" 0 "p2p-fw apply" cat "$work/fw-calls"
printf '"198.51.100.7:30303 enode://x\\"); admin.stopHTTP(); (\\""\n' > "$work/geth/peers.node-data"
expect "an enode that is not one never reaches the console" 1 "unexpected enode" freeze close-p2p
echo 'Fatal: no ipc' > "$work/geth/peers.node-data"
expect "an unreadable peer list is not an empty one" 1 "cannot read the peers" freeze close-p2p
rm "$work/geth/peers.node-data"
expect "stop-miner refuses after a failed close-p2p" 1 "step 'close-p2p' is not done" freeze stop-miner
expect "close-p2p again" 0 "only server processes are peers" freeze close-p2p

echo 3 > "$work/geth/pending"
expect "stop-miner refuses with pending transactions" 1 "3 pending transaction" freeze stop-miner
echo 1600 > "$work/kill-timeout"
expect "stop-miner refuses when PM2 would kill geth too early" 1 "kills cointmu-miner after 1600 ms" freeze stop-miner --accept-pending
rm "$work/kill-timeout"; touch "$work/unclean"
expect "stop-miner fails when the miner does not stop cleanly, whatever an older log line says" 1 "did not stop cleanly" freeze stop-miner --accept-pending
rm "$work/unclean"; echo online > "$work/pm2/cointmu-miner"
expect "stop-miner records H4" 0 "H4 = 10" freeze stop-miner --accept-pending
expect "the miner app is stopped, the node runs" 0 "" file_is "$work/pm2/cointmu-node" online

touch "$work/head-moves"
expect "head refuses while the head moves" 1 "the head moved from 10 to 11" freeze head
rm "$work/head-moves"; chain
touch "$work/fw-broken"
expect "head refuses without the firewall" 1 "status=fail" freeze head
rm "$work/fw-broken"
expect "head writes this server's file" 0 '"server": "srv-a", "h3": 10, "h4": 10, "head": 10' freeze head
head_file() { printf '{"server": "%s", "h3": %s, "h4": %s, "head": %s, "hash": "0x%064x"}\n' "$1" "$2" "$3" "$4" "${5:-$4}" > "$work/head-$1.json"; }
head_file srv-a 8 8 10; head_file srv-b 8 10 10; head_file srv-c 7 9 10
agree() { freeze agree "$work/head-srv-a.json" "$work/head-srv-b.json" "$work/head-${1:-srv-c}.json"; }
expect "agree refuses the same server twice" 1 "one head file from each" agree srv-b
head_file srv-c 7 9 10 11
expect "agree refuses another hash" 1 "the servers disagree" agree
head_file srv-c 7 9 10; head_file srv-b 8 9 10
expect "agree refuses a block after the last miner stopped" 1 "is not H4 = 9" agree
head_file srv-b 8 10 10; chain "$STRANGER"
expect "agree refuses an outside miner after H3" 1 "block 9 was mined by $STRANGER.* before it is 8" agree
expect "and writes no N" 0 "" absent "$state/n.json"
chain
expect "agree fixes N" 0 "N = 10, 0x0" agree
# srv-a closed at 7, srv-b at 8, srv-c last at 9: an outside block 9 still came in through srv-c.
head_file srv-a 7 8 10; head_file srv-b 8 10 10; head_file srv-c 9 9 10; chain "$STRANGER"
expect "agree allows an outside block from before the last server closed" 0 "blocks 10..10: all mined by the servers" agree
expect "H3 is the last server's" 0 '"h3": 9' cat "$state/n.json"
chain

expect "record writes freeze.json" 0 "TTD = TD\(N\) = 5010" freeze record "$fixture"
expect "with N" 0 '"block": 10' cat "$state/freeze.json"
expect "and validators.txt and the sample" 0 "" test -s "$state/validators.txt" -a -s "$state/balances-N.json"
expect "readonly-node refuses before the stop" 1 "not frozen yet" "$patched/scripts/readonly-node.sh" --production
expect "backup refuses before the stop" 1 "is not frozen" "$patched/scripts/backup.sh" create --out "$work/backup"
touch "$work/pm2-save-broken"; echo '[{"name":"cointmu-node","status":"online"},{"name":"cointmu-miner","status":"stopped"}]' > "$work/home/.pm2/dump.pm2"
expect "stop refuses when PM2 would start a node at boot" 1 "PM2 would start cointmu-node" freeze stop
rm "$work/pm2-save-broken"
expect "stop" 0 "PM2 starts none of them" freeze stop
expect "a stopped server refuses every step" 1 "frozen and stopped already" freeze close-p2p

# ---- the RPC front forwards to the read-only node only at N ----------------------------------------
gateway() { "$patched/host/gateway.sh" "$@"; }
sed -i 's/"block_number": "0xa"/"block_number": "0x9"/' "$work/scenario.json"
expect "gateway readonly refuses a node that is not at N" 1 "is at block 9, not at N = 10" gateway readonly
chain
expect "gateway readonly" 0 "RPC front: readonly" gateway readonly
expect "forwards to the read-only node" 0 "proxy_pass http://127.0.0.1:$port;" cat "$work/nginx-site"
expect "gateway restore" 0 "" gateway restore
expect "gives the first file back" 0 "" cmp "$work/nginx-site" "$work/nginx-site.first"

# ---- the read-only node ----------------------------------------------------------------------------
prod_env srv-b
expect "readonly-node runs on srv-a only" 1 "on srv-a only" "$patched/scripts/readonly-node.sh" --production
prod_env srv-a
expect "readonly-node --dry-run: loopback, no P2P, restarts after a reboot" 0 \
  "docker run -d --name cmu-readonly .*--network host --restart unless-stopped .*--config /data/no-p2p.toml .*--maxpeers 0 .*--http.addr 127.0.0.1 .*--rpc.txfeecap 1e-18" \
  "$patched/scripts/readonly-node.sh" --production --dry-run

# ---- preflight: the firewall is due only from the freeze on ------------------------------------------
preflight() { "$patched/scripts/preflight.sh" "$@"; }
expect "preflight does not ask for the firewall before the freeze" 1 "OK +P2P firewall: due at freeze step 3" preflight
touch "$work/fw-broken"
expect "preflight --after-freeze does" 1 "FAIL P2P firewall missing or wrong" preflight --after-freeze
rm "$work/fw-broken"
expect "and passes it when it is on" 1 "OK +P2P firewall in place" preflight --after-freeze

# ---- backup: what goes in, what never does -----------------------------------------------------------
backup() { "$patched/scripts/backup.sh" "$@"; }
readonly CANARY=canary-this-must-never-be-in-a-backup
mkdir -p "$prod/node-data/keystore"
for file in boot.key miner.key node-data/geth/nodekey node-data/keystore/UTC--1 .env; do echo "$CANARY" > "$prod/$file"; done
echo '["enode://x"]' > "$prod/node-data/geth/static-nodes.json"
touch "$prod/node-data/geth/chaindata/LOCK" "$prod/genesis.json"
echo data > "$prod/node-data/geth/chaindata/000001.ldb"
echo data > "$prod/miner-data/geth/chaindata/000001.ldb"
echo 'geth --nodekey ./boot.key' > "$prod/start-node.sh"
chmod 000 "$prod/boot.key" "$prod/miner.key" # a read of these would fail
expect "backup keys lists the node keys" 0 "$prod/boot.key" backup keys
expect "and the keystore" 0 "$prod/node-data/keystore/UTC--1" backup keys
touch "$work/geth-running"
expect "backup refuses while geth runs" 1 "copy of a running database" backup create --out "$work/backup"
rm "$work/geth-running"
echo 'geth --nodekeyhex abcd' > "$prod/start-old.sh"
expect "backup refuses a script with a key in it" 1 "start-old.sh mentions a key" backup create --out "$work/backup"
expect "backup --dry-run finds that script too" 1 "start-old.sh mentions a key" backup create --dry-run --out "$work/backup"
expect "and writes nothing" 0 "" absent "$work/backup"
rm "$prod/start-old.sh"
expect "backup --dry-run passes a clean kit" 0 "DRY-RUN: archive node-data, miner-data" backup create --dry-run --out "$work/backup"
if [[ $EUID != 0 ]]; then # root reads every file
  chmod 000 "$prod/start-node.sh"
  expect "backup --dry-run does not pass a script it cannot read" 1 "cannot read .*start-node.sh" backup create --dry-run --out "$work/backup"
  chmod 755 "$prod/start-node.sh"
fi
expect "backup create" 0 "Not included: 6 key file" backup create --out "$work/backup"
expect "backup does not overwrite" 1 "exists already" backup create --out "$work/backup"
archived() { for a in "$work"/backup/*.tar.zst; do tar --zstd -tf "$a"; done; }
expect "the archives hold the chain data" 0 "geth/chaindata/000001.ldb" archived
expect "the start scripts and the geth binary" 0 "bin/geth" archived
contents() { for a in "$work"/backup/*.tar.zst; do tar --zstd -xOf "$a"; done; }
expect "no key file's content is in any archive" 1 "" bash -c "$(declare -f contents); work='$work'; contents | grep -a '$CANARY'"
expect "backup verify needs no host.env" 0 "backup OK" env CMU_CONFIG_DIR=/nonexistent "$patched/scripts/backup.sh" verify "$work/backup"
echo x > "$work/backup/extra"
expect "backup verify finds an extra file" 1 "files and SHA256SUMS differ" backup verify "$work/backup"
rm "$work/backup/extra"; cp -R "$work/backup" "$work/backup-bad"; echo x >> "$work/backup-bad/kit.tar.zst"
expect "backup verify finds a damaged file" 1 "kit.tar.zst: FAILED" backup verify "$work/backup-bad"

# ---- with a real geth 1.10.26 ------------------------------------------------------------------------
if [[ -n "${GETH110:-}" ]]; then
  # shellcheck source=real-geth.sh
  source "$here/real-geth.sh"
else
  echo "skip real geth 1.10.26: set GETH110 to its path"
fi

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
