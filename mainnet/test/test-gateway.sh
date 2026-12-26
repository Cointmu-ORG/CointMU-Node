#!/usr/bin/env bash
# Tests the TLS gateway (host/tls-gateway.sh with nginx/tls-gateway.conf) and check-services.sh against a
# fake geth and beacon node on 127.0.0.1. nginx is real: the pinned image, started by tls-gateway.sh's own
# docker command. With NGINX_BIN=<path> that nginx runs instead, without docker.
# Needs curl, openssl, python3 and docker. Run: mainnet/test/test-gateway.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"
trap 'kill "$fake_pid" "$fake2_pid" "$(cat "$work/nginx.pid" 2> /dev/null)" 2> /dev/null || true
  [[ -n "${NGINX_BIN:-}" ]] || "$real_docker" rm -f cmu-pos-gateway > /dev/null 2>&1 || true
  rm -rf "$work"' EXIT

readonly OWN_IP=192.0.2.11 RPC_PORT=18688 BEACON_PORT=18689
readonly RPC_FRONT="https://127.0.0.1:$RPC_PORT" BEACON_FRONT="https://127.0.0.1:$BEACON_PORT"
readonly FLOOD_REQUESTS=400

# ---- the two maps are the devnet's --------------------------------------------------------------------
maps() { sed -n '/map "$request_method:$uri"/,/^ *}/p; /map $request_uri/,/^ *}/p' "$1" | sed 's/^ *//'; }
expect "the allowlist has both maps" 0 "^2$" bash -c "$(declare -f maps); maps '$mainnet/nginx/tls-gateway.conf' | grep -c '^map '"
expect "and they are the devnet's" 0 "" diff <(maps "$mainnet/nginx/tls-gateway.conf") <(maps "$mainnet/../devnet/nginx/beacon-proxy.conf")

# ---- a server: a copy of the scripts without the root check, all paths under $work -------------------------
mkdir -p "$work/repo" "$work/state" "$work/pos/chain-config" "$work/tmp"
cp -R "$mainnet" "$work/repo/mainnet"
cp -R "$mainnet/../devnet" "$work/repo/devnet"
patched="$work/repo/mainnet"
sed -i -e 's/^require_root() {$/&\n  return 0/' -e "s#=/var/lib/cointmu-mainnet-secrets#=$work/secrets#" \
  -e "s#=/var/lib/cointmu-mainnet\$#=$work/state#" "$patched/scripts/lib.sh"
sed -i -e "s#^readonly LEGACY_URL=.*#readonly LEGACY_URL=http://127.0.0.1:$port2#" \
  -e "s#^readonly TELEMETRY_CONF=.*#readonly TELEMETRY_CONF=$work/telemetry.conf#" \
  -e "s#^readonly FINALITY_WAIT_SECONDS=.*#readonly FINALITY_WAIT_SECONDS=0#" "$patched/scripts/check-services.sh"
sed -i "s#^readonly UNIT_DIR=.*#readonly UNIT_DIR=$work/units#" "$patched/scripts/check-services.sh"
sed -i -e "s#^POS_DIR=.*#POS_DIR=$work/pos#" -e "s#^POS_\(GETH\|BN\)_HTTP_PORT=.*#POS_\1_HTTP_PORT=$port#" \
  -e "s#^POS_GATEWAY_USER=.*#POS_GATEWAY_USER=$(id -un)#" -e "s#^POS_GATEWAY_RPC_PORT=.*#POS_GATEWAY_RPC_PORT=$RPC_PORT#" \
  -e "s#^POS_GATEWAY_BEACON_PORT=.*#POS_GATEWAY_BEACON_PORT=$BEACON_PORT#" "$work/config/pos.env"
