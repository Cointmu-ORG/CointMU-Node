#!/usr/bin/env bash
# Offline tests of the PoS stack (migration plan 4.5 to 4.7): when the validator client may start, what
# the units run, trusted peers, the alert, the refusals of the production modes, moving E, and the unsigned
# funding batch. docker, systemctl, logger and ip are stubs; geth and Lighthouse are fakes on 127.0.0.1.
# The real programs run in test-pos-real.sh. No root. Run: mainnet/test/test-pos.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

readonly ROOT_A=0xaaaa OWN_IP=192.0.2.11 PEER_B=16Uiu2HAmPeerBeaconNodeOfServerB1111111111111 PEER_C=16Uiu2HAmPeerBeaconNodeOfServerC1111111111111

# A copy whose require_root always passes, with every production path under $work.
cp -R "$mainnet" "$work/mainnet"
patched="$work/mainnet"
sed -i -e 's/^require_root() {$/&\n  return 0/' -e "s#=/var/lib/cointmu-mainnet-secrets#=$work/secrets#" \
  -e "s#=/var/lib/cointmu-mainnet\$#=$work/state#" -e "s#=/var/log/cointmu-mainnet#=$work/log#" "$patched/scripts/lib.sh"
sed -i -e "s#=/var/lib/cointmu-mainnet-alert#=$work/alert#" "$patched/host/pos-alert.sh"
sed -i -e "s#^readonly UNIT_DIR=.*#readonly UNIT_DIR=$work/units#" -e "s#^readonly CRON_DIR=.*#readonly CRON_DIR=$work/cron#" "$patched/host/pos-units.sh"
sed -i -e "s#^POS_DIR=.*#POS_DIR=$work/pos#" -e "s#^POS_GETH_HTTP_PORT=.*#POS_GETH_HTTP_PORT=$port#" \
  -e "s#^POS_BN_HTTP_PORT=.*#POS_BN_HTTP_PORT=$port#" -e "s#^POS_\(GETH\|BN\|VC\)_USER=.*#POS_\1_USER=$(id -un)#" \
  -e "s#^POS_GROUP=.*#POS_GROUP=$(id -gn)#" "$work/config/pos.env"
sed -i -e "s#^R_EL117_HTTP_PORT=.*#R_EL117_HTTP_PORT=$port#" -e "s#^REHEARSAL_SECRETS_DIR=.*#REHEARSAL_SECRETS_DIR=$work/r-secrets#" "$work/config/rehearsal.env"
host_env srv-a
printf 'MESH_SERVERS="%s 192.0.2.12 192.0.2.13"\nPROD_USER=nobody\nPROD_DIR=%s/prod\nPROD_NODE_DATADIR=node-data\n' "$OWN_IP" "$work" >> "$work/config/host.env"
pos="$work/pos" sd="$work/pos/state"
mkdir -p "$sd" "$pos/vc/validators/0x01" "$pos/peers" "$pos/chain-config" "$work/state/freeze-steps" "$work/secrets" "$work/units" "$work/cron" "$work/r-secrets"
echo 0x1111111111111111111111111111111111111111 > "$sd/fee-recipient"

