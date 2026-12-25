#!/usr/bin/env bash
# Shared helpers for mainnet/scripts (migration plan sections 4 and 5). Source it; do not run it.
# Every script: --dry-run prints what would change and changes nothing; each step logs
# "step=<name> start" and "step=<name> end status=<ok|fail> duration_s=<n>" with UTC timestamps,
# to stderr and to a per-run log file, so Rehearsal 2 yields the step-time table.
# shellcheck disable=SC2034 # the constants below are read by the scripts that source this file

MAINNET_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="${CMU_CONFIG_DIR:-$MAINNET_DIR/config}"
PY_DIR="$MAINNET_DIR/scripts/py"
MACHINE_ID_FILE="${MACHINE_ID_FILE:-/etc/machine-id}"
SCRIPT_NAME="$(basename "$0" .sh)"
DRY_RUN=0
RUN_LOG=""

readonly CHAIN_ID_1912=0x778
readonly REHEARSAL_LABEL=srv-c
readonly HTTP_TIMEOUT_SECONDS=10
readonly WEI_PER_CMU=1000000000000000000
# Rehearsal containers: names start with this, so the guard and the wipe find all of them.
readonly R_CONTAINER_PREFIX=cmu-r1-

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [$SCRIPT_NAME] $*"
  printf '%s\n' "$line" >&2
  [[ -z "$RUN_LOG" ]] || printf '%s\n' "$line" >> "$RUN_LOG"
}
warn() { log "WARN: $*"; }
die() { log "ERROR: $*"; exit 1; }

for _env in images.env fork-schedule.env rehearsal.env; do
  # shellcheck source=/dev/null
  source "$CONFIG_DIR/$_env" || die "$CONFIG_DIR/$_env missing"
done
HOST_ENV_FILE="$CONFIG_DIR/host.env"
[[ -f "$HOST_ENV_FILE" ]] || die "$HOST_ENV_FILE missing: copy config/host.env.example and fill it in"
# shellcheck source=../config/host.env.example
source "$HOST_ENV_FILE"
for _var in SERVER_LABEL HOST_NAME HOST_MACHINE_ID; do
  [[ -n "${!_var:-}" ]] || die "$_var is not set in $HOST_ENV_FILE"
done

# start_run_log <dir> : from here on, log lines also go to <dir>/<UTC stamp>-<script>.log.
start_run_log() {
  ((DRY_RUN)) && return 0
  install -d -m 750 "$1"
  RUN_LOG="$1/$(date -u +%Y%m%dT%H%M%SZ)-$SCRIPT_NAME.log"
  log "run log $RUN_LOG"
}

# run <command...> : a command that changes something; printed instead of run under --dry-run.
run() {
  if ((DRY_RUN)); then
    log "DRY-RUN: $*"
    return 0
  fi
  "$@"
}

# step <name> <function> [args...] : runs one timed step in a subshell with errexit on (a function
# called after `||` would run with errexit off), so the first failing command ends the step.
step() {
  local name="$1" started status=0
  shift
  started="$(date +%s)"
  log "step=$name start"
  set +e
  (set -e; "$@")
  status=$?
  set -e
  log "step=$name end status=$( ((status == 0)) && echo ok || echo fail) duration_s=$(($(date +%s) - started))"
  ((status == 0)) || die "step $name failed (exit $status)"
}

# require_root : a real run needs root. --dry-run may go without, but then sees less.
require_root() {
  [[ $EUID -ne 0 ]] || return 0
  ((DRY_RUN)) || die "run as root (sudo): it needs the root-only secrets dir"
  warn "--dry-run without root: root-only state and the production user's PM2 are not visible"
}

# dry_without <file> <script that writes it> : true under --dry-run while an earlier step's output
# does not exist yet (nothing has run). The caller then goes on with placeholders or stops there.
dry_without() {
  ((DRY_RUN)) && [[ ! -s "$1" ]] || return 1
  log "DRY-RUN: $1 is not there yet ($2 writes it)"
}

