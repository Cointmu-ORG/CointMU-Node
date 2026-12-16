#!/bin/sh
# Nimbus beacon node with in-process validators (O5). Doppelganger detection stays on (N10): on a
# hit Nimbus exits 129, and the service has restart "no" so nothing starts it again.
set -eu
# Checkpoint sync from the Lighthouse beacon when prep.sh found a finalized root (used only on an
# empty database). Without one (a fresh genesis), Nimbus syncs from genesis over its direct peer.
root="$(cat /data/trusted-root)"
if [ -n "$root" ]; then
  set -- --external-beacon-api-url=http://beacon:5052 --trusted-block-root="$root"
fi
# A fixed network key (SECRETS_DIR/nimbus-net) keeps the peer ID and the ENR (BOOTNODE_ENR) across
# restarts; the default "random" made a new one on every start. Nimbus writes the keystore (0600)
# on its first start. A non-interactive start can only lock it with Nimbus's built-in, publicly
# known password, so the root-only secrets dir is what protects it.
exec /home/user/nimbus_beacon_node "$@" \
  --network=/genesis/metadata \
  --data-dir=/data/beacon \
  --el=http://geth-nimbus:8551 \
  --jwt-secret=/secrets/jwt.hex \
  --non-interactive \
  --netkey-file=/netkey/network_key.json --insecure-netkey-password \
  --nat="extip:$HOST_IP" \
  --tcp-port="$NIMBUS_P2P_PORT" \
  --udp-port="$NIMBUS_P2P_PORT" \
  --max-peers="$NIMBUS_MAX_PEERS" \
  --direct-peer="$(cat /data/direct-peer)" \
  --rest --rest-address=0.0.0.0 --rest-port=5052 \
  --keymanager --keymanager-address=0.0.0.0 --keymanager-port=5053 \
  --keymanager-token-file=/secrets/keymanager-token \
  --validators-dir=/keys/validators --secrets-dir=/keys/secrets \
  --suggested-fee-recipient="$(cat /genesis/metadata/withdrawal_address.txt)"
