#!/usr/bin/env bash
# Offline tests of what Rehearsal 1 adds around the running stack: the G12 window (firewall rules,
# bn-b restart, isolation re-check), the production user's PM2 calls, and every rehearsal script's
# --dry-run on a host where nothing ran yet. iptables, docker, ip, id, install and runuser are
# stubs; real Lighthouse and Nimbus are not run. No root, no network beyond 127.0.0.1.
# Run: mainnet/test/test-g12.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

readonly TEST_MACHINE=192.0.2.50 HOST_IP=192.0.2.10 PROD_PEER=192.0.2.11
readonly BN1_ID=16Uiu2HAmBn1BeaconNodeFirst BN2_ID=16Uiu2HAmBn2BeaconNodeSecond LAPTOP_ID=16Uiu2HAmLaptop

# A copy whose require_root always passes: the real scripts have no such switch.
cp -R "$mainnet" "$work/mainnet"
sed -i 's/^require_root() {$/&\n  return 0/' "$work/mainnet/scripts/lib.sh"
patched="$work/mainnet"
# The wipe removes the alert's flags and cron lines: never this host's own.
sed -i -e "s#(/var/lib/cointmu-mainnet-alert-r-#($work/alert/cointmu-mainnet-alert-r-#" -e "s#(/etc/cron.d/#($work/cron/#" "$work/mainnet/scripts/rehearsal-wipe.sh"

# ---- stubs ---------------------------------------------------------------------------------------
# iptables: rules kept in $STUB_DIR/<name>.rules, one per line, as `-S` prints them.
cat > "$work/bin/iptables" << 'EOF'
#!/usr/bin/env python3
import os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
state, calls = (Path(os.environ["STUB_DIR"]) / f"{name}.{x}" for x in ("rules", "calls"))
rules = state.read_text().splitlines() if state.exists() else ["-N INPUT", "-N OUTPUT"]
op, args = sys.argv[1], sys.argv[2:]
with calls.open("a") as out:
    print(*sys.argv[1:], file=out)
chain = args[0]
known = f"-N {chain}" in rules
line = " ".join(["-A", *args])
if op == "-N":
    rules.append(f"-N {chain}")
elif not known:
    sys.exit(1)
elif op == "-S":
    print(*(r for r in rules if r.split()[1] == chain), sep="\n")
elif op == "-F":
    rules = [r for r in rules if not r.startswith(f"-A {chain} ")]
elif op == "-X":
    rules.remove(f"-N {chain}")
elif op == "-A":
    rules.append(line)
elif op == "-I":
    rule = " ".join(["-A", chain, *args[2:]])
    first = next((i for i, r in enumerate(rules) if r.startswith(f"-A {chain} ")), len(rules))
    rules.insert(first, rule)
elif op in ("-C", "-D"):
    if line not in rules:
        sys.exit(1)
    if op == "-D":
        rules.remove(line)
state.write_text("\n".join(rules) + "\n")
EOF
cp "$work/bin/iptables" "$work/bin/ip6tables"
# docker: `run -d` and `stop` keep the running list and the container's args.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR"
echo "$*" >> "$d/calls"
case "$1" in
  ps) cat "$d/running" ;;
  inspect)
    name="${*: -1}"
    if [[ "$3" == *Running* ]]; then grep -qx -- "$name" "$d/running" && echo true || echo false
    else cat "$d/args.$name" 2> /dev/null; fi ;;
  run)
    [[ "$2" == -d ]] || exit 0
    [[ ! -e "$d/run-fails" ]] || exit 1
    echo "$4" >> "$d/running"; echo "$*" > "$d/args.$4" ;;
  stop) name="${*: -1}"; sed -i "/^$name\$/d" "$d/running" ;;
esac
EOF
# systemctl: a unit is enabled when $STUB_DIR/units has it; bn-b's starts the container on loopback.
cat > "$work/bin/systemctl" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR" unit="${*: -1}"
[[ "$1" != is-enabled ]] || { grep -qxF -- "$unit" "$d/units" 2> /dev/null; exit; }
echo "systemctl $*" >> "$d/calls"
[[ "$unit" == cointmu-bn@r-b.service ]] || exit 0
sed -i '/^cmu-r1-bn-b$/d' "$d/running"
if [[ "$1" == start ]]; then
  echo cmu-r1-bn-b >> "$d/running"
  echo "unit --listen-address 127.0.0.1 --disable-discovery --enr-address 127.0.0.1" > "$d/args.cmu-r1-bn-b"