# as_prod <shell command> : as the production user, with that user's HOME and PROD_PATH. The kit
# installs pm2 and node through nvm, which a non-interactive shell does not have on its PATH.
as_prod() {
  local home
  home="$(getent passwd "$PROD_USER" | cut -d: -f6)"
  runuser -u "$PROD_USER" -- env HOME="$home" PATH="$PROD_PATH:/usr/local/bin:/usr/bin:/bin" \
    bash -c "cd && $1"
}

# prod_apps : "<name>=<status> ..." of the production user's PM2 apps; fails when PM2 does not answer.
prod_apps() {
  as_prod 'pm2 jlist' 2> /dev/null | python3 -I -c '
import json, sys
apps = {a["name"]: a["pm2_env"]["status"] for a in json.load(sys.stdin)}
print(" ".join(f"{n}={s}" for n, s in sorted(apps.items())))' 2> /dev/null
}

# require_set <VAR>... : refuse when a required input is empty.
require_set() {
  local var
  for var in "$@"; do [[ -n "${!var:-}" ]] || die "$var is required and empty"; done
}

# require_address <VAR> : an EIP-55 checksummed, non-zero address (rule R24).
require_address() {
  python3 -I "$PY_DIR/ethcodec.py" is-checksum "${!1:-}" ||
    die "$1='${!1:-}' is not an EIP-55 checksummed, non-zero address"
}

# json_get <dotted.path> : reads JSON on stdin; numbers index lists. Fails when the path is missing.
json_get() {
  python3 -I -c '
import json, sys
v = json.load(sys.stdin)
for p in sys.argv[1].split("."):
    v = v[int(p)] if isinstance(v, list) else v[p]
print(v if isinstance(v, str) else json.dumps(v))
' "$1"
}

# rpc <url> <method> [params json] : prints the JSON-RPC result (strings bare, others as JSON).
# Fails on no answer or a JSON-RPC error, and prints the error message to stderr.
rpc() {
  local reply
  reply="$(curl -sf -m "$HTTP_TIMEOUT_SECONDS" -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":${3:-[]}}" "$1")" || return 1
  python3 -I -c '
import json, sys
r = json.loads(sys.argv[1])
if "error" in r:
    print(r["error"].get("message", r["error"]), file=sys.stderr)
    sys.exit(1)
v = r.get("result")
print(v if isinstance(v, str) else json.dumps(v))
' "$reply"
}

# is_host_ipv4 <address> : one plain IPv4 host address that can be another machine.
is_host_ipv4() {
  python3 -I -c '
import ipaddress, sys
a = ipaddress.IPv4Address(sys.argv[1])
sys.exit(a.is_loopback or a.is_unspecified or a.is_multicast or a.is_link_local or a == ipaddress.IPv4Address("255.255.255.255"))' "$1" 2> /dev/null
}

dec_to_hex() { python3 -I -c 'import sys; print(hex(int(sys.argv[1])))' "$1"; } # wei overflows printf
hex_to_dec() { python3 -I -c 'import sys; print(int(sys.argv[1], 16))' "$1"; }

# wait_until <timeout s> <poll s> <what> <command...> : polls until the command succeeds.
wait_until() {
  local timeout="$1" poll="$2" what="$3" deadline
  shift 3
  deadline=$((SECONDS + timeout))
  until "$@"; do
    ((SECONDS < deadline)) || { log "timed out after ${timeout}s waiting for $what"; return 1; }
    sleep "$poll"
  done
}

# ---- rehearsal stack -------------------------------------------------------------------------

r_url() { printf 'http://127.0.0.1:%s' "$1"; }
# Under --dry-run the user may not exist yet: print its name instead of failing.
r_uid() { id -u "$REHEARSAL_USER" 2> /dev/null || { ((DRY_RUN)) && echo "$REHEARSAL_USER"; }; }
r_gid() { id -g "$REHEARSAL_USER" 2> /dev/null || { ((DRY_RUN)) && echo "$REHEARSAL_USER"; }; }