# docker: one state file per container: "<running> <exit code>"; its log in <name>.log.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR"; name="${*: -1}"
echo "$*" >> "$d/calls"
[[ ! -e "$d/down" ]] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "$1" in
  ps) for f in "$d"/*.state; do [[ ! -e "$f" ]] || basename "$f" .state; done | { if [[ "$*" =~ name=\^([a-z0-9-]+)\$ ]]; then grep -x "${BASH_REMATCH[1]}" || true; else grep "^cmu-r1-" || true; fi; } ;;
  inspect)
    [[ -e "$d/$name.state" ]] || exit 1
    read -r running code < "$d/$name.state"
    if [[ "$3" == *Running* ]]; then echo "$running"; elif [[ "$3" == *ExitCode* ]]; then echo "$code"; fi ;;
  logs) cat "$d/$name.log" 2> /dev/null ;;
  rm) rm -f "$d/$name.state" "$d/$name.log" ;;
  exec) if [[ "$*" == *addPeer* ]]; then echo true; elif [[ "$*" == *admin.peers* ]]; then cat "$d/el-peers"; else echo 0; fi ;;
  run) exit "$(cat "$d/run-exit" 2> /dev/null || echo 0)" ;;
  start | stop) [[ ! -x "$d/nodes" ]] || "$d/nodes" "$1" "$name" ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "$*" >> "%s/systemctl"\n[[ "$1" != is-* ]]\n' "$work" > "$work/bin/systemctl"
printf '#!/usr/bin/env bash\necho "${*: -1}" >> "%s/alerts"\n' "$work" > "$work/bin/logger"
printf '#!/usr/bin/env bash\necho "2: eth0    inet %s/24 scope global eth0"\n' "$OWN_IP" > "$work/bin/ip"
printf '#!/usr/bin/env bash\n[[ -z "${STOP_WAITING:-}" ]] || { echo "still waiting"; kill "$PPID"; }\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*

container() { echo "$2 $3" > "$work/docker/$1.state"; printf '%s\n' "${4:-}" > "$work/docker/$1.log"; } # <name> <running> <exit code> [log]
pins() { printf 'genesis_time=%s\ne_epoch=%s\nprague_epoch=9\nosaka_epoch=10\ngenesis_validators_root=%s\n' "$1" "${2:-900}" "$ROOT_A" > "$pos/chain-config/pins.txt"; }
# node <genesis root> <is_syncing> [<peer id>=<sync status>]... : what geth and the beacon node answer.
node() {
  python3 -I -c '
import json, sys
out, root, syncing, *peers = sys.argv[1:]
info = {"Unknown": "Unknown", "IrrelevantPeer": "IrrelevantPeer"}
listed = [{"peer_id": p.split("=")[0], "peer_info": {"sync_status": info.get(p.split("=")[1], {p.split("=")[1]: {"info": {}}})}} for p in peers]
json.dump({"block_number": "0x64", "peer_count": hex(len(peers)), "beacon": {
    "/eth/v1/beacon/genesis": {"data": {"genesis_validators_root": root}},
    "/eth/v1/node/syncing": {"data": {"is_syncing": syncing == "true", "head_slot": "3200", "sync_distance": "0"}},
    "/eth/v1/node/peer_count": {"data": {"connected": str(len(peers))}},
    "/eth/v1/beacon/states/head/finality_checkpoints": {"data": {"finalized": {"epoch": "98"}}},
    "/eth/v1/beacon/states/head/validators?id=0x01": {"data": [{"index": "7"}]},
    "/eth/v1/validator/liveness/99": {"data": [{"index": "7", "is_live": True}]},
    "/lighthouse/add_peer": {"data": None},
    "/lighthouse/peers/connected": listed}}, open(out, "w"))' "$work/scenario.json" "$@"
}
change() { python3 -I -c 'import json, sys; p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, "w"))' "$work/scenario.json" "$1"; }
run_vc() { "$patched/host/pos-run.sh" mainnet vc; }
waits() { STOP_WAITING=1 "$patched/host/pos-run.sh" mainnet vc; }
vc() { "$patched/host/pos-vc.sh" mainnet "$@"; }
last_run() { grep '^run ' "$work/docker/calls" | tail -1; }
fresh() { rm -f "$work/docker/"*.state "$work/docker/calls" "$sd"/vc.*; }

# ---- the validator client's start conditions ----------------------------------------------------------
later=$(($(date +%s) + 86400)) before=$(($(date +%s) - 86400))
pins "$later"
readonly TERMINATED=143
node "$ROOT_A" false "$PEER_B=Synced"
# The identity files name the trusted peers.
for p in "srv-b $PEER_B" "srv-c $PEER_C"; do echo "{\"peer_id\": \"${p#* }\", \"enr\": \"enr:${p% *}\", \"enode\": \"enode://${p% *}\"}" > "$pos/peers/${p% *}.json"; done
expect "first start: one of two peers is not enough" "$TERMINATED" "1 of 2 trusted peer" waits
node "$ROOT_A" false "$PEER_B=Synced" "$PEER_C=Unknown"
expect "first start: a peer without a Status does not count" "$TERMINATED" "1 of 2 trusted peer" waits
node "$ROOT_A" false "$PEER_B=Synced" 16Uiu2HAmStranger1111111111111111111111111111=Synced
expect "first start: a stranger does not count" "$TERMINATED" "1 of 2 trusted peer" waits
node 0xbbbb false "$PEER_B=Synced" "$PEER_C=Synced"
expect "another genesis: it waits" "$TERMINATED" "on another genesis" waits
node "$ROOT_A" true "$PEER_B=Synced" "$PEER_C=Synced"
expect "a syncing beacon node: it waits, or the doppelganger check would see nobody" "$TERMINATED" "is syncing" waits
expect "nothing was started" 1 "" grep '^run ' "$work/docker/calls"
node "$ROOT_A" false "$PEER_B=Synced" "$PEER_C=Behind"
expect "first start with both peers" 0 "" run_vc
expect "makes the slashing DB, with doppelganger protection" 0 "enable-doppelganger-protection .*--init-slashing-protection" last_run

fresh
echo 125 > "$work/docker/run-exit"; expect "Docker cannot start the container" 125 "" run_vc; rm "$work/docker/run-exit"
expect "before genesis the next try is still a first start" 0 "" run_vc
expect "with its new slashing DB" 0 "init-slashing-protection" last_run

pins "$before"
node "$ROOT_A" false "$PEER_C=Synced"
container cmu-pos-vc false 0
expect "one server down, this one rebooted: one peer is enough" 0 "" run_vc
expect "with doppelganger protection" 0 "enable-doppelganger-protection" last_run
expect "and never a new slashing DB" 1 "" grep -q init-slashing-protection <(last_run)
node "$ROOT_A" false "$PEER_C=IrrelevantPeer"
expect "a peer on another chain is not enough" "$TERMINATED" "0 of 1 trusted peer" waits
node "$ROOT_A" true
expect "no peer at all: it waits" "$TERMINATED" "0 of 1 trusted peer" waits
node "$ROOT_A" false "$PEER_C=Synced"
for code in 137 143 255; do container cmu-pos-vc false "$code"; expect "after exit $code (kill, power loss) it starts again" 0 "" run_vc; done

# ---- the hold ------------------------------------------------------------------------------------------
container cmu-pos-vc false 1 "CRIT Failed to start validator client"
expect "after exit 1 it stays down" 78 "HELD.*failed \(exit 1\)" run_vc
rm "$work/docker/cmu-pos-vc.state"
expect "also when the old container is gone" 78 "HELD" run_vc
expect "status says why" 0 "failed \(exit 1\)" vc status
expect "release needs a reason" 1 "give a reason" vc release
expect "release" 0 "released" vc release "disk was full"
expect "then it starts" 0 "" run_vc
container cmu-pos-vc false 0 "CRIT Doppelganger(s) detected   doppelganger_indices: [7]"
expect "a doppelganger in the log holds, whatever the exit code" 78 "doppelganger was detected" run_vc
expect "release removes the container that would hold it again" 0 "released" vc release "old host is wiped"
expect "and it starts" 0 "" run_vc
expect "an operator's hold" 0 "" vc hold "moving the keys"
expect "keeps it down" 78 "operator: moving the keys" run_vc
expect "allow-init is refused once it has started" 1 "never replaced by an empty one" vc allow-init "lost disk"
fresh
touch "$work/docker/down"
expect "Docker does not answer: try again later, no start" 75 "docker does not answer" run_vc
rm "$work/docker/down"
echo 1 > "$work/docker/run-exit"; expect "the client's exit 1 reaches systemd" 1 "" run_vc; rm "$work/docker/run-exit"
expect "and systemd does not retry it" 0 "" grep -qx "RestartPreventExitStatus=1 78" "$mainnet/host/units/cointmu-vc@.service"

expect "after genesis a missing slashing DB is never a first start" 0 "" run_vc
expect "(no new one)" 1 "" grep -q init-slashing-protection <(last_run)
fresh; rm "$pos/vc/.started"
expect "a first start after genesis is held: the datadir may be lost" 78 "first start after genesis" run_vc
expect "allow-init" 0 "" vc allow-init "srv-a missed genesis"
expect "then one peer is enough" 0 "" run_vc
expect "with a new slashing DB" 0 "init-slashing-protection" last_run
expect "only once" 0 "" run_vc
expect "the second start has none" 1 "" grep -q init-slashing-protection <(last_run)

# ---- geth and the beacon node ----------------------------------------------------------------------------
fresh
expect "geth starts" 0 "" "$patched/host/pos-run.sh" mainnet geth
expect "HTTP on loopback, its own address, no unprotected transactions" 0 "http.addr 127.0.0.1.*extip:$OWN_IP\$" last_run
expect "the beacon node starts" 0 "" "$patched/host/pos-run.sh" mainnet bn
expect "with both trusted peers" 0 "enr-address $OWN_IP --disable-quic --trusted-peers $PEER_B,$PEER_C\$" last_run
touch "$sd/ignore-ws-check"; expect "a maintainer allows an old head" 0 "" "$patched/host/pos-run.sh" mainnet bn
expect "with the flag" 0 "ignore-ws-check" last_run; rm "$sd/ignore-ws-check"
container cmu-pos-bn true 0
expect "a node that runs outside its unit is not started twice" 75 "runs already" "$patched/host/pos-run.sh" mainnet bn
: > "$work/posts"
expect "peers go to both layers" 0 "" "$patched/host/pos-peers.sh" mainnet
expect "the beacon node got both" 0 "^2$" grep -c 'add_peer {"enr": "enr:srv-[bc]"}' "$work/posts"
expect "geth got both" 0 "^2$" grep -c 'admin.addPeer("enode://srv-[bc]")' "$work/docker/calls"

# ---- alerts: once when it starts, once when it clears ------------------------------------------------------
printf 'full avg10=0.00 avg60=0.00 avg300=1.50 total=1\n' > "$work/psi"
printf '#!/usr/bin/env bash\necho ",,,,0.0001"\n' > "$work/bin/chronyc"; printf '#!/usr/bin/env bash\necho yes\n' > "$work/bin/timedatectl"
printf '#!/usr/bin/env bash\nprintf "Use%%%%\\n %%s%%%%\\n" "$(cat %s/disk)"\n' "$work" > "$work/bin/df"
chmod +x "$work/bin/"*; echo 50 > "$work/disk"
: > "$work/alerts"; block=100
alert() { : > "$work/alerts"; block=$((block + 1)); change "s['block_number'] = '$(printf '0x%x' "$block")'"; PSI_IO_FILE="$work/psi" "$patched/host/pos-alert.sh" mainnet > "$work/alert-log" 2>&1 && cat "$work/alert-log" "$work/alerts"; }
healthy() { node "$ROOT_A" false "$PEER_B=Synced" "$PEER_C=Synced"; for c in geth bn vc; do container "cmu-pos-$c" true 0; done; }
healthy
expect "all is well: no message" 0 "" alert
expect "and none was sent" 1 "" test -s "$work/alerts"
# fires <name> <pattern> <command that breaks it> <command that repairs it>
fires() {
  eval "$3"; expect "alert: $1" 0 "ALERT: .*$2" alert
  eval "$3"; expect "  only once" 0 "" alert; expect "  (silent)" 1 "" test -s "$work/alerts"
  eval "$4"; expect "  and once when it clears" 0 "^srv-a mainnet resolved: .*$2" alert
}
fires "finality" "finality is 5 epochs behind" 'change "s[\"beacon\"][\"/eth/v1/beacon/states/head/finality_checkpoints\"][\"data\"][\"finalized\"][\"epoch\"] = \"95\""' healthy
fires "a validator that is not live" "0 of 1 validators live" 'change "s[\"beacon\"][\"/eth/v1/validator/liveness/99\"][\"data\"][0][\"is_live\"] = False"' healthy
# lasts <name> <pattern> <command that breaks it> : one bad run, as in a normal restart, stays silent; two in a row do not.
lasts() {
  eval "$3"; expect "one run only: $1" 0 "" alert; expect "  (silent)" 1 "" test -s "$work/alerts"
  expect "  leaves no Python traceback in the alert log" 1 "" grep Traceback "$work/alert-log"
  healthy; expect "  and it is forgotten when all is well" 0 "" alert
  eval "$3"; expect "  a later single run" 0 "" alert; expect "  (silent)" 1 "" test -s "$work/alerts"
  expect "alert on the second run in a row: $1" 0 "ALERT: .*$2" alert
  expect "  only once" 0 "" alert; expect "  (silent)" 1 "" test -s "$work/alerts"
  healthy; expect "  and once when it clears" 0 "^srv-a mainnet resolved: .*$2" alert
}
no_liveness='change "s[\"beacon\"].pop(\"/eth/v1/validator/liveness/99\", None)"'
behind() { change "s['beacon']['/eth/v1/node/syncing']['data']['sync_distance'] = '$1'"; }
lasts "liveness refuses an old epoch" "cannot run: no liveness for epoch 99" "$no_liveness"
lasts "no index for the keys" "cannot run: no validator index" 'change "s[\"beacon\"][\"/eth/v1/beacon/states/head/validators?id=0x01\"][\"data\"] = []"'
lasts "a beacon node that is behind" "is 33 slots behind the clock" "behind 33"
behind 32; expect "one epoch behind" 0 "" alert; expect "  twice" 0 "" alert; expect "  is within the limit" 1 "" test -s "$work/alerts"
# After a long outage: the head moves and finality looks fine, but nobody signs.
healthy; behind 5000; eval "$no_liveness"
expect "a node that catches up: first run" 0 "" alert
expect "  second run: it is behind" 0 "ALERT: the beacon node is 5000 slots behind" alert
expect "  and the validators are not checked" 0 "ALERT: the validators check cannot run" cat "$work/alerts"
healthy; expect "  both clear" 0 "resolved: the beacon node is 5000" alert
expect "  (the check runs again)" 0 "resolved: the validators check cannot run" cat "$work/alerts"
change 's["beacon"].pop("/eth/v1/node/syncing", None)'
expect "the beacon node does not answer: at once" 0 "ALERT: the beacon node does not answer" alert
expect "  the validators check says so on the second run" 0 "ALERT: the validators check cannot run: the beacon node does not answer" alert
healthy; expect "  (cleared)" 0 "resolved: the validators check" alert
change 's["beacon"]["/eth/v1/node/syncing"]["data"]["head_slot"] = "31"; s["beacon"]["/eth/v1/beacon/states/head/finality_checkpoints"]["data"]["finalized"]["epoch"] = "0"'
expect "the first epoch after genesis" 0 "" alert; expect "  twice" 0 "" alert; expect "  (silent)" 1 "" test -s "$work/alerts"
healthy
fires "geth down" "cmu-pos-geth does not run" 'container cmu-pos-geth false 1' healthy
fires "a held validator client" "cmu-pos-vc does not run, HELD: .*operator: by hand" 'container cmu-pos-vc false 1; vc hold "by hand" > /dev/null' 'healthy; rm -f "$sd/vc.hold"'
fires "a validator client that just exited 1" "cmu-pos-vc does not run, HELD: .*the validator client failed \(exit 1\)" \
  'rm -f "$sd/vc.hold"; container cmu-pos-vc false 1' 'healthy; rm -f "$sd/vc.hold"'
fires "a doppelganger, whatever the exit code" "cmu-pos-vc does not run, HELD: .*a doppelganger was detected \(exit 0\)" \
  'rm -f "$sd/vc.hold"; container cmu-pos-vc false 0 "CRIT Doppelganger(s) detected"' 'healthy; rm -f "$sd/vc.hold"'
fires "a clean stop has no hold" "cmu-pos-vc does not run$" 'container cmu-pos-vc false 0' healthy
expect "  and writes none" 1 "" test -e "$sd/vc.hold"
fires "docker does not answer" "docker does not answer" 'touch "$work/docker/down"' 'rm -f "$work/docker/down"'
touch "$work/docker/down"
expect "  and no container is called stopped" 0 "" alert
expect "  (one message)" 1 "" grep "does not run" "$work/alerts"
rm -f "$work/docker/down"; expect "  (cleared)" 0 "resolved: docker" alert
fires "a missing disk margin" "only 5 % of the disk" 'echo 95 > "$work/disk"' 'echo 50 > "$work/disk"'
fires "a stalled disk" "waited for the disk 72 %" 'sed -i "s/avg300=[0-9.]*/avg300=72.10/" "$work/psi"' 'sed -i "s/avg300=[0-9.]*/avg300=0.10/" "$work/psi"'
fires "the clock" "not synchronized \(offset 0.7s\)" 'sed -i "s/0.0001/0.7/" "$work/bin/chronyc"' 'sed -i "s/0.7/0.0001/" "$work/bin/chronyc"'
node "$ROOT_A" false "$PEER_B=Synced"
expect "alert: a missing server on both layers" 0 "geth has 1 of 2 peers" alert
expect "  (the beacon node too)" 0 "beacon node has 1 of 2 peers" cat "$work/alerts"
healthy; expect "  both clear" 0 "resolved: the beacon node has 1" alert
stuck() { change "s['block_number'] = '$(printf '0x%x' "$block")'"; : > "$work/alerts"; PSI_IO_FILE="$work/psi" "$patched/host/pos-alert.sh" mainnet && cat "$work/alerts"; }
expect "alert: the head stands still" 0 "no new block in 5 minutes, head [0-9]+" stuck
expect "  and moves again" 0 "resolved: no new block" alert

