#!/usr/bin/env bash
# Offline tests of the mainnet scripts: the rehearsal-only guard, step timing and --dry-run in
# lib.sh, and the read-only scripts against fake-rpc.py on localhost (deploy-deposit.sh --verify,
# verify-deposits.sh, check-readonly.sh, balance_sample.py). docker and pgrep are stubs; no
# container, no root, no network beyond 127.0.0.1. Needs bash, curl and python3.
# Run: mainnet/test/test-scripts.sh
set -euo pipefail

# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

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
expect "the deployer transfer is 2,018 CMU in hex" 0 "^0x6d6560342d82480000$" in_lib dec_to_hex "$(. "$mainnet/config/rehearsal.env" && echo "$R_DEPLOYER_TRANSFER_WEI")"
expect "an empty required input is refused" 1 "X is required" in_lib empty_input
expect "a failed cast send logs cast's own error" 1 "cast send failed: .*max fee too low" in_lib cast_send --rpc-url "$url" 0x0
testnet_files() { write_testnet_dir "$work/testnet" rehearsal && ls "$work/testnet"; }
expect "the key-creation testnet dir has both block files (Lighthouse v8.3.3)" 0 "deposit_contract_block.txt" in_lib testnet_files

# ---- deploy-deposit.sh --verify ------------------------------------------------------------------
runtime="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["alloc"]["0x00000000219ab540356cBB839Cbe05303d7705Fa"]["code"])' "$mainnet/../devnet/chain-config/genesis.json")"
count_hex() { python3 -I -c 'import sys; n = int(sys.argv[1]); print("0x" + (32).to_bytes(32, "big").hex() + (8).to_bytes(32, "big").hex() + n.to_bytes(8, "little").hex().ljust(64, "0"))' "$1"; }
empty_root=0xd70a234731285c6804c2a4f56711ddb8c82c99740f207854891028af34e27e5e
# contract_scenario <runtime code> <count> [creation input] [receipt status] : the contract (at
# created_address, lowercase, if set) was created
# in block 7 and the head is block 1000, so a non-archive node no longer has the state of block 7.
creation="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["bytecode"])' "$mainnet/contracts/deposit-contract.json")"
contract_scenario() {
  python3 -I - "${created_address:-$DEPOSIT_CONTRACT}" "$1" "$(count_hex "$2")" "$empty_root" "${3:-$creation}" "${4:-0x1}" > "$work/scenario.json" << 'PY'
import json, sys
address, code, count, root, creation, status = sys.argv[1:]
tx = "0x" + "c1" * 32
print(json.dumps({
    "block_number": hex(1000),
    "blocks": {"0x7": {"number": "0x7", "transactions": [
        {"hash": "0x" + "c0" * 32, "to": "0x" + "11" * 20, "input": "0x"}, {"hash": tx, "to": None, "input": creation}]}},
    "receipts": {tx: {"status": status, "contractAddress": address}},
    "accounts": {address: {"code": code}},
    "calls": {"0x621fd130": count, "0xc5f2892f": root}}))
PY
}
verify_contract() { "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url" "$@"; }
contract_scenario "$runtime" 0
expect "deploy-deposit --verify works 993 blocks later on a non-archive node" 0 "verified: canonical code, 0 deposits" \
  verify_contract --out "$work/verified.env"