# r_container <name suffix> <image> [docker run args...] -- <container args...>
# Host network, so the rehearsal user's loopback-only firewall rule applies to every packet.
r_container() {
  local name="$R_CONTAINER_PREFIX$1" image="$2" docker_args=()
  shift 2
  while [[ $# -gt 0 && "$1" != -- ]]; do docker_args+=("$1"); shift; done
  shift
  run docker run -d --name "$name" --user "$(r_uid):$(r_gid)" --network host --restart no \
    --log-opt max-size=50m --log-opt max-file=5 "${docker_args[@]}" "$image" "$@" > /dev/null
}

# r_remove_stopped <name suffix> : makes way for a new container of that name.
r_remove_stopped() { ((DRY_RUN)) || docker rm "$R_CONTAINER_PREFIX$1" > /dev/null 2>&1 || true; }

r_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$R_CONTAINER_PREFIX$1" 2> /dev/null)" == true ]]; }

# Fees of every throwaway-key transaction. The max fee is explicit: on a chain with a near-zero
# base fee (1912 and its copy) cast's own estimate falls below the tip and cast refuses to send.
readonly CAST_FEES=(--gas-price 3gwei --priority-gas-price 2gwei)

# cast_run <cast args...> : pinned Foundry on the host network, rehearsal secrets read-only.
cast_run() {
  docker run --rm --user 0 --network host --entrypoint cast \
    -v "$REHEARSAL_SECRETS_DIR:/secrets:ro" "$FOUNDRY_IMAGE" "$@"
}

# cast_send <cast send args...> : prints cast's output. cast 1.10 writes its --json errors to
# stdout, so a caller capturing the output would otherwise fail without a message.
cast_send() {
  local out
  out="$(cast_run send "${CAST_FEES[@]}" "$@")" || die "cast send failed: $out"
  printf '%s\n' "$out"
}

# geth_attach <container> <javascript> : over IPC. The geth console makes a directory under HOME, and
# the rehearsal uid's HOME in the image is /, which it cannot write.
geth_attach() { docker exec -e HOME=/tmp "$1" geth attach --exec "$2" /data/geth.ipc; }

# made_for_genesis <marker file> : the marker holds the sha256 of the genesis.json rendered now, so
# its datadir has the current fork times.
chain_genesis_sha() { sha256sum < "$REHEARSAL_DIR/chain-config/genesis.json" | cut -d' ' -f1; }
made_for_genesis() { [[ -s "$1" && "$(cat "$1")" == "$(chain_genesis_sha)" ]]; }

# Exists while the G12 window is open (g12-window.sh): one outside machine may reach bn-b.
readonly G12_MARKER="$REHEARSAL_DIR/state/g12.open"

throwaway_address() {
  local file="$REHEARSAL_SECRETS_DIR/throwaway-address.txt"
  if ((DRY_RUN)) && [[ ! -s "$file" ]]; then echo "<throwaway address>"; else cat "$file"; fi
}

# require_rehearsal_host : the rehearsal-only refusal (plan section 5). Refuses unless this host is
# srv-c by label, host name and machine id; when a bootnode runs here; when a rehearsal container
# is configured with a bootnode, a static peer or a boot node off loopback; when a rehearsal
# execution node has a peer (the two PoS nodes: one off loopback); and when a rehearsal beacon node has a peer other than the other
# rehearsal beacon node on loopback.
require_rehearsal_host() {
  require_rehearsal_identity
  [[ ! -e "$G12_MARKER" ]] || die "the G12 window is open: run g12-window.sh close first"
  ! pgrep -x bootnode > /dev/null || die "a bootnode process runs on this host"
  local found
  found="$(find "$REHEARSAL_DIR" \( -name static-nodes.json -o -name trusted-nodes.json \) \
    -print -quit 2> /dev/null || true)"
  [[ -z "$found" ]] || die "rehearsal datadir holds a peer list: $found"
  check_rehearsal_containers
}

# require_rehearsal_identity : srv-c by label, host name and machine id.
require_rehearsal_identity() {
  [[ "$SERVER_LABEL" == "$REHEARSAL_LABEL" ]] ||
    die "rehearsal scripts run on $REHEARSAL_LABEL only; this host is labelled '$SERVER_LABEL'"
  [[ "$(hostname -s)" == "$HOST_NAME" ]] ||
    die "host name '$(hostname -s)' is not $REHEARSAL_LABEL's ('$HOST_NAME' in host.env)"
  [[ "$(cat "$MACHINE_ID_FILE" 2> /dev/null)" == "$HOST_MACHINE_ID" ]] ||
    die "machine id differs from $REHEARSAL_LABEL's (HOST_MACHINE_ID in host.env)"
}