# ---- the units --------------------------------------------------------------------------------------------
expect "units are installed with this path" 0 "" "$patched/host/pos-units.sh" install
expect "none keeps the placeholder" 1 "" grep -r "@MAINNET_DIR@" "$work/units"
expect "the cron line names the instance" 0 "" "$patched/host/pos-units.sh" alert mainnet
expect "(in the file preflight looks for)" 0 "pos-alert.sh mainnet" cat "$work/cron/cointmu-mainnet-alert"
: > "$work/systemctl"
expect "remove stops the validator client first" 0 "" "$patched/host/pos-units.sh" remove mainnet
expect "(order)" 0 "^cointmu-vc@mainnet.service cointmu-bn@mainnet.service cointmu-geth@mainnet.service$" \
  bash -c "sed -n 's/^disable --now \(.*service\)/\1/p' '$work/systemctl' | paste -sd' '"
expect "and takes the unit files away" 1 "" compgen -G "$work/units/cointmu-*"

# ---- refusals of the production modes ------------------------------------------------------------------
fresh; rm -f "$pos/vc/.started"
upgrade() { "$patched/scripts/upgrade-el.sh" --production "$@"; }
start() { "$patched/scripts/start.sh" --production "$@"; }
expect "upgrade-el refuses a server that is not frozen" 1 "not frozen" upgrade
expect "start refuses it too" 1 "not frozen" start nodes
touch "$work/state/freeze-steps/stop"; echo '{"block": 1}' > "$work/state/freeze.json"
(cd "$work/state" && sha256sum freeze.json > freeze.json.sha256)
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/pgrep"
expect "upgrade-el refuses while the old geth runs" 1 "old geth runs" upgrade
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/bin/pgrep"
mkdir -p "$work/backup"; echo data > "$work/backup/a"; (cd "$work/backup" && sha256sum a > SHA256SUMS); echo changed > "$work/backup/a"
expect "upgrade-el refuses a backup that does not verify" 1 "verify-backup failed" upgrade --backup "$work/backup"
echo '{}' > "$pos/chain-config/genesis.json"
expect "start refuses a datadir that was not upgraded for this genesis" 1 "not upgraded for this genesis.json" start nodes
# After a rollback: the first attempt signed, so the second needs other fork versions (plan O8).
cp -R "$pos/chain-config" "$work/chain-config.keep"
mkdir -p "$patched/chain-config" "$pos.rolled-back-1/vc" "$pos.rolled-back-1/chain-config"
sed -n 's/^\([A-Z]*_FORK_VERSION\)=/\1: /p' "$work/config/fork-schedule.env" > "$patched/chain-config/config.yaml"
cp "$patched/chain-config/config.yaml" "$pos.rolled-back-1/chain-config/"
echo '{}' > "$patched/chain-config/genesis.json"; echo ssz > "$patched/chain-config/genesis.ssz"
render_pins() { (cd "$patched/chain-config" && sha256sum genesis.json config.yaml genesis.ssz > pins.txt); }
chain_config() { bash -euc 'cd "$1"; for lib in lib lib-pos lib-pos-host; do source "$lib.sh"; [[ "$lib" != lib-pos ]] || pos_load mainnet; done; install_chain_config' _ "$patched/scripts"; }
render_pins
expect "a rollback before any signature needs no new fork versions" 0 "" chain_config
touch "$pos.rolled-back-1/vc/.started"
expect "a second attempt refuses the fork versions of the first" 1 "BELLATRIX_FORK_VERSION 0x19120002 was used before" chain_config
sed -i 's/: 0x191200/: 0x191201/' "$patched/chain-config/config.yaml"; render_pins
expect "and another GENESIS_FORK_VERSION, which the deposits are signed with" 1 "GENESIS_FORK_VERSION changed" chain_config
sed -i 's/^GENESIS_FORK_VERSION: .*/GENESIS_FORK_VERSION: 0x19120000/' "$patched/chain-config/config.yaml"; render_pins
expect "it takes new ones" 0 "" chain_config
rm -r "$pos.rolled-back-1" "$patched/chain-config" "$pos/chain-config"; mv "$work/chain-config.keep" "$pos/chain-config"
touch "$pos/vc/.started"
expect "upgrade-el never goes back to N after the validators have started" 1 "never made again from N" upgrade
rm "$pos/vc/.started"