expect "and records the contract" 0 "DEPOSIT_CONTRACT_BLOCK=7" cat "$work/verified.env"
contract_scenario 0x6080 0
expect "deploy-deposit --verify refuses other code" 1 "not the canonical deposit contract" verify_contract
contract_scenario "$runtime" 0 0x6080
expect "deploy-deposit --verify refuses another creation code" 1 "no transaction in block 7" verify_contract
contract_scenario "$runtime" 0 "$creation" 0x0
expect "deploy-deposit --verify refuses a failed creation" 1 "no transaction in block 7" verify_contract
expect "deploy-deposit --verify refuses a block without the creation" 1 "no block 9 " \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 9 --rpc "$url"
contract_scenario "$runtime" 1
expect "deploy-deposit --verify refuses a count that the logs do not show" 1 "count is 1, but the logs show 0" verify_contract
# used_contract : two deposits since the creation, in the logs and in the contract's count and root.
used_contract() {
  contract_scenario "$runtime" 2
  python3 -I - "$here" "$work/scenario.json" << 'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from test_py import deposits, ethcodec, event_log, vector_entries
scenario, entries = json.load(open(sys.argv[2])), vector_entries()
scenario["logs"] = [event_log(e, i, f"0x{i:064x}") for i, e in enumerate(entries)]
scenario["calls"]["0xc5f2892f"] = "0x" + deposits.deposit_tree_root([ethcodec.unhex(e["deposit_data_root"]) for e in entries]).hex()
json.dump(scenario, open(sys.argv[2], "w"))
PY
}
used_contract
expect "deploy-deposit --verify passes a contract with logged deposits" 0 "verified: canonical code, 2 deposits" verify_contract
rm "$work/verified.env"
expect "but does not record a used contract" 1 "already has 2 deposit" verify_contract --out "$work/verified.env"
expect "and writes no file for it" 1 "" test -e "$work/verified.env"
scenario '{"chain_id": "0x4ab9"}'
expect "deploy-deposit --verify refuses another chain" 1 "is not chain 1912" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT" --block 7 --rpc "$url"

# ---- unsigned batches for the offline signer ------------------------------------------------------
print_creation() { "$mainnet/scripts/deploy-deposit.sh" --print --nonce "$1" --rpc "$url" --batch "$work/creation.batch.json"; }
deployer=0x000000000000000000000000000000000000dead
scenario "{\"accounts\": {\"$deployer\": {\"nonce\": \"0x1\"}}}"
expect "deploy-deposit --print refuses a nonce that is not the chain's" 1 "next nonce of .* is 1 on the chain, not 0" print_creation 0
expect "deploy-deposit --print writes the creation batch" 0 "nonce 1: deposit contract creation" print_creation 1
expect "the batch has the fixed gas limit and gas price" 0 "2500000 3000000000 None" python3 -I -c \
  'import json, sys; t = json.load(open(sys.argv[1]))["transactions"][0]; print(t["gas"], t["gasPrice"], t["to"])' "$work/creation.batch.json"
expect "deploy-deposit --print does not overwrite a batch" 1 "exists already" print_creation 1
scenario "{\"accounts\": {\"$deployer\": {\"nonce\": \"0x1\", \"pending_nonce\": \"0x2\"}}}"
expect "deploy-deposit --print refuses while a transaction is pending" 1 "has pending transactions" print_creation 1

fixture="$here/fixtures/lighthouse-hoodi-0x01-deposits.json"
printf 'DEPOSIT_CONTRACT_ADDRESS=%s\nDEPOSIT_CONTRACT_BLOCK=7\n' "$DEPOSIT_CONTRACT" > "$work/batch-contract.env"
deposit_batch() {
  "$mainnet/scripts/check-deposit-data.sh" --dry-run "$fixture" "$fixture" "$fixture" --batch "$work/deposits.batch.json" \
    --contract-env "$work/batch-contract.env" --nonce 0 --rpc "$url"
}
contract_scenario "$runtime" 0
expect "check-deposit-data --batch --dry-run checks, writes nothing" 0 "DRY-RUN: write the unsigned deposits from nonce 0" deposit_batch
contract_scenario 0x6080 0
expect "check-deposit-data --batch refuses a wrong contract" 1 "not the canonical deposit contract" deposit_batch
sed -i "s/^DEPOSIT_FUNDERS=.*/DEPOSIT_FUNDERS=\"$FUNDER $WITHDRAWAL\"/" "$work/config/deposits.env"
expect "check-deposit-data --batch refuses two senders" 1 "DEPOSIT_FUNDERS=.*is not an EIP-55" deposit_batch
sed -i "s/^DEPOSIT_FUNDERS=.*/DEPOSIT_FUNDERS=\"$FUNDER\"/" "$work/config/deposits.env"
# A copy that records its state in the work dir instead of /var/lib, for a run without --dry-run.
cp -R "$mainnet/scripts" "$mainnet/contracts" "$work/" && mkdir -p "$work/state"
sed -i "s#^readonly MAINNET_STATE_DIR=.*#readonly MAINNET_STATE_DIR=$work/state#" "$work/scripts/lib.sh"
real_batch() {
  "$work/scripts/check-deposit-data.sh" "$fixture" "$fixture" "$fixture" --batch "$work/real.batch.json" \
    --contract-env "$work/batch-contract.env" --nonce 0 --rpc "$url"
}
contract_scenario "$runtime" 0
expect "check-deposit-data --batch writes the deposits of all three files" 0 "^6 unsigned transaction" real_batch
# A receipt gives the address in lowercase; 0x4242.. has no letters and cannot show the difference.
readonly LETTERS=0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed
created_address="${LETTERS,,}"
contract_scenario "$runtime" 0
expect "--verify --out accepts a lowercase address" 0 "verified: canonical code" \
  "$mainnet/scripts/deploy-deposit.sh" --verify "$created_address" --block 7 --rpc "$url" --out "$work/batch-contract.env"