fi
EOF
cat > "$work/bin/ip" << EOF
#!/usr/bin/env bash
case "\$*" in
  "-4 route get "*) echo "\$4 dev eth0 src $HOST_IP uid 0" ;;
  "-4 -o addr show") echo "2: eth0    inet $HOST_IP/24 brd 192.0.2.255 scope global eth0" ;;
esac
EOF
printf '#!/usr/bin/env bash\n[[ "${*: -1}" == cmu-rehearsal ]] && { echo 995; exit; }\nexec %s "$@"\n' "$(command -v id)" > "$work/bin/id"
cat > "$work/bin/install" << EOF
#!/usr/bin/env bash
args=()
while [[ \$# -gt 0 ]]; do case "\$1" in -o | -g) shift 2 ;; *) args+=("\$1"); shift ;; esac; done
exec $(command -v install) "\${args[@]}"
EOF
# runuser: the port probe never connects; as_prod's command runs as this user, environment and all.
printf '#!/usr/bin/env bash\nshift 3\n[[ "$1" != timeout ]] || exit 1\nexec "$@"\n' > "$work/bin/runuser"
# find: the wipe's search of the whole disk for files of the rehearsal user finds nothing.
printf '#!/usr/bin/env bash\n[[ "$1" != / ]] || exit 0\nexec %s "$@"\n' "$(command -v find)" > "$work/bin/find"
chmod +x "$work/bin/"*
touch "$work/docker/running"

# ---- fixtures ------------------------------------------------------------------------------------
sed -i "s#^R_G12_BUNDLE=.*#R_G12_BUNDLE=$work/g12.tgz#" "$work/config/rehearsal.env"
mkdir -p "$work/prod/node-data/geth" "$work/pm2-bin"
echo "[\"enode://aa@$PROD_PEER:30303\"]" > "$work/prod/node-data/geth/static-nodes.json"
# g12_env [test machine]
g12_env() {
  host_env
  cat >> "$work/config/host.env" << EOF
PROD_USER=$(command id -un)
PROD_PATH=$work/pm2-bin
PROD_DIR=$work/prod
PROD_NODE_APP=cointmu-node
PROD_NODE_DATADIR=node-data
PROD_MINER_APP=cointmu-miner
PROD_GETH_BIN=/bin/false
G12_TEST_MACHINE=${1-$TEST_MACHINE}
EOF
}
# enr_for <ip> <port> : an unsigned record, enough for enr.py.
enr_for() {
  python3 -I -c '
import base64, ipaddress, sys
def s(b): return b if len(b) == 1 and b[0] < 0x80 else bytes([0x80 + len(b)]) + b
port = int(sys.argv[2]).to_bytes(2, "big")
body = b"\xb8\x40" + bytes(64) + s(b"\x01") + b"".join(s(k) + s(v) for k, v in
    [(b"id", b"v4"), (b"ip", ipaddress.IPv4Address(sys.argv[1]).packed), (b"tcp", port), (b"udp", port)])
print("enr:" + base64.urlsafe_b64encode(b"\xf8" + bytes([len(body)]) + body).decode().rstrip("="))' "$1" "$2"
}
# bn_state <file> <own id> <finalized epoch> <groups> <earliest slot> <enr ip> [peer id, address]...
bn_state() {
  python3 -I -c '
import json, sys
path, own, final, groups, slot, enr, *peers = sys.argv[1:]
data = [{"peer_id": i, "last_seen_p2p_address": a} for i, a in zip(peers[::2], peers[1::2])]
json.dump({"beacon": {k: {"data": v} for k, v in {
    "/eth/v1/node/identity": {"peer_id": own, "enr": enr},
    "/eth/v1/node/peers?state=connected": data,
    "/eth/v1/node/peer_count": {"connected": str(len(data))},
    "/eth/v1/beacon/states/head/finality_checkpoints": {"finalized": {"epoch": final}},
}.items()} | {"/lighthouse/custody/info": {"custody_group_count": groups, "earliest_custodied_data_column_slot": slot}}},
    open(path, "w"))' "$1" "$2" "$3" "$4" "$5" "$(enr_for "$6" 19002)" "${@:7}"
}
# healthy [finalized epoch] [groups] [earliest slot] [enr ip]
healthy() {
  bn_state "$work/scenario.json" "$BN1_ID" 257 128 384 127.0.0.1 "$BN2_ID" /ip4/127.0.0.1/tcp/19002
  bn_state "$work/scenario2.json" "$BN2_ID" "${1:-257}" "${2:-128}" "${3:-384}" "${4:-$HOST_IP}" "$BN1_ID" /ip4/127.0.0.1/tcp/19000
}
# pins_with_genesis <age> : the rendered epochs, with a genesis that long ago.
pins_with_genesis() {
  printf 'genesis_time=%s\ne_epoch=10\nprague_epoch=11\nosaka_epoch=12\n' "$(date -d "$1" +%s)" > "$work/rehearsal/chain-config/pins.txt"
}
isolated_stack() {
  mkdir -p "$work/rehearsal/state" "$work/rehearsal/chain-config"
  pins_with_genesis '-15 hours'
  (cd "$work/rehearsal/chain-config" && touch config.yaml genesis.ssz deploy_block.txt deposit_contract_block.txt)
  printf 'cmu-r1-bn\ncmu-r1-bn-b\n' > "$work/docker/running"
  echo "lighthouse bn --disable-discovery" | tee "$work/docker/args.cmu-r1-bn" > "$work/docker/args.cmu-r1-bn-b"
  healthy
}
fw() { "$patched/host/rehearsal-fw.sh" "$@"; }
g12() { "$patched/scripts/g12-window.sh" "$@"; }
bn2_args() { cat "$work/docker/args.cmu-r1-bn-b"; }
same() { [[ "$1" == "$2" ]] || { echo "differs: $1 / $2"; return 1; }; }
rules_hash() { cat "$work/docker/"*tables.rules | sha256sum; }

# ---- the G12 firewall window ---------------------------------------------------------------------
g12_env
expect "firewall applied" 0 "applied" fw apply
expect "firewall check passes" 0 "firewall OK" fw check
closed_rules="$(rules_hash)"
: > "$work/docker/iptables.calls"
expect "g12-open" 0 "port 19002 for $TEST_MACHINE only" fw g12-open "$TEST_MACHINE"
expect "g12-open is idempotent" 0 "" fw g12-open "$TEST_MACHINE"
expect "exactly four rules, all for the test machine and bn-b's port" 0 "^4$" \
  grep -cE -- "-A CMU-REHEARSAL-(OUT -d|IN -s) $TEST_MACHINE/32 -p (tcp|udp) -m (tcp|udp) --(s|d)port 19002 -j RETURN" "$work/docker/iptables.rules"
expect "g12-check passes while open" 0 "window firewall OK" fw g12-check "$TEST_MACHINE"
expect "g12-check refuses another address" 1 "FAILED" fw g12-check 192.0.2.51
expect "the normal check fails while open" 1 "chains differ" fw check
expect "g12-close" 0 "deleted" fw g12-close "$TEST_MACHINE"
expect "g12 rules never flush a chain" 1 "" grep -E -- '^-F|^-X' "$work/docker/iptables.calls"
expect "closing restores the exact rules" 0 "" same "$closed_rules" "$(rules_hash)"
for bad in 127.0.0.1 0.0.0.0 192.0.2.0/24 224.0.0.1; do
  expect "g12-open refuses $bad" 1 "usage" fw g12-open "$bad"
done

# ---- g12-window.sh -------------------------------------------------------------------------------
isolated_stack
expect "open refuses before Osaka is finalized" 1 "not past Osaka \(epoch 12\)" bash -c "$(declare -f healthy bn_state enr_for); work=$work BN1_ID=$BN1_ID BN2_ID=$BN2_ID HOST_IP=$HOST_IP; healthy 12; exec $patched/scripts/g12-window.sh open"
healthy 255
expect "open refuses a checkpoint in the first sync committee period" 1 "finalized epoch 255 is in the first sync committee period" g12 open
healthy
pins_with_genesis '-13 hours'
expect "open refuses less than 14 h after genesis" 1 "at least 14 h after genesis" g12 open
pins_with_genesis '-15 hours'
healthy 257 8
expect "open refuses a beacon node that is no supernode" 1 "custodies 8 groups" g12 open
healthy 257 128 416
expect "open refuses custody that starts after Osaka" 1 "from slot 416, needs 128 from slot 384" g12 open
healthy
g12_env "$PROD_PEER"; expect "open refuses a production peer's address" 1 "is a 1912 server" g12 open
g12_env "$HOST_IP"; expect "open refuses this host's address" 1 "address of this host" g12 open
g12_env ""; expect "open refuses without an address" 1 "G12_TEST_MACHINE is required" g12 open
g12_env
expect "nothing was opened by the refusals" 0 "" same "$closed_rules" "$(rules_hash)"

expect "open --dry-run changes nothing" 0 "DRY-RUN: iptables -I" g12 --dry-run open
expect "no rule after --dry-run" 0 "" same "$closed_rules" "$(rules_hash)"
healthy 257 128 384 192.0.2.99
expect "open closes again when the ENR has another address" 1 "open failed: closing" g12 open
expect "rules restored after the failed open" 0 "" same "$closed_rules" "$(rules_hash)"
[[ ! -e "$work/rehearsal/state/g12.open" ]] || { echo "FAIL marker left after a failed open"; failures=$((failures + 1)); }
healthy
expect "open" 0 "G12 window OPEN for $TEST_MACHINE" g12 open
expect "bn-b runs with a host-IP ENR and discovery" 0 "listen-address 0.0.0.0 --enr-address $HOST_IP --disable-quic --boot-nodes /ip4/127.0.0.1/" bn2_args
expect "the beacon API stays on loopback" 0 "--http-address 127.0.0.1 " bn2_args
expect "the bundle holds the public chain config only" 0 "" \
  same "$(tar -tzf "$work/g12.tgz" | sort | tr '\n' ' ')" "config.yaml deploy_block.txt deposit_contract_block.txt genesis.ssz "
in_lib() { (source "$mainnet/scripts/lib.sh" && "$@"); }
expect "other rehearsal scripts refuse while open" 1 "G12 window is open" in_lib require_rehearsal_host
with_peers() {
  bn_state "$work/scenario2.json" "$BN2_ID" 14 128 384 "$HOST_IP" "$BN1_ID" /ip4/127.0.0.1/tcp/19000 "$@"
}
with_peers "$LAPTOP_ID" "/ip4/$TEST_MACHINE/tcp/40000"
expect "check passes with the test machine as peer" 0 "bn-b peers: 2" g12 check
with_peers "$LAPTOP_ID" "/ip4/$TEST_MACHINE/tcp/40000" 16Uiu2HAmSecond "/ip4/$TEST_MACHINE/tcp/40001"
expect "check refuses a second peer behind the same address" 1 "peer 16Uiu2HAmSecond" g12 check
with_peers 16Uiu2HAmStranger /ip4/192.0.2.77/tcp/9000
expect "check refuses any other peer" 1 "peer 16Uiu2HAmStranger" g12 check
healthy
expect "close" 0 "isolation re-checked" g12 close
expect "rules restored after close" 0 "" same "$closed_rules" "$(rules_hash)"
expect "bn-b is back on loopback" 0 "listen-address 127.0.0.1 --disable-discovery --enr-address 127.0.0.1" bn2_args
expect "close can be repeated" 0 "isolation re-checked" g12 close
[[ ! -e "$work/g12.tgz" && ! -e "$work/rehearsal/state/g12.open" ]] && echo "ok   bundle and marker removed" ||
  { echo "FAIL bundle or marker left"; failures=$((failures + 1)); }
expect "check refuses when closed" 1 "not open" g12 check

# ---- G12 while the freeze's nftables table is loaded (Rehearsal 2) ---------------------------------
# nft: the table is a file. Like nft, `insert` puts a rule at the top of its chain.
cat > "$work/bin/nft" << 'EOF'
#!/usr/bin/env bash
t="$STUB_DIR/nft.table"
[[ "$1" != -s ]] || shift
case "$1 $2" in
  "list table") cat "$t" 2> /dev/null ;;
  "insert rule") echo "nft $*" >> "$STUB_DIR/calls"; sed -i "/chain $5 {/a ${*:6}" "$t" ;;
  "-c -f") cat > /dev/null ;;
  "-f "*) grep -v '^delete table' "$2" | sed '1d' > "$t" ;;
