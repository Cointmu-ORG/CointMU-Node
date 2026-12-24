#!/usr/bin/env bash
# Gate G3, for start.sh in both modes: the genesis that Lighthouse loaded. Source it after lib.sh.

readonly GENESIS_WAIT_SECONDS=1800
readonly GENESIS_POLL_SECONDS=6

bn_has_genesis() { bn_get "$1" /eth/v1/beacon/genesis > /dev/null 2>&1; }

# check_genesis_loaded <beacon url> <chain config dir> <freeze.json> : G3, as Lighthouse loaded it.
# Records genesis_validators_root in pins.txt, or compares it with the one recorded there.
check_genesis_loaded() {
  local bn_url="$1" cc="$2" freeze="$3" genesis state root pinned
  wait_until "$GENESIS_WAIT_SECONDS" "$GENESIS_POLL_SECONDS" "bn genesis API" bn_has_genesis "$bn_url"
  genesis="$(bn_get "$bn_url" /eth/v1/beacon/genesis)"
  [[ "$(json_get data.genesis_time <<< "$genesis")" == "$(sed -n 's/^genesis_time=//p' "$cc/pins.txt")" ]] || die "Lighthouse genesis time differs from pins.txt (G3)"
  state="$(mktemp)"
  curl -sf -m 120 "$bn_url/eth/v2/debug/beacon/states/genesis" > "$state" || die "cannot read the genesis state from Lighthouse"
  python3 -I -c '
import json, sys
s = json.load(open(sys.argv[1]))["data"]
f = json.load(open(sys.argv[2]))
checks = {
    "payload block_hash = hash(N)": s["latest_execution_payload_header"]["block_hash"] == f["hash"],
    "eth1_data.block_hash = hash(N)": s["eth1_data"]["block_hash"] == f["hash"],
    "eth1_data.deposit_root = contract": s["eth1_data"]["deposit_root"] == f["deposit_root"],
    "eth1_data.deposit_count = contract": int(s["eth1_data"]["deposit_count"]) == f["deposit_count"],
    "eth1_deposit_index = count": int(s["eth1_deposit_index"]) == f["deposit_count"],
    "validators = count": len(s["validators"]) == f["deposit_count"],
    "every balance 32 CMU": all(int(b) == 32_000_000_000 for b in s["balances"]),
}
bad = [k for k, ok in checks.items() if not ok]
print("G3 as Lighthouse loaded it: " + ("OK" if not bad else "FAILED: " + ", ".join(bad)))
sys.exit(1 if bad else 0)' "$state" "$freeze" >&2 || { rm -f "$state"; die "genesis.ssz check in Lighthouse failed (G3)"; }
  rm -f "$state"
  root="$(json_get data.genesis_validators_root <<< "$genesis")"
  pinned="$(sed -n 's/^genesis_validators_root=//p' "$cc/pins.txt")"
  [[ -n "$pinned" ]] || { echo "genesis_validators_root=$root" >> "$cc/pins.txt"; pinned="$root"; }
  [[ "$root" == "$pinned" ]] || die "Lighthouse's genesis_validators_root $root is not the pinned $pinned"
}