expect "and records it checksummed" 0 "^DEPOSIT_CONTRACT_ADDRESS=$LETTERS$" cat "$work/batch-contract.env"
rm "$work/real.batch.json"
expect "check-deposit-data --batch takes that env file" 0 "to $LETTERS" real_batch
# The same for --rehearsal, whose address comes from cast's receipt (the copy skips the root check).
sed -i 's/^require_root() {$/&\n  return 0/' "$work/scripts/lib.sh"
mkdir -p "$work/rehearsal/state"
echo "{\"status\": \"0x1\", \"contractAddress\": \"$created_address\", \"blockNumber\": \"0x7\"}" > "$work/docker/send-hash"
expect "deploy-deposit --rehearsal deploys" 0 "verified: canonical code" "$work/scripts/deploy-deposit.sh" --rehearsal
expect "and records the address checksummed" 0 "^DEPOSIT_CONTRACT_ADDRESS=$LETTERS$" cat "$work/rehearsal/state/deposit-contract.env"
rm -r "$work/rehearsal/state" "$work/docker/send-hash"
created_address=""
# batch_tool : tx_batch.py for deposits, as check-deposit-data.sh calls it.
batch_tool() {
  python3 -I "$mainnet/scripts/py/tx_batch.py" deposits --from "$FUNDER" --nonce 5 --gas 200000 --gas-price 3000000000 \
    --contract "$DEPOSIT_CONTRACT" --out "$work/deposits.batch.json" --done "$work/done.txt" "$fixture"
}
: > "$work/done.txt"
expect "the deposit batch has one transaction per deposit" 0 "^2 unsigned transaction" batch_tool
python3 -I -c 'import json, sys; print("0x" + json.load(open(sys.argv[1]))[0]["pubkey"])' "$fixture" > "$work/done.txt"
expect "a pubkey that is already deposited is left out" 0 "^1 unsigned transaction" batch_tool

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
decode_unowned() {
  python3 -I "$mainnet/scripts/py/unowned_tx.py" | python3 -I -c '
import sys
raw = sys.stdin.read().strip()
assert raw.startswith("0xf8") and "dead8080820f1" in raw, raw'
}
expect "the test transaction is a chain 1912 transfer of 0 to the burn address" 0 "" decode_unowned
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
ro_args="--config /data/no-p2p.toml --datadir /data --nodiscover --maxpeers 0 --rpc.txfeecap 1e-18 --http --http.addr 127.0.0.1 --http.port"
echo "$ro_args $port --syncmode full" > "$work/docker/args.cmu-r1-ro"
check_ro() { "$mainnet/scripts/check-readonly.sh" --rpc "$url" --container cmu-r1-ro --freeze "$work/freeze.json" --sample "$work/balances.json"; }
# refuses_to_send <name> <pattern> : the check fails, and the node never got a transaction.
refuses_to_send() {
  : > "$work/methods"
  expect "check-readonly $1" 1 "$2" check_ro
  cp "$work/out" "$work/refusal"
  expect "and says that it sent nothing" 0 "no transaction was sent" cat "$work/refusal"
  expect "and the node got none" 1 "" grep -E 'eth_send' "$work/methods"
}
expect "check-readonly passes a capped, isolated node at N" 0 "read-only check passed" check_ro
expect "and the node got both test sends" 0 "^2$" grep -c 'eth_send' "$work/methods"
readonly_scenario open
expect "check-readonly fails when a send is accepted" 1 "ACCEPTED: the fee cap does not work" check_ro
readonly_scenario capped
echo '"[\"[::]:30303\",0,30303,0]"' > "$work/docker/p2p"
refuses_to_send "refuses a node with a P2P listener" "P2P is not off"
echo '"[\"\",0,0,1]"' > "$work/docker/p2p"
refuses_to_send "refuses a node with a peer" "P2P is not off"
echo unknown > "$work/docker/p2p"
refuses_to_send "refuses a node whose P2P state it cannot read" "P2P is not off"
rm "$work/docker/p2p"
echo "$ro_args 1" > "$work/docker/args.cmu-r1-ro"
refuses_to_send "refuses a URL that is not this container's" "is not the loopback RPC of cmu-r1-ro"
echo "--datadir /data --maxpeers 0 --http --http.addr 127.0.0.1 --http.port $port " > "$work/docker/args.cmu-r1-ro"
refuses_to_send "refuses a node without --nodiscover and the fee cap" "runs without --rpc.txfeecap 1e-18"
echo '{"block": 9, "hash": "0x0"}' > "$work/freeze-other.json"
echo "$ro_args $port " > "$work/docker/args.cmu-r1-ro"
cp "$work/freeze.json" "$work/freeze-good.json"; cp "$work/freeze-other.json" "$work/freeze.json"
refuses_to_send "refuses a node that is not at N" "head 10, N is 9"
cp "$work/freeze-good.json" "$work/freeze.json"
python3 -I -c 'import json, sys; s = json.load(open(sys.argv[1])); s["accounts"]["0x%040x" % 0xb0]["balance"] = "0x1"; json.dump(s, open(sys.argv[1], "w"))' "$work/scenario.json"
expect "balance sample detects a changed balance" 1 "balance: 1 at block 10" \
  python3 -I "$mainnet/scripts/py/balance_sample.py" compare --rpc "$url" --sample "$work/balances.json"

