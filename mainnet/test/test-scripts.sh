#!/usr/bin/env bash
# Offline tests of the mainnet scripts: the rehearsal-only guard, step timing and --dry-run in
# lib.sh, and the read-only scripts against fake-rpc.py on localhost (deploy-deposit.sh --verify,
# verify-deposits.sh, check-readonly.sh, balance_sample.py). docker and pgrep are stubs; no
# container, no root, no network beyond 127.0.0.1. Needs bash, curl and python3.
# Run: mainnet/test/test-scripts.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
mainnet="$here/.."
work="$(mktemp -d)"
fake_pid=""
fake2_pid=""
trap 'kill "$fake_pid" "$fake2_pid" 2> /dev/null || true; rm -rf "$work"' EXIT
failures=0

readonly FUNDER=0xAAaA000000000000000000000000000000000001
readonly WITHDRAWAL=0x0f51bb10119727a7e5eA3538074fb341F56B09Ad
readonly DEPOSIT_CONTRACT=0x4242424242424242424242424242424242424242

# expect <name> <exit code> <output pattern or ""> <command...>
expect() {
  local name="$1" want="$2" pattern="$3" got=0
  shift 3
  # Not `cmd || got=$?`: that context would switch errexit off inside the scripts' steps.
  set +e
  "$@" > "$work/out" 2>&1
  got=$?
  set -e
  if [[ "$got" == "$want" ]] && { [[ -z "$pattern" ]] || grep -qE -- "$pattern" "$work/out"; }; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got (want $want), pattern '$pattern'"; sed 's/^/     /' "$work/out"
    failures=$((failures + 1))
  fi
}

# ---- fake environment ----------------------------------------------------------------------------
mkdir -p "$work/bin" "$work/docker" "$work/config" "$work/rehearsal"
echo '{}' > "$work/scenario.json"
echo '{}' > "$work/scenario2.json"
# A second fake stands for the second beacon node (bn-b).
python3 -I "$here/fake-rpc.py" "$work/scenario.json" "$work/port" &
fake_pid=$!
python3 -I "$here/fake-rpc.py" "$work/scenario2.json" "$work/port2" &
fake2_pid=$!
for _ in $(seq 50); do [[ -s "$work/port" && -s "$work/port2" ]] && break; sleep 0.1; done
port="$(cat "$work/port")" port2="$(cat "$work/port2")"
url="http://127.0.0.1:$port"

cp "$mainnet/config/images.env" "$mainnet/config/requirements-bls.txt" "$mainnet/config/docker.env" "$work/config/"
sed 's/^MIN_GENESIS_ACTIVE_VALIDATOR_COUNT=.*/MIN_GENESIS_ACTIVE_VALIDATOR_COUNT=2/' \
  "$mainnet/config/fork-schedule.env" > "$work/config/fork-schedule.env"
sed -e "s#^REHEARSAL_DIR=.*#REHEARSAL_DIR=$work/rehearsal#" -e "s#^REHEARSAL_LOG_DIR=.*#REHEARSAL_LOG_DIR=$work/rehearsal/logs#" \
  -e "s#^R_EL110_HTTP_PORT=.*#R_EL110_HTTP_PORT=$port#" -e "s#^R_RO_HTTP_PORT=.*#R_RO_HTTP_PORT=$port#" \
  -e "s#^R_BN_HTTP_PORT=.*#R_BN_HTTP_PORT=$port#" -e "s#^R_BN2_HTTP_PORT=.*#R_BN2_HTTP_PORT=$port2#" \
  "$mainnet/config/rehearsal.env" > "$work/config/rehearsal.env"
