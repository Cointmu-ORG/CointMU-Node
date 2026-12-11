#!/usr/bin/env bash
# Prints the devnet geth's enode and the Nimbus ENR, both advertising HOST_IP, for outside full
# nodes (the CointMU App's BOOTNODE_ENODE and BOOTNODE_ENR). They name the host address: copy them
# only into the private devnet docs, the app's QA env file and the repository variables, never
# into a tracked file.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly NIMBUS_REST=http://172.30.19.253:5052

enode="$(docker exec "${COMPOSE_PROJECT_NAME}-geth-1" \
  geth attach --exec admin.nodeInfo.enode /data/geth.ipc | tr -d '"')"
# Nimbus REST is only on the engine network; the proxy container sits there and has wget.
enr="$(docker exec "${COMPOSE_PROJECT_NAME}-beacon-proxy-1" wget -qO- "$NIMBUS_REST/eth/v1/node/identity" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["data"]["enr"])')"

[[ "$enode" == enode://*"@$HOST_IP:$GETH_P2P_PORT"* ]] ||
  die "geth's enode does not advertise $HOST_IP:$GETH_P2P_PORT: $enode"
[[ "$enr" == enr:* ]] || die "Nimbus returned no ENR"

printf 'BOOTNODE_ENODE=%s\nBOOTNODE_ENR=%s\n' "$enode" "$enr"
