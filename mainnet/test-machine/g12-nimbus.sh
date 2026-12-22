#!/usr/bin/env bash
# Gate G12 on the test machine (a maintainer's laptop, no root, no host.env): a keyless Nimbus, the
# release the CointMU App pins, starts from the rehearsal's finalized checkpoint and must reach and
# follow the head through bn-b's ENR alone. Flags as in the app's nimbusArgs.ts, without keymanager
# and with --no-el: execution blocks are gate G9's.
#   1. on srv-c:   g12-window.sh open
#   2. here:       scp <srv-c>:/var/tmp/cmu-r1-g12.tgz .
#                  ssh -N -L 15053:127.0.0.1:15053 <srv-c>     (keep it open: bn-b's beacon API)
#   3. here:       g12-nimbus.sh --nimbus <nimbus_beacon_node> --bundle cmu-r1-g12.tgz
#   4. on srv-c:   g12-window.sh close
# Exit 0 only on PASS. Nimbus stops and its data dir is deleted at the end; the log is kept.
set -euo pipefail
# shellcheck source=../config/images.env
source "$(dirname "$0")/../config/images.env"

readonly API_PORT=15053 P2P_PORT=19102 REST_PORT=15152
readonly SLOTS_PER_EPOCH=32 HEAD_SLACK_SLOTS=2 POLL_SECONDS=6 HTTP_TIMEOUT_SECONDS=20
readonly SYNC_TIMEOUT_SECONDS=1800
readonly USAGE="usage: $0 --nimbus <nimbus_beacon_node> --bundle <cmu-r1-g12.tgz> [--api <beacon API url>]"
# After the head is reached it must still move by this much, over gossip.
readonly FOLLOW_SLOTS=$SLOTS_PER_EPOCH

log() { printf '%s [g12-nimbus] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

nimbus="" bundle="" api="http://127.0.0.1:$API_PORT"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --nimbus) nimbus="${2:?}"; shift 2 ;;
    --bundle) bundle="${2:?}"; shift 2 ;;
    --api) api="${2:?}"; shift 2 ;;
    *) die "$USAGE" ;;
  esac
done
[[ -x "$nimbus" && -s "$bundle" ]] || die "$USAGE"
[[ "$(sha256sum < "$nimbus" | cut -d' ' -f1)" == "$NIMBUS_SHA256" ]] || die "$nimbus is not the pinned Nimbus $NIMBUS_VERSION (sha256)"
rest="http://127.0.0.1:$REST_PORT"

# get <base url> <path> <dotted key> : one value of a beacon API reply.
get() {
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$1$2" | python3 -I -c '
import json, sys
v = json.load(sys.stdin)
for p in sys.argv[1].split("."):
    v = v[p]
print(json.dumps(v) if isinstance(v, bool) else v)' "$3"
}

enr="$(get "$api" /eth/v1/node/identity data.enr)" || die "no beacon API at $api: is the SSH tunnel open?"
bn_id="$(get "$api" /eth/v1/node/identity data.peer_id)"
root="$(get "$api" /eth/v1/beacon/states/head/finality_checkpoints data.finalized.root)"
epoch="$(get "$api" /eth/v1/beacon/states/head/finality_checkpoints data.finalized.epoch)"
[[ "$root" =~ ^0x[0-9a-f]{64}$ && ! "$root" =~ ^0x0+$ ]] || die "the rehearsal has no finalized checkpoint yet ($root)"

work="$(mktemp -d)"
nimbus_log="$PWD/g12-nimbus-$(date -u +%Y%m%dT%H%M%SZ).log"
pid=""
cleanup() {
  [[ -z "$pid" ]] || { kill -INT "$pid" 2> /dev/null && wait "$pid" 2> /dev/null; } || true
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/network" "$work/data"
chmod 700 "$work/data"
tar -xzf "$bundle" -C "$work/network" --no-same-owner config.yaml genesis.ssz deploy_block.txt deposit_contract_block.txt

log "checkpoint: finalized epoch $epoch, root $root"
"$nimbus" --network="$work/network" --data-dir="$work/data" --no-el --non-interactive \
  --tcp-port="$P2P_PORT" --udp-port="$P2P_PORT" --nat=none \
  --rest --rest-address=127.0.0.1 --rest-port="$REST_PORT" --bootstrap-node="$enr" \
  --external-beacon-api-url="$api" --trusted-block-root="$root" > "$nimbus_log" 2>&1 &
pid=$!
log "Nimbus runs (pid $pid), log $nimbus_log"

head_of() { get "$1" /eth/v1/node/syncing data.head_slot 2> /dev/null; }

# only_bn_b : at least one peer, and no peer but bn-b.
only_bn_b() {
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$rest/eth/v1/node/peers?state=connected" | python3 -I -c '
import json, sys
ids = [p["peer_id"] for p in json.load(sys.stdin)["data"]]
sys.exit(0 if ids and set(ids) == {sys.argv[1]} else 1)' "$bn_id"
}

at_head() {
  local mine theirs
  mine="$(head_of "$rest")" && theirs="$(head_of "$api")" || return 1
  log "head $mine, rehearsal $theirs"
  ((theirs - mine <= HEAD_SLACK_SLOTS)) && [[ "$(get "$rest" /eth/v1/node/syncing data.is_syncing)" == false ]] && only_bn_b
}

deadline=$((SECONDS + SYNC_TIMEOUT_SECONDS))
until_true() {
  until "$@"; do
    kill -0 "$pid" 2> /dev/null || die "Nimbus exited: $(tail -n 3 "$nimbus_log")"
    ((SECONDS < deadline)) || die "G12 FAIL: not reached in ${SYNC_TIMEOUT_SECONDS}s: $* (log $nimbus_log)"
    sleep "$POLL_SECONDS"
  done
}

until_true at_head
synced_at="$(head_of "$rest")"
log "at the head (slot $synced_at) after ${SECONDS}s; now following for $FOLLOW_SLOTS slots"
followed() { (($(head_of "$rest" || echo 0) >= synced_at + FOLLOW_SLOTS)) && at_head; }
until_true followed
same_block() { [[ "$(get "$rest" "/eth/v1/beacon/headers/finalized" data.root)" == "$(get "$api" "/eth/v1/beacon/headers/finalized" data.root)" ]]; }
until_true same_block
log "G12 PASS: from epoch $epoch to slot $(head_of "$rest"), only peer bn-b, same finalized block, ${SECONDS}s"