host_env() {
  cat > "$work/config/host.env" << EOF
SERVER_LABEL=${1:-srv-c}
HOST_NAME=${2:-$(hostname -s)}
HOST_MACHINE_ID=test-machine
DEPLOYER_ADDRESS=0x000000000000000000000000000000000000dEaD
PROD_P2P_PORTS="30303 30304"
EOF
}
host_env
printf 'WITHDRAWAL_ADDRESS=%s\nDEPOSIT_FUNDERS="%s"\n' "$WITHDRAWAL" "$FUNDER" > "$work/config/deposits.env"
echo test-machine > "$work/machine-id"

# docker stub: running containers in docker/running, their args in docker/args.<name>.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR"
case "$1" in
  ps) cat "$d/running" 2> /dev/null; exit 0 ;;
  inspect)
    name="${*: -1}"
    if [[ "$3" == *Running* ]]; then grep -qx -- "$name" "$d/running" 2> /dev/null && echo true || echo false
    else cat "$d/args.$name" 2> /dev/null; fi ;;
  exec) cat "$d/peers" 2> /dev/null || echo 0 ;;
  run)
    # cast 1.10 prints --json errors to stdout as an envelope.
    if [[ " $* " == *" send "* ]]; then
      echo '{"schema_version":1,"success":false,"data":null,"errors":[{"level":"error","code":"cast.error","message":"max fee too low"}],"warnings":[]}'
      exit 1
    elif [[ " $* " == *" wallet new "* ]]; then echo '{"schema_version":1,"success":true,"data":[{"address":"0x1111111111111111111111111111111111111111","private_key":"0x01"}],"errors":[],"warnings":[]}'
    elif [[ " $* " == *" mktx "* ]]; then echo 0xf86b80843b9aca0082520894000000000000000000000000000000000000dead8080
    fi ;;
esac
echo "$*" >> "$d/calls"
EOF
printf '#!/usr/bin/env bash\n[[ -e "%s/bootnode" ]]\n' "$work" > "$work/bin/pgrep"
chmod +x "$work/bin/docker" "$work/bin/pgrep"
export PATH="$work/bin:$PATH" CMU_CONFIG_DIR="$work/config" MACHINE_ID_FILE="$work/machine-id" STUB_DIR="$work/docker"

in_lib() { (source "$mainnet/scripts/lib.sh" && "$@"); }
scenario() { printf '%s\n' "$1" > "$work/scenario.json"; }

# ---- the rehearsal-only guard ---------------------------------------------------------------------
expect "guard passes on srv-c with nothing running" 0 "" in_lib require_rehearsal_host
host_env srv-a; expect "guard refuses another label" 1 "run on srv-c only" in_lib require_rehearsal_host
host_env srv-c other-host; expect "guard refuses another host name" 1 "host name" in_lib require_rehearsal_host
host_env; echo other > "$work/machine-id"; expect "guard refuses another machine id" 1 "machine id" in_lib require_rehearsal_host
echo test-machine > "$work/machine-id"
touch "$work/bootnode"; expect "guard refuses a running bootnode" 1 "bootnode process" in_lib require_rehearsal_host
rm "$work/bootnode"
mkdir -p "$work/rehearsal/el110/geth" && echo '[]' > "$work/rehearsal/el110/geth/static-nodes.json"
expect "guard refuses a peer list in a rehearsal datadir" 1 "peer list" in_lib require_rehearsal_host
rm "$work/rehearsal/el110/geth/static-nodes.json"
echo cmu-r1-el110 > "$work/docker/running"
echo "--datadir /data --bootnodes enode://x" > "$work/docker/args.cmu-r1-el110"
expect "guard refuses a container with a bootnode" 1 "bootnode or static peer" in_lib require_rehearsal_host
echo "--datadir /data --maxpeers 0" > "$work/docker/args.cmu-r1-el110"
scenario '{"peer_count": "0x1"}'; expect "guard refuses a node with a peer" 1 "has 1 peer" in_lib require_rehearsal_host
scenario '{"peer_count": "0x0"}'; expect "guard passes with a running node without peers" 0 "" in_lib require_rehearsal_host
: > "$work/docker/running"

