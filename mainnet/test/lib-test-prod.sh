#!/usr/bin/env bash
# Shared by test-freeze.sh, test-rollback.sh and test-gateway.sh: a production server with stub geth, PM2, nginx, systemd and
# runuser, all under $work. Source it after lib-test.sh; do not run it.
# shellcheck disable=SC2034,SC2154 # the variables are read by the suites; work and mainnet come from lib-test.sh

# ---- a server: a copy of the scripts without the root check, its state and logs in the work dir ----
mkdir -p "$work/repo" "$work/server/prod/node-data/geth/chaindata" "$work/server/prod/miner-data/geth/chaindata" \
  "$work/server/state" "$work/home/.pm2" "$work/prod-bin" "$work/geth"
cp -R "$mainnet" "$work/repo/mainnet"
cp "$mainnet/../genesis.json" "$work/repo/"
patched="$work/repo/mainnet" state="$work/server/state" prod="$work/server/prod"
sed -i -e 's/^require_root() {$/&\n  return 0/' -e "s#^readonly MAINNET_STATE_DIR=.*#readonly MAINNET_STATE_DIR=$state#" \
  -e "s#^readonly MAINNET_SECRETS_DIR=.*#readonly MAINNET_SECRETS_DIR=$work/secrets#" \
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
[[ "\$*" == *geth* && -e "$work/geth-running" ]] || exit 1
[[ "\$1" != -a ]] || grep -h geth "$prod"/start-cointmu-*.sh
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
  *eth.mining*) cat "$work/geth/mining" 2> /dev/null || echo false ;;
  *eth.blockNumber*) echo 10 ;;
  *net.peerCount*) echo 2 ;;
  *miner.stop*) echo null ;;
esac
EOF
# PM2: the state of the two apps in pm2/<app>; save writes the dump a reboot starts from; stop makes geth
# log a clean stop, unless the test says "unclean".
mkdir -p "$work/pm2" "$work/pm2-logs"
stub "$work/prod-bin/pm2" << EOF
#!/usr/bin/env bash
apps() { for f in "$work"/pm2/*; do n="\$(basename "\$f")"; t="\$(cat "$work/kill-timeout.\$n" 2> /dev/null || cat "$work/kill-timeout" 2> /dev/null || echo 60000)"; e="\${3//@/\$n}"; printf '%s{%s"name":"%s",%s"status":"%s"%s}' "\$sep" "\$1" "\$n" "\$2" "\$(cat "\$f")" "\${e//%T/\$t}"; sep=,; done; }
case "\$1" in
  jlist) echo "[\$(apps '' '"pm2_env":{' ",\"pm_err_log_path\":\"$work/pm2-logs/@\",\"pm_exec_path\":\"$prod/start-@.sh\",\"kill_timeout\":%T}")]" ;;
  save) [[ -e "$work/pm2-save-broken" ]] || echo "[\$(apps '' '' '')]" > "$work/home/.pm2/dump.pm2" ;;
  start) echo online > "$work/pm2/\$2"; touch "$work/geth-running" ;;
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
