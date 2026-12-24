#!/usr/bin/env bash
# Keeps the other servers as trusted peers (migration plan 4.6). A beacon node dials its boot nodes
# only once, at its start, and --trusted-peers only protects a peer's score, so a pair does not find
# each other again after one of them restarts (Rehearsal 1). Lighthouse redials every 30 s what was
# given to add_peer, and geth what was given to admin.addPeer, but both forget it when they restart.
# The timer therefore repeats both every minute; repeating is harmless.
#   pos-peers.sh <instance>...
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"

[[ $# -gt 0 ]] || die "usage: $0 <instance>..."
require_root
fails=0

add_bn_peer() {
  local body
  body="$(python3 -I -c 'import json, sys; print(json.dumps({"enr": sys.argv[1]}))' "$1")"
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" -X POST -H 'Content-Type: application/json' --data "$body" "$pos_bn_url/lighthouse/add_peer" > /dev/null
}

# add_geth_peer <enode> : the enode was checked when its file was installed, so it cannot carry a quote.
add_geth_peer() { [[ "$(geth_attach "$pos_geth_name" "admin.addPeer(\"$1\")" 2> /dev/null)" == true ]]; }

for instance in "$@"; do
  pos_load "$instance"
  while read -r enr; do
    [[ -z "$enr" ]] || add_bn_peer "$enr" || { warn "$pos_bn_name did not take a peer (is it running?)"; fails=1; }
  done <<< "$(peer_field enr)"
  while read -r enode; do
    [[ -z "$enode" ]] || add_geth_peer "$enode" || { warn "$pos_geth_name did not take a peer (is it running?)"; fails=1; }
  done <<< "$(peer_field enode)"
done
exit "$fails"