esac
EOF
chmod +x "$work/bin/nft"
freeze_fw() { "$patched/host/p2p-fw.sh" --rehearsal "$@"; }
expect "the freeze loads its table" 0 "applied" freeze_fw apply
cp "$work/docker/nft.table" "$work/freeze.table"
closed_rules="$(rules_hash)"
healthy
: > "$work/docker/calls"
expect "open with the freeze's table" 0 "G12 window OPEN" g12 open
expect "  lets bn-b's port answer the test machine, and nothing else" 0 "" same "$(grep '^nft' "$work/docker/calls")" \
  "nft insert rule inet cmu_p2p_rehearsal p2p_out ip daddr $TEST_MACHINE meta l4proto { tcp, udp } th sport 19002 accept"
expect "close with the freeze's table" 0 "isolation re-checked" g12 close
expect "  the table is exactly the freeze's again" 0 "" cmp "$work/freeze.table" "$work/docker/nft.table"
healthy 257 128 384 192.0.2.99
expect "a failed open" 1 "open failed: closing" g12 open
expect "  leaves the freeze's table" 0 "" cmp "$work/freeze.table" "$work/docker/nft.table"
healthy
nft insert rule inet cmu_p2p_rehearsal p2p_out accept
expect "open refuses a table that somebody changed" 1 "was changed after apply" g12 open
expect "close repairs it" 0 "isolation re-checked" g12 close
expect "  (the freeze's again)" 0 "" cmp "$work/freeze.table" "$work/docker/nft.table"
rm "$work/docker/nft.table"
: > "$work/docker/calls"
expect "open without the table, as after a reboot" 0 "G12 window OPEN" g12 open
expect "  adds no rule" 1 "" grep '^nft' "$work/docker/calls"
expect "close without the table" 0 "isolation re-checked" g12 close
expect "  loads none" 1 "" test -e "$work/docker/nft.table"