check_rehearsal_containers() {
  local name args
  while read -r name; do
    [[ -n "$name" ]] || continue
    args="$(docker inspect -f '{{join .Args " "}}' "$name")"
    check_peer_flags "$name" "$args"
  done < <(docker ps --format '{{.Names}}' --filter "name=^$R_CONTAINER_PREFIX")
  check_no_peers el110 "$R_EL110_HTTP_PORT"
  check_no_peers ro "$R_RO_HTTP_PORT"
  check_loopback_peers el117 "$R_EL117_HTTP_PORT"
  check_loopback_peers el117-b "$R_EL117B_HTTP_PORT"
  check_bn_peers
}

# check_peer_flags <container> <args> : execution nodes get no peer flags at all. A beacon node may
# name only the other rehearsal beacon node: a boot node multiaddr on 127.0.0.1 (no ENR, which could
# carry any address) and trusted peer ids.
check_peer_flags() {
  local name="$1" args="$2" addrs addr
  [[ ! "$args" =~ --(bootnodes|staticpeers|libp2p-addresses) ]] ||
    die "container $name is configured with a bootnode or static peer"
  [[ "$args" =~ --boot-nodes[=\ ]([^ ]+) ]] || return 0
  IFS=, read -ra addrs <<< "${BASH_REMATCH[1]}"
  for addr in "${addrs[@]}"; do
    [[ "$addr" =~ ^/ip4/127\.0\.0\.1/(tcp|udp)/[0-9]+(/quic-v1)?/p2p/[1-9A-HJ-NP-Za-km-z]+$ ]] ||
      die "container $name has a boot node that is not a loopback multiaddr: $addr"
  done
}

# The rehearsal beacon nodes: container suffix and HTTP port.
rehearsal_bns() { printf '%s %s\n' bn "$R_BN_HTTP_PORT" bn-b "$R_BN2_HTTP_PORT"; }

# check_bn_peers [test machine IPv4] : a running rehearsal beacon node may peer only with another
# running rehearsal beacon node, over loopback (maintainer rule: no peer outside srv-c). Only
# g12-window.sh passes an address, while its window is open: one peer from there (gate G12).
check_bn_peers() {
  local name port id ids="" peers test_machine="${1:-}"
  while read -r name port; do
    r_running "$name" || continue
    id="$(bn_get "$(r_url "$port")" /eth/v1/node/identity | json_get data.peer_id)" ||
      die "rehearsal beacon node $name does not answer its identity"
    ids+="$id "
  done < <(rehearsal_bns)
  while read -r name port; do
    r_running "$name" || continue
    peers="$(bn_get "$(r_url "$port")" '/eth/v1/node/peers?state=connected')" ||
      die "rehearsal beacon node $name does not answer its peer list"
    python3 -I -c '
import json, sys
allowed = set(sys.argv[1].split())
bad = [(p["peer_id"], str(p.get("last_seen_p2p_address"))) for p in json.load(sys.stdin)["data"]]
bad = [(i, a) for i, a in bad if i not in allowed or not a.startswith("/ip4/127.0.0.1/")]
if sys.argv[2]:
    outside = [(i, a) for i, a in bad if a.startswith("/ip4/" + sys.argv[2] + "/")]
    # One machine only: the address may be a gateway that others share.
    bad = [p for p in bad if p not in outside[:1]]
for i, a in bad:
    print("peer " + i + " at " + a, file=sys.stderr)
sys.exit(1 if bad else 0)' "$ids" "$test_machine" <<< "$peers" ||
      die "rehearsal beacon node $name has a peer that is not a rehearsal beacon node on loopback"
  done < <(rehearsal_bns)
}

# check_no_peers <container suffix> <http port> : only when that node runs.
check_no_peers() {
  r_running "$1" || return 0
  local count
  count="$(rpc "$(r_url "$2")" net_peerCount)" || die "rehearsal node $1 does not answer net_peerCount"
  [[ "$count" == 0x0 ]] || die "rehearsal node $1 has $((count)) peer(s): it must never peer on 1912"
}