# ---- identity files ------------------------------------------------------------------------------------------
# identity_file <file> <label> <address> [root]
identity_file() {
  python3 -I -c '
import base64, ipaddress, json, sys
file, label, ip, root = sys.argv[1:]
s = lambda b: b if len(b) == 1 and b[0] < 0x80 else bytes([0x80 + len(b)]) + b
port = (9100).to_bytes(2, "big")
body = b"\xb8\x40" + bytes(64) + s(b"\x01") + b"".join(s(k) + s(v) for k, v in
    [(b"id", b"v4"), (b"ip", ipaddress.IPv4Address(ip).packed), (b"tcp", port), (b"udp", port)])
json.dump({"label": label, "peer_id": "16Uiu2HAm" + label[-1].upper() * 44, "enode": f"enode://{ord(label[-1]):0128x}@{ip}:30313?discport=0",
    "enr": "enr:" + base64.urlsafe_b64encode(b"\xf8" + bytes([len(body)]) + body).decode().rstrip("="), "genesis_validators_root": root,
    "genesis_ssz_sha256": "1", "config_yaml_sha256": "2", "genesis_json_sha256": "3"}, open(file, "w"))' "$1" "$2" "$3" "${4:-0xaaaa}"
}
identity_file "$work/state/pos-identity-srv-a.json" srv-a "$OWN_IP"
identity_file "$work/b.json" srv-b 192.0.2.12; identity_file "$work/c.json" srv-c 192.0.2.13
rm "$pos/peers/"*
expect "peers: both files are needed" 1 "other 2 servers" start peers "$work/b.json"
identity_file "$work/x.json" srv-c 192.0.2.13 0xbbbb
expect "peers: another genesis is refused" 1 "genesis_validators_root differs" start peers "$work/b.json" "$work/x.json"
identity_file "$work/x.json" srv-c 192.0.2.99
expect "peers: an address outside the mesh is refused" 1 "192.0.2.99 is not in MESH_SERVERS" start peers "$work/b.json" "$work/x.json"
expect "peers: the same server twice is refused" 1 "same server twice" start peers "$work/b.json" "$work/b.json"
expect "nothing was installed" 1 "" compgen -G "$pos/peers/*"
node "$ROOT_A" false 16Uiu2HAmBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=Synced 16Uiu2HAmCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=Synced
expect "peers: both are installed and connected" 0 "step 'peers' done" start peers "$work/b.json" "$work/c.json"

