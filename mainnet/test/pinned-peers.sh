#!/usr/bin/env bash
# Called by real-geth.sh in an empty network namespace: what the rollback's pin does in a real geth
# 1.10.26. Three nodes start from one frozen chain; "ours" and "same" get the same block N+1, "fork"
# mines its own. Usage: pinned-peers.sh <geth> <frozen datadir> <N> <work dir>. Prints one line per check.
set -euo pipefail
geth="$1" frozen="$2" n="$3" work="$4"
readonly NETWORK_ID="${NETWORK_ID:-1912}" TRIES=60
pids=()
trap 'kill -INT "${pids[@]}" 2> /dev/null || true; wait' EXIT

attach() { "$geth" attach --exec "$2" "$work/$1/geth.ipc" 2> /dev/null; }
# run <node> <port> [<flags>...]
run() {
  local node="$1" port="$2"
  shift 2
  "$geth" --datadir "$work/$node" --networkid "$NETWORK_ID" --syncmode full --nodiscover --netrestrict 127.0.0.1/32 --port "$port" \
    --authrpc.port $((port + 1000)) --fakepow --miner.threads 1 "$@" 2>> "$work/$node.log" &
  pids+=("$!")
  node_pid=$!
  until_is "$node answers" true "$node" 'eth.blockNumber >= 0'
}
stop() { kill -INT "$1"; wait "$1" || true; }
# until_is <what> <value> <node> <javascript>
until_is() {
  local i
  for ((i = 0; i < TRIES; i++)); do
    [[ "$(attach "$3" "$4")" != "$2" ]] || return 0
    sleep 0.5
  done
  echo "FAIL $1"; tail -5 "$work/$3.log"
  exit 1
}
mine_on() { # <node> <etherbase> : a few blocks after N
  run "$1" 31301 --mine --miner.etherbase "$2"
  until_is "$1 mines past N" true "$1" "eth.blockNumber >= $n + 3"
  stop "$node_pid"
}
# connect <node> <port> : "ours" dials it.
connect() { attach ours "admin.addPeer($(attach "$1" admin.nodeInfo.enode | sed "s/@.*/@127.0.0.1:$2\"/"))" > /dev/null; }

cp -R "$frozen" "$work/ours"; cp -R "$frozen" "$work/fork"
rm -f "$work"/{ours,fork}/geth/nodekey
mine_on ours 0x00000000000000000000000000000000000000a1
mine_on fork 0x00000000000000000000000000000000000000b1
cp -R "$work/ours" "$work/same"; rm -f "$work/same/geth/nodekey"

run same 31302
run fork 31303
run ours 31301
pin="$((n + 1))=$(attach ours "eth.getBlock($((n + 1))).hash" | tr -d '"')"
[[ "$(attach fork "eth.getBlock($n).hash")" == "$(attach ours "eth.getBlock($n).hash")" ]] || { echo "FAIL the fork does not share N"; exit 1; }
connect fork 31303
until_is "without the pin both stay connected" 1 ours net.peerCount
echo "without the pin the fork is a peer"
stop "$node_pid"

run ours 31301 --eth.requiredblocks "$pin"
connect same 31302
connect fork 31303
until_is "the pinned node drops the fork" true fork 'net.peerCount == 0'
until_is "and keeps the node with the same block" true ours "admin.peers.length == 1 && admin.peers[0].id == \"$(attach same admin.nodeInfo.id | tr -d '"')\""
grep -q "Required block mismatch" "$work/ours.log" || { echo "FAIL the log does not name the reason"; tail -5 "$work/ours.log"; exit 1; }
echo "with the pin only the node with the same block N+1 is a peer"