# check_loopback_peers <container suffix> <http port> : the two PoS geth nodes may peer with each other
# (host/pos-peers.sh), so every peer must be on 127.0.0.1.
check_loopback_peers() {
  local addresses address
  r_running "$1" || return 0
  [[ "$(rpc "$(r_url "$2")" net_peerCount)" != 0x0 ]] || return 0
  addresses="$(geth_attach "$R_CONTAINER_PREFIX$1" 'admin.peers.map(function(p){return p.network.remoteAddress}).join(" ")' | tr -d '"')" ||
    die "rehearsal node $1 does not list its peers"
  [[ -n "$addresses" ]] || die "rehearsal node $1 has a peer that it does not name"
  for address in $addresses; do
    [[ "$address" == 127.0.0.1:* ]] || die "rehearsal node $1 has a peer at $address: it must never peer on 1912"
  done
}

# ---- deposit contract (plan 4.5) ---------------------------------------------------------------

# Fixed for every deposit(). An estimate does not see the deposits mined before it, and the cost
# depends on their number: 23 of 63 ran out of gas in Rehearsal 1. The highest use was 84,702.
readonly DEPOSIT_GAS_LIMIT=200000
readonly SEL_GET_DEPOSIT_COUNT=0x621fd130
readonly SEL_GET_DEPOSIT_ROOT=0xc5f2892f
readonly DEPOSIT_CONTRACT_FILE="$MAINNET_DIR/contracts/deposit-contract.json"
readonly SYSTEM_CONTRACTS_FILE="$MAINNET_DIR/contracts/system-contracts.json"

# pinned <file> <dotted.path> : a value from a pinned contracts/*.json file.
pinned() { json_get "$2" < "$1"; }