# ---- G11 and G12 while systemd units run the containers (Rehearsal 2) ------------------------------
echo cointmu-bn@r-b.service > "$work/docker/units"
unit_calls() { grep -E '^systemctl|^run -d' "$work/docker/calls" | cut -d' ' -f1-4; }
: > "$work/docker/calls"
expect "open with a unit" 0 "G12 window OPEN" g12 open
expect "  stops the unit, then runs bn-b as a plain container" 0 "" \
  same "$(unit_calls | paste -sd';')" "systemctl stop cointmu-bn@r-b.service;run -d --name cmu-r1-bn-b"
expect "  on the host's address" 0 "--listen-address 0.0.0.0 --enr-address $HOST_IP" bn2_args
: > "$work/docker/calls"
expect "close with a unit" 0 "isolation re-checked" g12 close
expect "  gives bn-b back to its unit" 0 "" \
  same "$(unit_calls | paste -sd';')" "systemctl stop cointmu-bn@r-b.service;systemctl start cointmu-bn@r-b.service"
expect "  on loopback" 0 "^unit --listen-address 127.0.0.1" bn2_args
# service_call <stop|start> : what pos_service does for keys c, as G11 uses it.
service_call() {
  : > "$work/docker/calls"
  (source "$mainnet/scripts/lib.sh" && source "$mainnet/scripts/lib-pos.sh" && pos_load r-c && pos_service "$1" vc) && cat "$work/docker/calls"
}
echo cointmu-vc@r-c.service > "$work/docker/units"
for action in stop start; do
  expect "$action vc-c through its unit" 0 "^systemctl $action cointmu-vc@r-c.service$" service_call "$action"
  expect "  and not with docker" 1 "" grep -E "^$action " "$work/docker/calls"