# ---- the four fundings: an unsigned batch, never from the deployer in a rehearsal ---------------------------
container cmu-pos-geth true 0
chain_at() { change "s['blocks'] = {'0x64': {'difficulty': '$2', 'timestamp': hex($1)}}; s['accounts'] = {'0x000000000000000000000000000000000000dead': {'nonce': '0x7'}}"; s_block=0x64; change "s['block_number'] = '$s_block'"; }
now="$(date +%s)"
system() { "$patched/scripts/deploy-system.sh" "$@"; }
chain_at "$now" 0x20000
expect "fund refuses a proof-of-work head" 1 "proof-of-work" system --production fund --batch "$work/f.json" --nonce 7
chain_at "$now" 0x0
expect "fund refuses a nonce that is not the next one" 1 "is 7 on the chain, not 6" system --production fund --batch "$work/f.json" --nonce 6
expect "fund writes four transfers from the deployer" 0 "4 unsigned transaction" system --production fund --batch "$work/f.json" --nonce 7
expect "of 0.25 CMU each, nonces 7 to 10" 0 "^\[7, 8, 9, 10\] \{'250000000000000000'\} \{'0x'\}$" python3 -I -c '
import json, sys
t = json.load(open(sys.argv[1]))["transactions"]
print([x["nonce"] for x in t], {x["value"] for x in t}, {x["data"] for x in t})' "$work/f.json"
: > "$work/systemctl"
expect "deploy refuses senders without funds" 1 "does not hold exactly 0.25 CMU" system --production deploy
expect "before it restarts geth" 1 "" grep restart "$work/systemctl"
expect "nothing was sent" 1 "" grep -q sendRaw "$work/methods"
pins "$before" 100
expect "fund refuses after E" 1 "the contracts are late; move E" system --production fund --batch "$work/g.json" --nonce 7
pins "$before"

