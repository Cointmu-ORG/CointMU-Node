#!/usr/bin/env bash
# Moves validators from the Lighthouse vc to nimbus (doc 3.3 "move validator"). Each step must work
# before the next one runs:
#   1. stop vc   2. disable the keys in validator_definitions.yml (the files stay, so init-keys.sh
#   still counts 62)   3. export their EIP-3076 history   4. start vc   5. wait until the keys show
#   no liveness for the 2 full epochs after the stop (doppelganger detection is best-effort, so
#   this is the real guard)   6. stop nimbus, copy the keystores, import the history   7. start nimbus
# The vc is down for ~30 s. Rollback is by hand: stop nimbus, `slashingdb export`, import it with
# `lighthouse account validator slashing-protection import`, set enabled: true, start vc.
# Usage: move-validators.sh <validator index>...
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly DEFINITIONS="$KEYS_VC_DIR/validators/validator_definitions.yml"
readonly SLOTS_PER_EPOCH=32
readonly SECONDS_PER_SLOT=6
readonly QUIET_EPOCHS=2
readonly MAX_WAIT_EPOCHS=5
readonly POLL_SECONDS=12

[[ $# -gt 0 ]] || die "usage: $0 <validator index>..."
pubkeys=()
for index in "$@"; do pubkeys+=("$(pubkey_of "$index")"); done
for pk in "${pubkeys[@]}"; do
  grep -qx -- "- enabled: true" <(grep -B1 -x -- "  voting_public_key: $pk" "$DEFINITIONS") \
    || die "$pk is not enabled in the Lighthouse vc"
  [[ ! -e "$KEYS_NIMBUS_DIR/validators/$pk" ]] || die "$pk is already in keys/nimbus"
done
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
out="$SECRETS_DIR/moves/$stamp"
install -d -m 700 "$out"

# disable_in_vc <pubkey>: flips its own two-line entry only.
disable_in_vc() {
  python3 - "$DEFINITIONS" "$1" <<'PY'
import sys
path, pk = sys.argv[1], sys.argv[2]
text = open(path).read()
old = f"- enabled: true\n  voting_public_key: {pk}\n"
if text.count(old) != 1:
    sys.exit(f"expected one enabled entry for {pk}, found {text.count(old)}")
open(path, "w").write(text.replace(old, old.replace("enabled: true", "enabled: false")))
PY
}

head_epoch() {
  echo $(($(curl -sf -m 5 "$(beacon_url)/eth/v1/node/syncing" | json_get data.head_slot) / SLOTS_PER_EPOCH))
}

# live_indices <epoch> -> the given validator indices that were live in that epoch.
live_indices() {
  local body
  body="[$(printf '"%s",' "${indices[@]}" | sed 's/,$//')]"
  curl -sf -m 5 -X POST -H 'Content-Type: application/json' --data "$body" \
    "$(beacon_url)/eth/v1/validator/liveness/$1" | python3 -c '
import json, sys
print(" ".join(v["index"] for v in json.load(sys.stdin)["data"] if v["is_live"]))'
}

# Requires no liveness in each of the QUIET_EPOCHS epochs after <stop epoch>, checked as soon as
# that epoch is over (Lighthouse keeps only a short liveness history).
wait_until_quiet() {
  local stop_epoch="$1" epoch live deadline
  deadline=$((SECONDS + MAX_WAIT_EPOCHS * SLOTS_PER_EPOCH * SECONDS_PER_SLOT))
  for ((epoch = stop_epoch + 1; epoch <= stop_epoch + QUIET_EPOCHS; epoch++)); do
    until (($(head_epoch) > epoch)); do
      ((SECONDS < deadline)) || die "chain did not pass epoch $epoch in time; nimbus not started"
      sleep "$POLL_SECONDS"
    done
    live="$(live_indices "$epoch")"
    [[ -z "$live" ]] || die "validators $live were live in epoch $epoch after the vc stop; nimbus not started"
  done
  log "no liveness for ${indices[*]} in epochs $((stop_epoch + 1))-$((stop_epoch + QUIET_EPOCHS))"
}

indices=("$@")
log "stopping vc"
stop_epoch="$(head_epoch)"
dc stop vc > /dev/null
cp -p "$DEFINITIONS" "$out/validator_definitions.yml.before"
for pk in "${pubkeys[@]}"; do disable_in_vc "$pk"; done
docker run --rm --network none -v "$GENESIS_VOLUME:/genesis:ro" -v "$KEYS_VC_DIR:/keys" -v "$out:/out" \
  "$LIGHTHOUSE_IMAGE" lighthouse account validator --testnet-dir /genesis/metadata \
  --validator-dir /keys/validators slashing-protection export /out/interchange.json \
  --pubkeys "$(IFS=,; echo "${pubkeys[*]}")" > /dev/null
log "starting vc without $*"
dc up -d --no-deps vc > /dev/null 2>&1

wait_minutes=$(((QUIET_EPOCHS + 1) * SLOTS_PER_EPOCH * SECONDS_PER_SLOT / 60))
log "waiting for $QUIET_EPOCHS quiet epochs after epoch $stop_epoch (up to ~$wait_minutes min)"
wait_until_quiet "$stop_epoch"
log "stopping nimbus; importing keys and history"
dc stop nimbus > /dev/null
install_nimbus_keys "${pubkeys[@]}"
nimbus_slashingdb import "$out" interchange.json > /dev/null
dc up -d nimbus > /dev/null 2>&1
log "moved $* to nimbus; history in $out. Nimbus attests after ~2 epochs of doppelganger detection"