done
rm "$work/docker/units"
expect "stop vc-c without a unit" 0 "^stop -t [0-9]+ cmu-r1-vc-c$" service_call stop
expect "start vc-c without a unit" 0 "^start cmu-r1-vc-c$" service_call start
expect "G11 never calls docker by itself" 1 "" grep -nE 'docker (stop|start|run)' "$mainnet/scripts/rehearsal-margin.sh"

# ---- start.sh while a geth does not answer ---------------------------------------------------------
# first_pos <head 1> <head 2> : "" stands for a geth that is down.
first_pos() {
  (
    set -euo pipefail
    # shellcheck disable=SC2034 # read by the two functions of start.sh
    n=100 R_EL117_HTTP_PORT=1 R_EL117B_HTTP_PORT=2 heads=("" "$1" "$2")
    el_head() { [[ -n "${heads[$1]}" ]] && echo "${heads[$1]}"; }
    eval "$(grep -E '^(above_n|first_pos_block)\(\)' "$mainnet/scripts/start.sh")"
    first_pos_block
  )
}
expect "block N+1 on the second geth while the first is down" 0 "" first_pos "" 101
expect "no block N+1 yet" 1 "" first_pos 100 100
both_down() { ! first_pos "" "" && ! first_pos "" "" 2>&1 | grep "syntax error"; }
expect "both down: not yet, and no syntax error" 0 "" both_down