r="$work/rehearsal"; mkdir -p "$r/state" "$r/chain-config"; cp "$pos/chain-config/pins.txt" "$r/chain-config/"
sed -i 's/^SERVER_LABEL=.*/SERVER_LABEL=srv-c/' "$work/config/host.env"
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/bin/pgrep"
fresh; container cmu-r1-el117 true 0; change "s['peer_count'] = '0x0'"
echo 0x000000000000000000000000000000000000dEaD > "$work/r-secrets/throwaway-address.txt"
expect "a rehearsal never takes the deployer as funder" 1 "never sign for a rehearsal with it" system --rehearsal fund --batch "$work/r.json"
echo 0x1111111111111111111111111111111111111111 > "$work/r-secrets/throwaway-address.txt"
expect "a rehearsal funds from the throwaway key" 0 "4 unsigned transaction.* from 0x1111" system --rehearsal fund --batch "$work/r.json"
echo '"127.0.0.1:31306"' > "$work/docker/el-peers"; change "s['peer_count'] = '0x1'"
expect "the rehearsal's geth pair may peer on loopback" 0 "" in_lib require_rehearsal_host
echo '"127.0.0.1:31306 192.0.2.12:30303"' > "$work/docker/el-peers"
expect "but with nobody else" 1 "has a peer at 192.0.2.12" in_lib require_rehearsal_host
sed -i 's/^SERVER_LABEL=.*/SERVER_LABEL=srv-a/' "$work/config/host.env"

