#!/usr/bin/env bash
# Prints the devnet geth's enode and the ENRs of Nimbus and the Lighthouse beacon, all advertising
# HOST_IP, for outside full nodes (the CointMU App's BOOTNODE_ENODE and BOOTNODE_ENR, a comma
# separated list). They name the host address: copy them only into the private devnet docs, the
# app's QA env file and the repository variables, never into a tracked file.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly NIMBUS_REST=http://172.30.19.253:5052
readonly LIGHTHOUSE_REST=http://beacon:5052

# $1: name, $2: REST base, $3: published P2P port. Prints the ENR after checking that its discovery
# address is HOST_IP and the published port. Both REST APIs are only on the engine network; the
# proxy container sits there and has wget.
beacon_enr() {
  local name="$1" rest="$2" port="$3"
  docker exec "${COMPOSE_PROJECT_NAME}-beacon-proxy-1" wget -qO- "$rest/eth/v1/node/identity" |
    python3 -c '
import json, sys
name, want = sys.argv[1], sys.argv[2]
data = json.load(sys.stdin)["data"]
found = data["discovery_addresses"]
if not any(a.startswith(want) for a in found):
    sys.exit(f"{name} ENR does not advertise {want}: {found}")
print(data["enr"])
' "$name" "/ip4/$HOST_IP/udp/$port/" || die "no valid ENR from $name"
}

enode="$(docker exec "${COMPOSE_PROJECT_NAME}-geth-1" \
  geth attach --exec admin.nodeInfo.enode /data/geth.ipc | tr -d '"')"
[[ "$enode" == enode://*"@$HOST_IP:$GETH_P2P_PORT"* ]] ||
  die "geth's enode does not advertise $HOST_IP:$GETH_P2P_PORT: $enode"
nimbus_enr="$(beacon_enr Nimbus "$NIMBUS_REST" "$NIMBUS_P2P_PORT")"
lighthouse_enr="$(beacon_enr Lighthouse "$LIGHTHOUSE_REST" "$LIGHTHOUSE_P2P_PORT")"

printf 'BOOTNODE_ENODE=%s\nBOOTNODE_ENR=%s,%s\n' "$enode" "$nimbus_enr" "$lighthouse_enr"