# The two rehearsal beacon nodes may peer with each other on loopback, and with nothing else.
readonly BN1_ID=16Uiu2HAmBn1BeaconNodeFirst BN2_ID=16Uiu2HAmBn2BeaconNodeSecond
# bn_scenario <file> <own id> <peer id> <peer address>
bn_scenario() {
  printf '{"beacon": {"/eth/v1/node/identity": {"data": {"peer_id": "%s"}}, "/eth/v1/node/peers?state=connected": {"data": [{"peer_id": "%s", "last_seen_p2p_address": "%s", "state": "connected"}]}}}\n' \
    "$2" "$3" "$4" > "$1"
}
printf 'cmu-r1-bn\ncmu-r1-bn-b\n' > "$work/docker/running"
echo "lighthouse bn --disable-discovery" > "$work/docker/args.cmu-r1-bn"
echo "lighthouse bn --boot-nodes /ip4/127.0.0.1/tcp/19000/p2p/$BN1_ID --trusted-peers $BN1_ID" > "$work/docker/args.cmu-r1-bn-b"
bn_scenario "$work/scenario.json" "$BN1_ID" "$BN2_ID" /ip4/127.0.0.1/tcp/19002
bn_scenario "$work/scenario2.json" "$BN2_ID" "$BN1_ID" /ip4/127.0.0.1/tcp/19000
expect "guard passes two beacon nodes peered on loopback" 0 "" in_lib require_rehearsal_host
bn_scenario "$work/scenario.json" "$BN1_ID" "$BN2_ID" /ip4/198.51.100.7/tcp/19002
expect "guard refuses a beacon peer off loopback" 1 "not a rehearsal beacon node on loopback" in_lib require_rehearsal_host
bn_scenario "$work/scenario.json" "$BN1_ID" 16Uiu2HAmStranger /ip4/127.0.0.1/tcp/9000
expect "guard refuses a loopback peer that is not bn-b" 1 "peer 16Uiu2HAmStranger" in_lib require_rehearsal_host
bn_scenario "$work/scenario.json" "$BN1_ID" "$BN2_ID" /ip4/127.0.0.1/tcp/19002
echo "lighthouse bn --boot-nodes /ip4/198.51.100.7/tcp/9000/p2p/$BN1_ID" > "$work/docker/args.cmu-r1-bn-b"
expect "guard refuses a boot node off loopback" 1 "not a loopback multiaddr" in_lib require_rehearsal_host
echo "lighthouse bn --boot-nodes enr:-Iu4QExample" > "$work/docker/args.cmu-r1-bn-b"
expect "guard refuses a boot ENR" 1 "not a loopback multiaddr" in_lib require_rehearsal_host
echo "lighthouse bn --libp2p-addresses /ip4/127.0.0.1/tcp/19000" > "$work/docker/args.cmu-r1-bn-b"
expect "guard refuses --libp2p-addresses" 1 "bootnode or static peer" in_lib require_rehearsal_host
echo '{}' > "$work/scenario.json"
: > "$work/docker/running"

# ---- lib: steps, dry-run, required inputs --------------------------------------------------------
failing() { false; echo "must not get here"; }
expect "a failing command ends its step" 1 "step=demo end status=fail" in_lib step demo failing
expect "a step logs its duration" 0 "step=demo end status=ok duration_s=[0-9]+" in_lib step demo true
dry() { DRY_RUN=1 run touch "$work/dry-file"; }
expect "--dry-run prints instead of running" 0 "DRY-RUN: touch" in_lib dry
[[ ! -e "$work/dry-file" ]] && echo "ok   --dry-run changed nothing" || { echo "FAIL dry-run created a file"; failures=$((failures + 1)); }
bad_address() { X=0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed require_address X; }
expect "a non-checksummed address is refused" 1 "not an EIP-55" in_lib bad_address
empty_input() { X="" require_set X; }
expect "an empty required input is refused" 1 "X is required" in_lib empty_input
expect "a failed cast send logs cast's own error" 1 "cast send failed: .*max fee too low" in_lib cast_send --rpc-url "$url" 0x0
testnet_files() { write_testnet_dir "$work/testnet" rehearsal && ls "$work/testnet"; }
expect "the key-creation testnet dir has both block files (Lighthouse v8.3.3)" 0 "deposit_contract_block.txt" in_lib testnet_files