# ---- moving E --------------------------------------------------------------------------------------------------
fresh; healthy
# The devnet's files with this test's genesis time and Shanghai at epoch 1.
sed 's/^CAPELLA_FORK_EPOCH:.*/CAPELLA_FORK_EPOCH: 1/' "$mainnet/../devnet/chain-config/config.yaml" > "$pos/chain-config/config.yaml"
python3 -I -c 'import json, sys; g = json.load(open(sys.argv[1])); g["config"]["shanghaiTime"] = int(sys.argv[2]) + 192; json.dump(g, open(sys.argv[3], "w"))' \
  "$mainnet/../devnet/chain-config/genesis.json" "$before" "$pos/chain-config/genesis.json"
move() { "$patched/scripts/move-e.sh" --production "$@"; }
e_soon=$(((86400 + 3600) / 192)) e_far=$(((86400 + 90000) / 192))
pins "$before" "$e_soon"
expect "move-e refuses when E is an hour away" 1 "too late to move it safely" move --e 2000
pins "$before" "$e_far"
expect "move-e refuses an earlier E" 1 "can only move later" move --e 5
change 's["beacon"]["/eth/v1/beacon/states/head/finality_checkpoints"]["data"]["finalized"]["epoch"] = "90"'
expect "move-e refuses without finality" 1 "finality is 10 epochs behind" move --e 2000
expect "unless told why" 0 "going on without the finality check: srv-c is down" move --dry-run --e 2000 --without-finality "srv-c is down"
healthy
sum="$(sha256sum "$pos/chain-config/config.yaml")"
expect "move-e --dry-run stops the validator client first and geth last" 0 "" move --dry-run --e 2000
cp "$work/out" "$work/moved"
expect "(order)" 0 "^vc bn geth$" bash -c "sed -n 's/.*DRY-RUN: docker stop .* cmu-pos-//p' '$work/moved' | paste -sd' '"
expect "and changes nothing" 0 "" test "$sum" == "$(sha256sum "$pos/chain-config/config.yaml")"