# deposit_count <rpc url> <contract> <block tag> / deposit_root <...> : the contract's own view.
deposit_count() {
  local result
  result="$(rpc "$1" eth_call "[{\"to\":\"$2\",\"data\":\"$SEL_GET_DEPOSIT_COUNT\"},\"$3\"]")" &&
    python3 -I "$PY_DIR/deposits.py" count "$result"
}
deposit_root() { rpc "$1" eth_call "[{\"to\":\"$2\",\"data\":\"$SEL_GET_DEPOSIT_ROOT\"},\"$3\"]"; }

# code_keccak <rpc url> <address> <block tag>
code_keccak() {
  local code
  code="$(rpc "$1" eth_getCode "[\"$2\",\"$3\"]")" && python3 -I "$PY_DIR/ethcodec.py" keccak "$code"
}

# to_block_tag <decimal block | latest> : the JSON-RPC block parameter.
to_block_tag() { [[ "$1" == latest ]] && echo latest || printf '0x%x' "$1"; }

# ---- production paths and fork versions (plan 4.4, 4.6) ---------------------------------------

# Production keys never go where the rehearsal ever wrote (rule R23).
readonly MAINNET_SECRETS_DIR=/var/lib/cointmu-mainnet-secrets
readonly MAINNET_STATE_DIR=/var/lib/cointmu-mainnet
readonly MAINNET_LOG_DIR=/var/log/cointmu-mainnet
# Written by `gateway.sh pos --relaunch`: users' transactions reach the PoS chain, so no rollback any more.
readonly RELAUNCH_MARKER="$MAINNET_STATE_DIR/relaunched"
readonly DEVNET_CONFIG_TEMPLATE="$MAINNET_DIR/../devnet/chain-config/config.yaml"
readonly FORK_NAMES=(GENESIS ALTAIR BELLATRIX CAPELLA DENEB ELECTRA FULU)

# fork_version_values <rehearsal|production> : prints KEY=VALUE for config.yaml. Refuses an empty
# or malformed version: production keys wait until GENESIS_FORK_VERSION is fixed (rule R19).
fork_version_values() {
  local prefix="" name var
  [[ "$1" == rehearsal ]] && prefix=R_
  for name in "${FORK_NAMES[@]}"; do
    var="${prefix}${name}_FORK_VERSION"
    [[ "${!var:-}" =~ ^0x[0-9a-fA-F]{8}$ ]] || die "$var is not set in config/fork-schedule.env (rule R19)"
    echo "${name}_FORK_VERSION=${!var}"
  done
}

# write_testnet_dir <dir> <rehearsal|production> [KEY=VALUE...] : a Lighthouse testnet dir whose
# config.yaml is the devnet generator's with the 1912 values. Without extra values it carries only
# what key creation needs (fork versions, deposit chain); render-chain-config.sh adds the rest.
write_testnet_dir() {
  local dir="$1" kind="$2" values
  shift 2
  values="$(fork_version_values "$kind")" || exit 1
  install -d -m 755 "$dir"
  # shellcheck disable=SC2046 # one KEY=VALUE word per line by construction
  python3 -I "$PY_DIR/chain_config.py" config-yaml --template "$DEVNET_CONFIG_TEMPLATE" --out "$dir/config.yaml" \
    CONFIG_NAME="$CONFIG_NAME" DEPOSIT_CHAIN_ID=1912 DEPOSIT_NETWORK_ID=1912 $values "$@"
  # Lighthouse v8.3.3 refuses a testnet dir without deposit_contract_block.txt.
  local file
  for file in deploy_block.txt deposit_contract_block.txt; do
    [[ -s "$dir/$file" ]] || echo 0 > "$dir/$file"
  done
}

readonly LOG_CHUNK_BLOCKS=5000

# fetch_deposit_logs <rpc url> <contract> <from block> <to block> <out json> : every DepositEvent
# log of the contract in the range, as one JSON list, fetched in chunks.
fetch_deposit_logs() {
  local url="$1" contract="$2" from="$3" to="$4" out="$5" topic chunk_end part
  topic="$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import deposits; print(deposits.DEPOSIT_EVENT_TOPIC)' "$PY_DIR")"
  echo '[]' > "$out"
  while ((from <= to)); do
    chunk_end=$((from + LOG_CHUNK_BLOCKS - 1))
    ((chunk_end <= to)) || chunk_end=$to
    part="$(rpc "$url" eth_getLogs "[{\"address\":\"$contract\",\"fromBlock\":\"$(to_block_tag "$from")\",\"toBlock\":\"$(to_block_tag "$chunk_end")\",\"topics\":[\"$topic\"]}]")" ||
      { log "eth_getLogs failed for blocks $from-$chunk_end"; return 1; }
    python3 -I -c 'import json, sys; a = json.load(open(sys.argv[1])); a += json.loads(sys.argv[2]); json.dump(a, open(sys.argv[1], "w"))' "$out" "$part"
    from=$((chunk_end + 1))
  done
}

# pin <key> : a value render-chain-config.sh wrote to pins.txt: the rehearsal's, or PINS_FILE.
pin() {
  local value file="${PINS_FILE:-$REHEARSAL_DIR/chain-config/pins.txt}"
  value="$(sed -n "s/^$1=//p" "$file")"
  [[ -n "$value" ]] || die "no $1 in $file: render the chain config again"
  echo "$value"
}

# ---- beacon node reads (plan 4.6.1, 4.9) -------------------------------------------------------

# bn_get <beacon url> <path> : the JSON of a beacon API GET.
bn_get() { curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$1$2"; }
head_epoch() { echo $(($(bn_get "$1" /eth/v1/node/syncing | json_get data.head_slot) / SLOTS_PER_EPOCH)); }
finalized_epoch() { bn_get "$1" /eth/v1/beacon/states/head/finality_checkpoints | json_get data.finalized.epoch; }

# live_count <beacon url> <epoch> <index>... : how many of the indices were live in that epoch.
live_count() {
  local url="$1" epoch="$2" body
  shift 2
  body="[$(printf '"%s",' "$@" | sed 's/,$//')]"
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" -X POST -H 'Content-Type: application/json' --data "$body" \
    "$url/eth/v1/validator/liveness/$epoch" |
    python3 -I -c 'import json, sys; print(sum(1 for v in json.load(sys.stdin)["data"] if v["is_live"]))'
}

# wait_for_epoch <beacon url> <epoch> : until the head is in that epoch or later.
wait_for_epoch() {
  local seconds_per_epoch=$((SLOT_DURATION_MS / 1000 * SLOTS_PER_EPOCH))
  until (($(head_epoch "$1") >= $2)); do sleep $((seconds_per_epoch / 4)); done
}