# ---- deploy-deposit.sh --verify ------------------------------------------------------------------
runtime="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["alloc"]["0x00000000219ab540356cBB839Cbe05303d7705Fa"]["code"])' "$mainnet/../devnet/chain-config/genesis.json")"
count_hex() { python3 -I -c 'import sys; n = int(sys.argv[1]); print("0x" + (32).to_bytes(32, "big").hex() + (8).to_bytes(32, "big").hex() + n.to_bytes(8, "little").hex().ljust(64, "0"))' "$1"; }
empty_root=0xd70a234731285c6804c2a4f56711ddb8c82c99740f207854891028af34e27e5e
contract_scenario() {
  scenario "{\"accounts\": {\"${DEPOSIT_CONTRACT,,}\": {\"code\": \"$1\"}}, \"calls\": {\"0x621fd130\": \"$(count_hex "$2")\", \"0xc5f2892f\": \"$empty_root\"}}"
}
contract_scenario "$runtime" 0
expect "deploy-deposit --verify accepts the canonical contract" 0 "verified: canonical code" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url"
contract_scenario 0x6080 0
expect "deploy-deposit --verify refuses other code" 1 "not the canonical deposit contract" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url"
contract_scenario "$runtime" 1
expect "deploy-deposit --verify refuses a used contract" 1 "expected 0" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url"
scenario '{"chain_id": "0x4ab9"}'
expect "deploy-deposit --verify refuses another chain" 1 "is not chain 1912" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url"

# ---- verify-deposits.sh (production mode, --dry-run writes nothing) -----------------------------
printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=5\n' "$DEPOSIT_CONTRACT" > "$work/contract.env"
# deposits_scenario <sender of deposit 1> [extra deposit: yes]
deposits_scenario() {
  python3 -I - "$here" "$DEPOSIT_CONTRACT" "$1" "${2:-}" > "$work/scenario.json" << 'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
sys.path.insert(0, sys.argv[1] + "/../scripts/py")
import deposits, ethcodec
from test_py import event_log, vector_entries
entries = vector_entries()
if sys.argv[4]:
    entries.append(entries[0])
logs = [event_log(e, i, f"0x{i:064x}") for i, e in enumerate(entries)]
leaves = [ethcodec.unhex(e["deposit_data_root"]) for e in entries]
count = len(entries)
count_hex = "0x" + (32).to_bytes(32, "big").hex() + (8).to_bytes(32, "big").hex() + count.to_bytes(8, "little").hex().ljust(64, "0")
print(json.dumps({
    "block_number": "0x80",
    "logs": logs,
    "txs": {f"0x{i:064x}": {"from": sys.argv[3] if i == 1 else "0xaaaa000000000000000000000000000000000001"} for i in range(count)},
    "calls": {"0x621fd130": count_hex, "0xc5f2892f": "0x" + deposits.deposit_tree_root(leaves).hex()},
    "accounts": {sys.argv[2].lower(): {"balance": hex(count * 32 * 10**18)}},
}))
PY
}
deposits_scenario 0xaaaa000000000000000000000000000000000001
expect "verify-deposits passes two good deposits" 0 "deposits verified at block 128: 2 deposits" \
  "$mainnet/scripts/verify-deposits.sh" --dry-run --rpc "$url" --contract-env "$work/contract.env" "$here/fixtures/lighthouse-hoodi-0x01-deposits.json"