# A failure at each step, then the same command again. What the nodes answer follows their containers: nothing
# while the beacon node is stopped, the new E once it is started on the new files.
cp -R "$pos/chain-config" "$work/cc-before"
cp "$work/scenario.json" "$work/old.json"
change "s['results'] = {'eth_config': {'next': {'activationTime': $((before + 2000 * 192))}}}; s['beacon']['/eth/v1/config/spec'] = {'data': {'DENEB_FORK_EPOCH': '2000'}}"
cp "$work/scenario.json" "$work/new.json"
cat > "$work/docker/nodes" << EOF
#!/usr/bin/env bash
[[ "\$*" != "\$(cat "$work/fail-on")" ]] || exit 1
[[ "\$1" == start ]] && echo "true 0" > "$work/docker/\$2.state" || echo "false 0" > "$work/docker/\$2.state"
case "\$2" in *-bn) scenario="$work/scenario.json" ;; *-bn-b) scenario="$work/scenario2.json" ;; *) exit 0 ;; esac
if [[ "\$1" == stop ]]; then echo '{}' > "\$scenario"; else cp "$work/new.json" "\$scenario"; fi
EOF
cat > "$work/bin/install" << EOF
#!/usr/bin/env bash
[[ "\$(cat "$work/fail-on")" != install || "\$*" != *config.yaml* ]] || exit 1
exec $(command -v install) "\$@"
EOF
chmod +x "$work/docker/nodes" "$work/bin/install"
old_state() {
  rm -rf "$pos/chain-config" "$sd/move-e"; cp -R "$work/cc-before" "$pos/chain-config"
  healthy; cp "$work/old.json" "$work/scenario.json"; echo none > "$work/fail-on"; echo 0 > "$work/docker/run-exit"
}
moved() {
  [[ ! -e "$sd/move-e" && "$(sed -n 's/^e_epoch=//p' "$pos/chain-config/pins.txt")" == 2000 ]] &&
    grep -q '^DENEB_FORK_EPOCH: 2000$' "$pos/chain-config/config.yaml" &&
    grep -q "\"cancunTime\": $((before + 2000 * 192))" "$pos/chain-config/genesis.json" &&
    [[ "$(cat "$work/docker/"cmu-pos-{geth,bn,vc}.state | sort -u)" == "true 0" ]]
}
old_state
expect "move-e in one go" 0 "E is 2000 on srv-a" move --e 2000
expect "  moved, and nothing is left unfinished" 0 "" moved
for failure in "stop-stack:stop cmu-pos-vc" "stop-stack:stop cmu-pos-bn" "stop-stack:stop cmu-pos-geth" "apply-config:install" \
  "apply-config:geth init" "start-nodes:start cmu-pos-geth" "start-nodes:start cmu-pos-bn" "start-validators:start cmu-pos-vc"; do
  old_state; echo "${failure#*:}" > "$work/fail-on"
  [[ "$failure" != *init ]] || echo 1 > "$work/docker/run-exit"
  expect "move-e fails at '${failure#*:}'" 1 "step ${failure%%:*} failed" move --e 2000
  echo none > "$work/fail-on"; echo 0 > "$work/docker/run-exit"
  expect "  the same command finishes it" 0 "going on with the unfinished move to E=2000" move --e 2000
  expect "  moved, and nothing is left unfinished" 0 "" moved
done
old_state; echo "stop cmu-pos-geth" > "$work/fail-on"
expect "an unfinished move" 1 "step stop-stack failed" move --e 2000
echo none > "$work/fail-on"
expect "  refuses another epoch" 1 "the move to E=2000 is not finished" move --e 2001
pins "$before" 440
expect "  refuses once the old E has passed" 1 "has passed during an unfinished move" move --e 2000
pins "$before" "$e_soon"
expect "  goes on when the old E has come close" 0 "E is 2000 on srv-a" move --e 2000
old_state; echo '{}' > "$work/scenario.json"
expect "a first move with the beacon node down is refused" 1 "the beacon node does not answer, so finality is unknown" move --e 2000
cp "$work/out" "$work/refused"
expect "  without an arithmetic error" 1 "" grep "syntax error" "$work/refused"
expect "  and leaves no mark" 1 "" test -e "$sd/move-e"

# The rehearsal has two node pairs: one that is done must not hide the other.
old_state; rm -f "$work/docker/"*.state
sed -i 's/^SERVER_LABEL=.*/SERVER_LABEL=srv-c/' "$work/config/host.env"
sed -i "s/^R_EL117B_HTTP_PORT=.*/R_EL117B_HTTP_PORT=$port2/" "$work/config/rehearsal.env"
cp "$work/cc-before/"* "$r/chain-config/"
cp "$work/new.json" "$work/scenario.json"
pair() { "$patched/scripts/move-e.sh" --dry-run --rehearsal --e 2000; }
echo '{}' > "$work/scenario2.json"
expect "one of two pairs done: the move goes on" 0 "DRY-RUN: docker stop .* cmu-r1-el117-b" pair
cp "$work/new.json" "$work/scenario2.json"
expect "both done: only the validator clients are started" 0 "have E=2000 already" pair

# For real, before pos-units.sh --rehearsal adopt has made the instances' state directories.
sed -i "s/^REHEARSAL_USER=.*/REHEARSAL_USER=$(id -un)/" "$work/config/rehearsal.env"
cp "$work/old.json" "$work/scenario.json"; cp "$work/old.json" "$work/scenario2.json"
expect "a rehearsal before adopt has no state directory" 1 "" test -e "$r/state/pos-a"
echo "stop cmu-r1-bn" > "$work/fail-on"
expect "  a move that fails there" 1 "step stop-stack failed" "$patched/scripts/move-e.sh" --rehearsal --e 2000
echo none > "$work/fail-on"
expect "  is finished by the same command" 0 "going on with the unfinished move to E=2000" "$patched/scripts/move-e.sh" --rehearsal --e 2000
expect "  E has moved" 0 "^e_epoch=2000$" cat "$r/chain-config/pins.txt"
expect "  and nothing is left unfinished" 1 "" test -e "$r/state/pos-a/move-e"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