host_env srv-a
printf 'MESH_SERVERS="%s 192.0.2.12 192.0.2.13"\nGATEWAY_CLIENTS=""\n' "$OWN_IP" >> "$work/config/host.env"
clients() { sed -i "s#^GATEWAY_CLIENTS=.*#GATEWAY_CLIENTS=\"$1\"#" "$work/config/host.env"; }
printf '#!/usr/bin/env bash\necho "2: eth0    inet %s/24 scope global eth0"\n' "$OWN_IP" > "$work/bin/ip"
# install without root: the owner stays the caller, also in the group.
cat > "$work/bin/install" << 'EOF'
#!/usr/bin/env bash
args=()
while (($#)); do case "$1" in -o | -g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
exec /usr/bin/install "${args[@]}"
EOF
chmod +x "$work/bin/ip" "$work/bin/install"
rm "$work/bin/docker"
real_docker="$(command -v docker || true)"
if [[ -n "${NGINX_BIN:-}" ]]; then
  cat > "$work/bin/docker" << EOF
#!/usr/bin/env bash
echo "\$*" >> "$work/docker/calls"
case "\$1" in
  inspect) [[ -e "$work/nginx.pid" ]] ;;
  stop) kill "\$(cat "$work/nginx.pid")"; while [[ -e "$work/nginx.pid" ]]; do sleep 0.1; done ;;
  run)
    sed -e "s# /tmp/# $work/tmp/#; s#$work/tmp/nginx.pid#$work/nginx.pid#; s# /tls/# $work/pos/gateway/tls/#" "$work/pos/gateway/nginx.conf" > "$work/nginx.conf"
    "$NGINX_BIN" -p "$work" -e stderr -c "$work/nginx.conf" 2>> "$work/nginx.log" ;;
esac
EOF
  chmod +x "$work/bin/docker"
else
  # shellcheck source=../config/images.env
  (source "$mainnet/config/images.env" && docker pull --quiet "$NGINX_IMAGE" > /dev/null)
fi

# N = 10; geth 1.17 is at 12, the beacon node knows the pinned genesis.
readonly ROOT=0xaaaa
pos_chain() { # <file> <head> <difficulty of block 11> <finalized root> : both a geth and a beacon node
  python3 -I -c '
import json, sys
out, head, difficulty, finalized, root = sys.argv[1:]
h = lambda n: "0x%064x" % n
blocks = {hex(n): {"number": hex(n), "hash": h(n), "parentHash": h(n - 1), "difficulty": difficulty if n == 11 else "0x0"} for n in range(9, int(head) + 1)}
json.dump({"block_number": hex(int(head)), "blocks": blocks, "beacon": {
    "/eth/v1/node/syncing": {"data": {"head_slot": "6400"}},
    "/eth/v1/beacon/genesis": {"data": {"genesis_time": "1000", "genesis_validators_root": root}},
    "/eth/v1/beacon/states/head/finality_checkpoints": {"data": {"finalized": {"epoch": "98", "root": finalized}}}}}, open(out, "w"))' \
    "$1" "$2" "$3" "$4" "$ROOT"
}
pos_chain "$work/scenario.json" 12 0x0 0xf1
printf '{"block": 10, "hash": "0x%064x"}\n' 10 > "$work/state/freeze.json"
printf 'genesis_time=1000\ngenesis_validators_root=%s\n' "$ROOT" > "$work/pos/chain-config/pins.txt"