deposits_scenario 0xbbbb000000000000000000000000000000000002
expect "verify-deposits refuses a deposit from a non-funder" 1 "not a DEPOSIT_FUNDERS account" \
  "$mainnet/scripts/verify-deposits.sh" --dry-run --rpc "$url" --contract-env "$work/contract.env" "$here/fixtures/lighthouse-hoodi-0x01-deposits.json"
deposits_scenario 0xaaaa000000000000000000000000000000000001 extra
expect "verify-deposits refuses an extra (stranger's) deposit" 1 "get_deposit_count\(\) = 3, expected 2" \
  "$mainnet/scripts/verify-deposits.sh" --dry-run --rpc "$url" --contract-env "$work/contract.env" "$here/fixtures/lighthouse-hoodi-0x01-deposits.json"

# ---- balance_sample.py and check-readonly.sh -----------------------------------------------------
readonly_scenario() {
  python3 -I - "$1" > "$work/scenario.json" << 'PY'
import json, sys
blocks = {hex(n): {"number": hex(n), "hash": "0x%064x" % n, "miner": "0x%040x" % (0xa0 + n % 2),
                   "transactions": [{"from": "0x%040x" % 0xb0, "to": "0x%040x" % (0xc0 + n)}]} for n in range(1, 11)}
accounts = {"0x%040x" % a: {"balance": hex(a * 10**18), "nonce": "0x1"} for a in [0xa0, 0xa1, 0xb0] + list(range(0xc1, 0xcb))}
scenario = {"block_number": "0xa", "blocks": blocks, "accounts": accounts, "peer_count": "0x0",
            "errors": {"eth_sendTransaction": "unknown account"}}
if sys.argv[1] == "capped":
    scenario["errors"]["eth_sendRawTransaction"] = "tx fee (0.00 ether) exceeds the configured cap (0.00 ether)"
else:
    scenario["results"] = {"eth_sendRawTransaction": "0x" + "ab" * 32}
print(json.dumps(scenario))
PY
}
readonly_scenario capped
expect "balance sample taken" 0 "accounts sampled at block 10" \
  python3 -I "$mainnet/scripts/py/balance_sample.py" take --rpc "$url" --block 10 --out "$work/balances.json" --random 3 --scan-blocks 5
printf '{"block": 10, "hash": "0x%064x"}\n' 10 > "$work/freeze.json"
echo cmu-r1-ro > "$work/docker/running"
echo "--datadir /data --nodiscover --maxpeers 0 --rpc.txfeecap 1e-18 --http" > "$work/docker/args.cmu-r1-ro"
expect "check-readonly passes a capped, isolated node at N" 0 "read-only check passed" \
  "$mainnet/scripts/check-readonly.sh" --rpc "$url" --container cmu-r1-ro --freeze "$work/freeze.json" --sample "$work/balances.json"
readonly_scenario open
expect "check-readonly fails when a send is accepted" 1 "ACCEPTED: the fee cap does not work" \
  "$mainnet/scripts/check-readonly.sh" --rpc "$url" --container cmu-r1-ro --freeze "$work/freeze.json" --sample "$work/balances.json"
readonly_scenario capped
echo "--datadir /data --maxpeers 0 --http" > "$work/docker/args.cmu-r1-ro"
expect "check-readonly fails without --nodiscover and the fee cap" 1 "runs without --rpc.txfeecap 1e-18" \
  "$mainnet/scripts/check-readonly.sh" --rpc "$url" --container cmu-r1-ro --freeze "$work/freeze.json" --sample "$work/balances.json"
python3 -I -c 'import json, sys; s = json.load(open(sys.argv[1])); s["accounts"]["0x%040x" % 0xb0]["balance"] = "0x1"; json.dump(s, open(sys.argv[1], "w"))' "$work/scenario.json"
expect "balance sample detects a changed balance" 1 "balance: 1 at block 10" \
  python3 -I "$mainnet/scripts/py/balance_sample.py" compare --rpc "$url" --sample "$work/balances.json"

