#!/usr/bin/env bash
# Offline tests of the after-fork checks (scripts/lib-forks.sh, used by verify.sh --after-e) against
# a fake geth and beacon node: Cancun, Prague and Osaka at epochs 2, 3 and 4.
# Run: mainnet/test/test-forks.sh
set -euo pipefail
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

readonly GENESIS_TIME=1000
host_env
mkdir -p "$work/rehearsal/chain-config"
echo '{"block": 100}' > "$work/freeze.json"
printf 'genesis_time=%s\ne_epoch=2\nprague_epoch=3\nosaka_epoch=4\n' "$GENESIS_TIME" > "$work/rehearsal/chain-config/pins.txt"

# chain [KEY=VALUE...] : blocks 101.. from slot 1 on, slot 64 (first of Cancun's epoch) left empty.
chain() {
  python3 -I -c '
import json, sys
o = {"cancun": 2, "prague": 3, "osaka": 4, "head": 5, "cl_prague": 3, "max": 21, "p256": 1} | {
    k: int(v) for k, v in (a.split("=") for a in sys.argv[3:])}
genesis, epoch, blocks, number = int(sys.argv[2]), 192, {}, 100
for slot in range(1, o["head"] * 32 + 1):
    if slot == 64:
        continue
    number += 1
    b = {"number": hex(number), "timestamp": hex(genesis + slot * 6), "withdrawalsRoot": "0x1"}
    if slot >= o["cancun"] * 32:
        b |= {"blobGasUsed": "0x0", "parentBeaconBlockRoot": "0x1"}
    if slot >= o["prague"] * 32:
        b["requestsHash"] = "0x1"
    blocks[hex(number)] = b
versions = {"0x19120f04": 2, "0x19120f05": o["cl_prague"], "0x19120f06": 4}
json.dump({"block_number": hex(number), "blocks": blocks,
    "results": {"eth_config": {"current": {"activationTime": genesis + o["osaka"] * epoch, "blobSchedule": {"max": o["max"]},
                                           "precompiles": {"P256VERIFY": "0x100"} if o["p256"] else {}}}},
    "beacon": {
        "/eth/v1/node/syncing": {"data": {"head_slot": str(o["head"] * 32)}},
        "/eth/v1/config/fork_schedule": {"data": [{"current_version": v, "epoch": str(e)} for v, e in versions.items()]},
        "/eth/v1/beacon/states/head/fork": {"data": {"current_version": "0x19120f06", "epoch": "4"}}}}, open(sys.argv[1], "w"))' \
    "$work/scenario.json" "$GENESIS_TIME" "$@"
}
forks() {
  (
    set -e # as in verify.sh; expect() switches it off
    source "$mainnet/scripts/lib.sh"
    source "$mainnet/scripts/lib-forks.sh"
    # shellcheck disable=SC2034 # read by lib-forks.sh
    el_url="$url" bn_url="$url" freeze="$work/freeze.json" fails=0 oks=0
    ok() { echo "OK $*"; oks=$((oks + 1)); }
    fail() { echo "FAIL $*"; fails=$((fails + 1)); }
    check_forks
    echo "fails=$fails oks=$oks"
  )
}

chain; expect "each fork at its own epoch passes all six checks" 0 "^fails=0 oks=6$" forks
chain; expect "an empty first slot does not matter" 0 "Cancun at epoch 2: blobGasUsed starts with block 164" forks
chain prague=2; expect "Prague active one epoch early is found" 0 "FAIL Prague at epoch 3: requestsHash does not start" forks
chain prague=9; expect "Prague missing in geth is found" 0 "FAIL Prague at epoch 3" forks
chain cancun=3; expect "Cancun one epoch late is found" 0 "FAIL Cancun at epoch 2" forks
chain osaka=3; expect "Osaka at the wrong time is found" 0 "FAIL Osaka at epoch 4" forks
chain max=9; expect "a blob limit other than BPO2's is found" 0 "FAIL Osaka at epoch 4.*blob limit 9" forks
chain p256=0; expect "Osaka without its precompile is found" 0 "FAIL Osaka at epoch 4" forks
chain cl_prague=2; expect "a beacon schedule that differs is found" 0 "FAIL beacon fork schedule" forks
chain head=3; expect "too early is a failure, not a pass" 0 "FAIL head epoch 3 is before Osaka" forks
sed -i '/^osaka_epoch/d' "$work/rehearsal/chain-config/pins.txt"
chain; expect "a chain config of before the split is refused" 1 "no osaka_epoch" forks

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