# ---- Docker: no default bridge on the hosts, so every `docker run` names its network --------------
no_network="$(grep -nE '^[^#]*docker run ' "$mainnet"/scripts/*.sh "$mainnet"/host/*.sh | grep -v -- '--network ' || true)"
[[ -z "$no_network" ]] && echo "ok   every docker run names --network" ||
  { echo "FAIL docker run without --network:"; echo "$no_network"; failures=$((failures + 1)); }
# apt-cache madison lists many versions: a reader that stops at the match kills it (exit 141).
mkdir -p "$work/apt-bin"
printf '#!/usr/bin/env bash\necho " $2 | 5:29.10.2-1~$APT_ID.1~test | repo"; echo " $2 | 2.4.3-1~$APT_ID.1~test | repo"\nfor ((i = 0; i < 20000; i++)); do echo " $2 | 5:1.0.$i-1~$APT_ID.1~test | repo"; done\n' > "$work/apt-bin/apt-cache"
printf '#!/usr/bin/env bash\nwhile [[ "$1" != -o ]]; do shift; done\necho test-key > "$2"\n' > "$work/apt-bin/curl"
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/apt-bin/dpkg-query"
printf '#!/usr/bin/env bash\necho amd64\n' > "$work/apt-bin/dpkg"
chmod +x "$work/apt-bin/"*
sed -i "s/^DOCKER_APT_GPG_FILE_SHA256=.*/DOCKER_APT_GPG_FILE_SHA256=$(echo test-key | sha256sum | cut -d' ' -f1)/" "$work/config/docker.env"
# This host may have Docker and its own daemon.json (CI's runner does).
cp -R "$mainnet" "$work/docker-kit"
sed -i "s#^readonly DAEMON_JSON=.*#readonly DAEMON_JSON=$work/daemon.json#" "$work/docker-kit/host/install-docker.sh"
docker_dry_run() { APT_ID="$(. /etc/os-release && echo "$ID")" PATH="$work/apt-bin:$PATH" "$work/docker-kit/host/install-docker.sh" --dry-run; }
expect "install-docker finds the pinned versions in a long list" 0 \
  "docker-ce=5:29.10.2-1~.* docker-ce-cli=5:29.10.2-1~.* containerd.io=2.4.3-1~" docker_dry_run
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
PROD_PATH=/nonexistent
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
for script in deploy-deposit init-validator-keys check-deposit-data verify-deposits freeze freeze-production \
  readonly-node backup upgrade-el render-chain-config start deploy-system move-e verify rehearsal-wipe rollback check-services; do
  expect "$script refuses a bad option" 1 "usage|ERROR" "$mainnet/scripts/$script.sh" --no-such-option
done

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