# ---- Docker: no default bridge on the hosts, so every `docker run` names its network --------------
no_network="$(grep -nE '^[^#]*docker run ' "$mainnet"/scripts/*.sh "$mainnet"/host/*.sh | grep -v -- '--network ' || true)"
[[ -z "$no_network" ]] && echo "ok   every docker run names --network" ||
  { echo "FAIL docker run without --network:"; echo "$no_network"; failures=$((failures + 1)); }
expect "install-docker refuses a bad option" 1 "usage" "$mainnet/host/install-docker.sh" --no-such-option

# ---- Lighthouse v8.3.3 vc flag rules (found by the offline two-beacon-node run) -----------------
# vc_calls : each `lighthouse vc` call in the scripts, its continuation lines joined into one line.
vc_calls() { awk '/lighthouse vc /{on=1} on{printf "%s ", $0; if ($0 !~ /\\$/) {print ""; on=0}}' "$mainnet"/scripts/*.sh; }
bad_vc="$(vc_calls | grep -E -- '--datadir .*--validators-dir|--validators-dir .*--datadir' || true)"
bad_vc+="$(vc_calls | grep -- '--http-address' | grep -v -- '--unencrypted-http-transport' || true)"
[[ -n "$(vc_calls)" && -z "$bad_vc" ]] && echo "ok   lighthouse vc calls use flags v8.3.3 accepts" ||
  { echo "FAIL lighthouse vc flags v8.3.3 refuses (or no vc call found):"; echo "$bad_vc"; failures=$((failures + 1)); }

# ---- preflight.sh: NTP in a container, UPS over the network or the Rehearsal 1 override ----------
# Stubs only for these runs (pf-bin first in PATH): timedatectl, chronyc (no chronyd answers),
# systemd-detect-virt, upsc (answers for ups@pve-test only) and date (+%F from ntp/today if set).
mkdir -p "$work/pf-bin" "$work/docker/ntp" "$work/prod/node-data"
real_date="$(command -v date)"
cat > "$work/pf-bin/timedatectl" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR/ntp"
case "$*" in
  "show -p NTPSynchronized --value") cat "$d/synced" 2> /dev/null || echo no ;;
  timesync-status) [[ -s "$d/timesync" ]] && cat "$d/timesync" ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/pf-bin/chronyc"
printf '#!/usr/bin/env bash\n[[ -e "$STUB_DIR/ntp/container" ]]\n' > "$work/pf-bin/systemd-detect-virt"
printf '#!/usr/bin/env bash\n[[ "$1" == ups@pve-test && -s "$STUB_DIR/ups" ]] && cat "$STUB_DIR/ups"\n' > "$work/pf-bin/upsc"
printf '#!/usr/bin/env bash\nif [[ "$*" == "-u +%%F" && -s "$STUB_DIR/ntp/today" ]]; then cat "$STUB_DIR/ntp/today"; else exec %s "$@"; fi\n' \
  "$real_date" > "$work/pf-bin/date"
chmod +x "$work/pf-bin/"*
# pf_env <label> [extra host.env line] : host.env with the production layout preflight needs.
pf_env() {
  host_env "$1"
  cat >> "$work/config/host.env" << EOF
PROD_USER=cmu-test-nobody
PROD_DIR=$work/prod
PROD_NODE_APP=cointmu-node
PROD_NODE_DATADIR=node-data
PROD_GETH_BIN=/bin/false
UPS_NAME=ups@pve-test
GUEST_SHUTDOWN_TIMEOUT_S=240
CLEAN_STOP_S=120
${2:-}
EOF
}
# Other checks (geth, PM2, firewall, guard) fail in this sandbox, so preflight exits 1; each case
# looks for its own line.
pf() { PATH="$work/pf-bin:$PATH" "$mainnet/scripts/preflight.sh"; }
ntp="$work/docker/ntp"
now_utc() { "$real_date" -u -d "${1:-now}" +%FT%TZ; }

pf_env srv-a; echo yes > "$ntp/synced"; echo '       Offset: -25.926ms' > "$ntp/timesync"
expect "preflight: NTP offset from timesyncd on a VM" 1 "OK +NTP synchronized, offset -0.025926s" pf
rm "$ntp/timesync"
expect "preflight: a VM without chronyc or timesyncd fails NTP" 1 "FAIL NTP offset unknown" pf
touch "$ntp/container"
expect "preflight: a container without HOST_NTP fails with how to set it" 1 "FAIL NTP: container without its own clock source; set HOST_NTP" pf
pf_env srv-b "HOST_NTP=\"yes 0.000377 $(now_utc)\""
expect "preflight: a container takes the Proxmox host's NTP state" 1 "OK +NTP: container on the Proxmox host's clock, synchronized, offset 0.000377s" pf
pf_env srv-b "HOST_NTP=\"yes 0.000377 $(now_utc '-2 days')\""
expect "preflight: a stale HOST_NTP fails" 1 "FAIL NTP: HOST_NTP was read at .*not within the last 24 h" pf
pf_env srv-b "HOST_NTP=\"no 0.000377 $(now_utc)\""
expect "preflight: an unsynchronized Proxmox host fails" 1 "FAIL NTP: the Proxmox host is not synchronized" pf
pf_env srv-b "HOST_NTP=\"yes 0.5 $(now_utc)\""
expect "preflight: a large host offset fails" 1 "FAIL NTP: the Proxmox host's offset '0.5' s is not within" pf
pf_env srv-b "HOST_NTP=\"yes abc $(now_utc)\""
expect "preflight: a non-numeric host offset fails" 1 "FAIL NTP: the Proxmox host's offset 'abc'" pf
rm "$ntp/container"

pf_env srv-a; echo OL > "$work/docker/ups"
expect "preflight: UPS on line over the network" 1 "OK +UPS ups@pve-test on line \(OL\)" pf
echo "OB DISCHRG" > "$work/docker/ups"
expect "preflight: UPS on battery fails" 1 "FAIL UPS: upsc 'ups@pve-test' gives 'OB DISCHRG'" pf
echo 2026-12-22 > "$ntp/today"
pf_env srv-c 'UPS_OVERRIDE="R1: no NUT on the host yet"'
expect "preflight: UPS_OVERRIDE warns for Rehearsal 1 on srv-c" 1 "WARN UPS NOT CHECKED: UPS_OVERRIDE='R1: no NUT on the host yet'" pf
echo 2027-01-02 > "$ntp/today"
expect "preflight: UPS_OVERRIDE is refused after Rehearsal 1 (R2, migration)" 1 "FAIL UPS_OVERRIDE is set, but it is allowed only for Rehearsal 1" pf
echo 2026-12-22 > "$ntp/today"
pf_env srv-a 'UPS_OVERRIDE="no NUT yet"'
expect "preflight: UPS_OVERRIDE is refused on another server" 1 "FAIL UPS_OVERRIDE is set" pf
rm "$ntp/today"
if ! PATH="${PATH#"$work/bin:"}" command -v upsc > /dev/null; then
  rm "$work/pf-bin/upsc"; pf_env srv-a
  expect "preflight: a guest without the NUT client fails with the package to install" 1 "FAIL UPS: upsc missing: install the NUT client only" pf
fi
host_env

# ---- every script refuses without its required inputs --------------------------------------------
for script in deploy-deposit init-validator-keys check-deposit-data verify-deposits freeze readonly-node \
  upgrade-el render-chain-config start deploy-system verify rehearsal-wipe; do
  expect "$script refuses a bad option" 1 "usage|ERROR" "$mainnet/scripts/$script.sh" --no-such-option
done

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