# ---- the production user's PM2 (nvm: node is on no default PATH) -----------------------------------
printf '#!/usr/bin/env fake-node\n' > "$work/pm2-bin/pm2"
prod() { (source "$mainnet/scripts/lib.sh" && prod_apps); }
expect "prod_apps fails when node is missing from PROD_PATH" 1 "" prod
cat > "$work/pm2-bin/fake-node" << 'EOF'
#!/usr/bin/env bash
[[ "$HOME" != /root && "$PWD" == "$HOME" ]] && echo '[{"name":"cointmu-node","pm2_env":{"status":"online"}},{"name":"cointmu-miner","pm2_env":{"status":"online"}}]'
EOF
chmod +x "$work/pm2-bin/"*
expect "prod_apps reads PM2 with PROD_PATH and the user's own HOME" 0 "cointmu-miner=online cointmu-node=online" prod
expect "no script calls pm2 through a login shell" 1 "" grep -nE 'bash -lc' "$mainnet"/scripts/*.sh "$mainnet"/host/*.sh

# ---- every rehearsal script, --dry-run, in runbook order, with nothing there yet -------------------
rm -rf "$work/rehearsal"
: > "$work/docker/running"
: > "$work/docker/calls"
echo 0xf86b80 > "$work/tx.hex"
sed -i "s#^REHEARSAL_SECRETS_DIR=.*#REHEARSAL_SECRETS_DIR=$work/rehearsal-secrets#" "$work/config/rehearsal.env"
printf '#!/usr/bin/env bash\necho /dev/null\n' > "$work/bin/findmnt"
chmod +x "$work/bin/findmnt"
sed -i 's/\[\[ -b "\$device" \]\]/[[ -c "$device" ]]/' "$patched/scripts/upgrade-el.sh"
# dry <pattern> <script> [args...]
dry() { expect "--dry-run on a fresh host: ${*:2}" 0 "$1" "$mainnet/scripts/$2" --dry-run "${@:3}"; }
dry "DRY-RUN: docker run -d --name cmu-r1-el110 .*--mine" rehearsal-setup.sh
dry "eth_sendRawTransaction 0x[0-9a-f]{64} to the copy only" rehearsal-setup.sh --deployer-tx "$work/tx.hex"
dry "deploys the pinned creation code" deploy-deposit.sh --rehearsal
dry "21 keystores" init-validator-keys.sh --rehearsal
dry "check the deposit data" check-deposit-data.sh --rehearsal
dry "63 deposits|2 deposits" rehearsal-deposits.sh
dry "stop the miner on the copy" freeze.sh --rehearsal
dry "DRY-RUN: docker run -d --name cmu-r1-ro .*--rpc.txfeecap 1e-18" readonly-node.sh --rehearsal
dry "render the rehearsal chain config" render-chain-config.sh --rehearsal
dry "DRY-RUN: docker run -d --name cmu-r1-el117-check" upgrade-el.sh --rehearsal --path direct
mainnet="$patched" dry "device-write-iops=/dev/null:100 .*import --datadir" upgrade-el.sh --rehearsal --path import
dry "DRY-RUN: docker run -d --name cmu-r1-vc-c " start.sh --rehearsal
dry "fund 4 keyless senders" deploy-system.sh --rehearsal deploy
dry "read finality" verify.sh --rehearsal
dry "forks at E, E\+1, E\+2" verify.sh --rehearsal --after-e
dry "disable one key" rehearsal-margin.sh
dry "DRY-RUN: iptables -I CMU-REHEARSAL-IN" g12-window.sh open
dry "DRY-RUN: iptables|DRY-RUN: docker stop" g12-window.sh close
dry "mine past N with geth 1.10.26" rollback.sh --rehearsal
dry "DRY-RUN: create the keys" ../host/tls-gateway.sh --rehearsal init
dry "DRY-RUN: start cmu-r1-gateway on ports 18688 and 18689" ../host/tls-gateway.sh --rehearsal start
dry "wipe|DRY-RUN" rehearsal-wipe.sh --yes --restart-prod-miner
[[ ! -e "$work/rehearsal" && ! -e "$work/rehearsal-secrets" ]] && echo "ok   the dry runs created nothing" ||
  { echo "FAIL a dry run created files"; failures=$((failures + 1)); }
expect "the dry runs started, stopped and removed no container" 1 "" grep -E '^(run|stop|rm|exec|pull)' "$work/docker/calls"

# ---- rehearsal-wipe.sh --rewind ------------------------------------------------------------------
sed -i "s#^readonly ARCHIVE_ROOT=.*#readonly ARCHIVE_ROOT=$work/archive#" "$patched/scripts/rehearsal-wipe.sh"
rewind() { "$patched/scripts/rehearsal-wipe.sh" "$@" --rewind; }
r="$work/rehearsal"
mkdir -p "$r"/{state,chain-config,export,el110,ro,bn,bn-b,el117-direct,el117-import,vc-a,vc-b,vc-c} "$work/rehearsal-secrets"
expect "rewind refuses without a freeze" 1 "nothing to go back to" rewind
echo '{"block": 1}' > "$r/state/freeze.json"
echo direct > "$r/state/el117-datadir"
echo e_epoch=12 > "$r/chain-config/pins.txt"
printf 'cmu-r1-%s\n' ro bn bn-b el117 el117-b vc-a vc-b vc-c > "$work/docker/running"
touch "$r/state/g12.open"
expect "rewind refuses while the G12 window is open" 1 "G12 window is open" rewind
rm "$r/state/g12.open"
# The alert ran by hand, without adopted units: its flag and cron line must go as well.
mkdir -p "$work"/{alert,cron}
flags() { mkdir -p "$work/alert/cointmu-mainnet-alert-r-b" && touch "$work/alert/cointmu-mainnet-alert-r-b/vc" "$work/cron/cointmu-rehearsal-alert-r-b"; }
left() { find "$work/alert" "$work/cron" -mindepth 1 | wc -l; }
flags
touch "$work/alert/cointmu-mainnet-alert"
expect "rewind --dry-run" 0 "DRY-RUN: rm -rf .*/chain-config" rewind --dry-run
expect "rewind --dry-run deletes nothing" 0 "" test -s "$r/chain-config/pins.txt"
expect "rewind" 0 "back at the frozen block N" rewind
expect "rewind keeps the frozen copy, the read-only node, the export and the state" 0 "" \
  same "$(cd "$r" && find . -mindepth 1 -maxdepth 2 -not -path "./logs*" | sort | tr '\n' ' ')" "./el110 ./export ./ro ./state ./state/freeze.json "
expect "rewind removes the rehearsal's alert flags and cron line, not production's" 0 "" same "$(left)" 1
expect "rewind keeps the secrets" 0 "" test -d "$work/rehearsal-secrets"
expect "rewind leaves only the read-only node running" 0 "" same "$(cat "$work/docker/running")" cmu-r1-ro
expect "rewind archived the old pins" 0 "e_epoch=12" bash -c "cat $work/archive/*/pins.txt"

# ---- rehearsal-wipe.sh --verify --------------------------------------------------------------------
flags
expect "verify names a flag that is left" 1 "LEFT: $work/alert/cointmu-mainnet-alert-r-b" "$patched/scripts/rehearsal-wipe.sh" --verify
cp "$work/out" "$work/out.verify"
expect "and the cron line" 0 "LEFT: $work/cron/cointmu-rehearsal-alert-r-b" cat "$work/out.verify"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
