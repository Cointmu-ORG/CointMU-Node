#!/bin/sh
# One-shot before nimbus (busybox, root): hands the data dir to NIMBUS_UID and writes the
# Lighthouse direct-peer address and a finalized block root (used only on an empty database).
set -eu
api=http://beacon:5052
peer_id="$(wget -qO- "$api/eth/v1/node/identity" | sed -n 's/.*"peer_id":"\([^"]*\)".*/\1/p')"
# data.root is the only "root" key: the header's fields are parent_root, state_root, body_root.
root="$(wget -qO- "$api/eth/v1/beacon/headers/finalized" | sed -n 's/.*"root":"\(0x[0-9a-f]\{64\}\)".*/\1/p')"
if [ -z "$peer_id" ] || [ -z "$root" ]; then
  echo "nimbus-prep: Lighthouse identity or finalized root unavailable" >&2
  exit 1
fi
echo "/ip4/$LIGHTHOUSE_IP/tcp/9000/p2p/$peer_id" > /data/direct-peer
echo "$root" > /data/trusted-root
chown -R "$NIMBUS_UID:$NIMBUS_UID" /data
echo "nimbus-prep: peer $peer_id, trusted root $root"