# ---- keys and pins ------------------------------------------------------------------------------------
gateway() { "$patched/host/tls-gateway.sh" "$@"; }
secrets="$work/secrets" endpoint="$work/secrets/gateway-endpoint-srv-a.json"
clients 192.0.2.50
expect "start refuses without keys" 1 "init first" gateway start
expect "init --dry-run" 0 "DRY-RUN: create the keys" gateway init --dry-run
expect "writes nothing" 1 "" test -e "$secrets/tls"
expect "init" 0 "keys and certificate created" gateway init
cp "$work/out" "$work/out.init"
expect "names no address in its log" 1 "" grep -F "$OWN_IP" "$work/out.init"
expect "only root reads the keys and the endpoint" 0 "^600 600 600 700 $" bash -c "stat -c %a '$secrets'/tls/key.pem '$secrets'/tls/spare-key.pem '$endpoint' '$secrets/tls' | tr '\n' ' '"
expect "the endpoint is what the app build takes" 0 "^srv-a internal https://$OWN_IP:$RPC_PORT https://$OWN_IP:$BEACON_PORT 2$" python3 -I -c '
import json, sys
(e,) = json.load(open(sys.argv[1]))
print(e["id"], e["kind"], e["rpcUrl"], e["beaconUrl"], len(set(e["pins"])))' "$endpoint"
cp "$endpoint" "$work/endpoint.first"
expect "init again" 0 "there already" gateway init
expect "keeps the pins" 0 "" cmp "$endpoint" "$work/endpoint.first"

# ---- start --------------------------------------------------------------------------------------------
clients "192.0.2.0/24"
expect "a client must be one machine" 1 "is not an IPv4 address of one machine" gateway start
clients 192.0.2.50
expect "start --dry-run" 0 "DRY-RUN: start cmu-pos-gateway" gateway start --dry-run
expect "start" 0 "the gateway answers" gateway start
conf="$work/pos/gateway/nginx.conf"
expect "nothing is left to fill in" 1 "" grep -E '@[A-Z_]+@' "$conf"
expect "before the relaunch: loopback, the servers and GATEWAY_CLIENTS" 0 "^127.0.0.1;$OWN_IP;192.0.2.12;192.0.2.13;192.0.2.50;$" \
  bash -c "sed -n 's/^ *allow //p' '$conf' | tr -d '\n'"
pin="$(head -1 "$secrets/tls/pins.txt")"
call() { curl -s --insecure --pinnedpubkey "sha256//$pin" -o /dev/null -w '%{http_code}\n' "$@"; }
expect "another client gets 403 from the beacon front" 0 "^403$" call --interface 127.0.0.2 "$BEACON_FRONT/eth/v1/node/version"
expect "and from the RPC front" 0 "^403$" call --interface 127.0.0.2 --data '{}' "$RPC_FRONT/"
expect "only / on the RPC front" 0 "^404$" call --data '{}' "$RPC_FRONT/other"

# ---- check-services.sh client --------------------------------------------------------------------------
check() { "$patched/scripts/check-services.sh" "$@"; }
expect "check-services needs a mode" 1 "usage" check
expect "client: pin, TLS, allowlist, chain id" 0 "all checks passed" env CMU_CONFIG_DIR=/nonexistent "$patched/scripts/check-services.sh" client <(sed "s/$OWN_IP/127.0.0.1/" "$endpoint")
python3 -I -c '
import json, sys
(e,) = json.load(open(sys.argv[1]))
e["pins"] = ["A" * 43 + "="]
print(json.dumps([e]).replace(sys.argv[2], "127.0.0.1"))' "$endpoint" "$OWN_IP" > "$work/wrong-pin.json"
expect "client finds a wrong pin" 1 "FAIL srv-a: pin" check client "$work/wrong-pin.json"
# The finalized roots of two gateways, over plain http from the two fakes.
sed -n '/^finalized()/,/^}/p; /^same_finalized()/,/^}/p; /^readonly \(TIMEOUT\|FINALITY\)/p' "$patched/scripts/check-services.sh" |
  sed 's/ --insecure --pinnedpubkey "sha256\/\/$2"//' > "$work/finality.sh"
two_gateways="a http://127.0.0.1:$port x y"$'\n'"b http://127.0.0.1:$port2 x y"
same() { bash -c "set -euo pipefail; source '$work/finality.sh'; same_finalized '$two_gateways'"; }
pos_chain "$work/scenario2.json" 12 0x0 0xf1
expect "two gateways on the same finalized root" 0 "" same
pos_chain "$work/scenario2.json" 12 0x0 0xf2
expect "and on different ones" 1 "98 0xf2" same
echo '{}' > "$work/scenario2.json"
expect "one that does not answer is not equal" 1 "" same

