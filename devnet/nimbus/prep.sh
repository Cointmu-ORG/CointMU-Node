#!/bin/sh
# One-shot before nimbus (busybox, root): hands the data dir to NIMBUS_UID and writes the
# Lighthouse direct-peer address and a finalized block root (used only on an empty database).
set -eu
api=http://beacon:5052
peer_id="$(wget -qO- "$api/eth/v1/node/identity" | sed -n 's/.*"peer_id":"\([^"]*\)".*/\1/p')"
# data.root is the only "root" key: the header's fields are parent_root, state_root, body_root.
finalized="$(wget -qO- "$api/eth/v1/beacon/headers/finalized")"
root="$(echo "$finalized" | sed -n 's/.*"root":"\(0x[0-9a-f]\{64\}\)".*/\1/p')"
slot="$(echo "$finalized" | sed -n 's/.*"slot":"\([0-9]*\)".*/\1/p')"
if [ -z "$peer_id" ] || [ -z "$root" ] || [ -z "$slot" ]; then
  echo "nimbus-prep: Lighthouse identity or finalized root unavailable" >&2
  exit 1
fi
echo "/ip4/$LIGHTHOUSE_IP/tcp/$LIGHTHOUSE_P2P_PORT/p2p/$peer_id" > /data/direct-peer
# In the first sync committee period (256 epochs x 32 slots, about 13.6 h at 6 s slots) Nimbus's
# light client check refused every root offered (2026-12-16: the genesis root and the epoch 2
# finalized root both gave "process_light_client_update failed error=Invalid"). Then start.sh
# syncs from genesis instead, which on so young a chain is quick.
readonly FIRST_PERIOD_SLOTS=8192
if [ "$slot" -lt "$FIRST_PERIOD_SLOTS" ]; then root=""; fi
echo "$root" > /data/trusted-root
chown -R "$NIMBUS_UID:$NIMBUS_UID" /data
echo "nimbus-prep: peer $peer_id, trusted root $root"