# ---- check-services.sh server --------------------------------------------------------------------------
printf 'NODES=geth=http://127.0.0.1:%s\n' "$port" > "$work/telemetry.conf"
pos_chain "$work/scenario2.json" 10 0x0 0xf1 # :8585 shows N until the relaunch
sleep 5 # the request limit of the client run above
expect "server: before the relaunch" 0 "all checks passed" check server
pos_chain "$work/scenario2.json" 9 0x0 0xf1
sed -i 's/=1000$/=1001/' "$work/pos/chain-config/pins.txt"
echo 'NODES=geth=http://127.0.0.1:1' > "$work/telemetry.conf"
pos_chain "$work/scenario.json" 12 0x5 0xf1
sleep 5
expect "server finds what is wrong" 1 "4 check\(s\) failed" check server
cp "$work/out" "$work/out.server"
for what in "geth 1.17: chain 1912" "beacon node: the pinned genesis" ":8585" "telemetry collector"; do
  expect "it names $what" 0 "FAIL $what" cat "$work/out.server"
done

# ---- check-services.sh server after the relaunch: no firewall of the freeze is left --------------------
printf '#!/usr/bin/env bash\ncat "%s/nft-tables"\n' "$work" > "$work/bin/nft"; chmod +x "$work/bin/nft"
mkdir -p "$work/units"
# p2p_open_with <unit or ""> <table>... : only the new check, with what is loaded and installed.
p2p_open_with() {
  rm -f "$work/units/"*; [[ -z "$1" ]] || touch "$work/units/$1"
  shift
  printf 'table inet %s\n' other "$@" > "$work/nft-tables"
  bash -c 'set -euo pipefail; die() { echo "$*"; exit 1; }; UNIT_DIR="$1"; eval "$(sed -n "/^p2p_open()/,/^}/p" "$2")"; p2p_open' _ "$work/units" "$patched/scripts/check-services.sh"
}
expect "no firewall left" 0 "" p2p_open_with ""
expect "the old geth's table is left" 1 "^cmu_p2p still closes P2P: host/p2p-fw.sh remove$" p2p_open_with "" cmu_p2p
expect "the PoS stack's table is left" 1 "^cmu_p2p_pos still closes P2P: host/p2p-fw.sh --pos remove$" p2p_open_with "" cmu_p2p_pos
expect "a boot unit is left: a reboot would close P2P again" 1 "^cmu_p2p_pos still" p2p_open_with cointmu-p2p-fw-pos.service
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/bin/nft"
expect "nft fails: not a pass" 1 "cannot list" p2p_open_with ""

# ---- after the relaunch: the clients of :8585 -----------------------------------------------------------
pos_chain "$work/scenario.json" 12 0x0 0xf1
touch "$work/state/relaunched"
expect "start needs the first :8585 file after the relaunch" 1 "no allow line" gateway start
printf 'server {\n  listen 8585;\n    allow 127.0.0.2;\n  deny all;\n}\n' > "$work/state/gateway-original.conf"
expect "start again after the relaunch" 0 "the gateway answers" gateway start
expect "a client of the :8585 site gets in" 0 "^200$" call --interface 127.0.0.2 "$BEACON_FRONT/eth/v1/node/syncing"
expect "others do not" 0 "^403$" call --interface 127.0.0.3 "$BEACON_FRONT/eth/v1/node/syncing"

# ---- the request limit, and remove ----------------------------------------------------------------------
flood() { call --interface 127.0.0.2 "$BEACON_FRONT/eth/v1/node/syncing?[1-$FLOOD_REQUESTS]" | sort | uniq -c; }
expect "a flood gets 429" 0 " 429$" flood
expect "remove" 0 "status=ok" gateway remove
expect "nothing answers" 7 "" call "$BEACON_FRONT/"
expect "the pins stay" 0 "" cmp "$endpoint" "$work/endpoint.first"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
