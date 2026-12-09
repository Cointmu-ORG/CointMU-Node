#!/usr/bin/env bash
# Doppelganger test, devnet only (Phase N). Starts validator keys on nimbus that the Lighthouse
# vc still runs. Nimbus must exit 129 before it signs anything (N10).
#   1. stop nimbus; export the keys' Lighthouse slashing history from a paused copy of the DB
#   2. copy the keystores to keys/nimbus, import the history into nimbus, start nimbus
#   3. watch: exit 129 = pass. Any signing log line or a run past MAX_WAIT_EPOCHS = stop at once
#   4. pass: compare nimbus's slashing DB with the import, then remove the keys and that DB
# Usage: doppelganger-test.sh <validator index>...
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly DOPPELGANGER_EXIT=129
readonly SLOTS_PER_EPOCH=32
readonly SECONDS_PER_SLOT=6
readonly MAX_WAIT_EPOCHS=4
readonly POLL_SECONDS=2
# Nimbus log lines for a signed duty. Nimbus holds only the test keys, so any match is a fail; the
# pattern is wide on purpose (a false match stops the test, a missed one could get a key slashed).
readonly SIGNED_RE='(attestation|block|aggregate|contribution|sync committee).*(sent|proposed|published)'
readonly NIMBUS_KEYS="$SECRETS_DIR/keys/nimbus"
readonly CONTAINER="${COMPOSE_PROJECT_NAME}-nimbus-1"

[[ $# -gt 0 ]] || die "usage: $0 <validator index>..."
work="$(mktemp -d "$SECRETS_DIR/doppelganger.XXXXXX")"

pubkey_of() {
  curl -sf -m 5 "$(beacon_url)/eth/v1/beacon/states/head/validators/$1" | json_get data.validator.pubkey
}

# Lighthouse holds an exclusive lock: freeze the vc for the copy, so db and journal match.
export_lighthouse_history() {
  local pubkeys="$1" vdir="$KEYS_VC_DIR/validators"
  docker pause "${COMPOSE_PROJECT_NAME}-vc-1" > /dev/null
  cp -p "$vdir/slashing_protection.sqlite" "$vdir/slashing_protection.sqlite-journal" "$work/" \
    || { docker unpause "${COMPOSE_PROJECT_NAME}-vc-1" > /dev/null; die "copy of the vc slashing DB failed"; }
  docker unpause "${COMPOSE_PROJECT_NAME}-vc-1" > /dev/null
  docker run --rm --network none -v "$GENESIS_VOLUME:/genesis:ro" -v "$work:/v" "$LIGHTHOUSE_IMAGE" \
    lighthouse account validator --testnet-dir /genesis/metadata --validator-dir /v \
    slashing-protection export /v/interchange.json --pubkeys "$pubkeys" > /dev/null
}

nimbus_run() {
  docker run --rm --network none --user "$NIMBUS_UID:$NIMBUS_UID" \
    -v "${COMPOSE_PROJECT_NAME}_nimbus-data:/data" -v "$NIMBUS_KEYS:/keys" -v "$work:/w" \
    "$NIMBUS_IMAGE" "$@" --data-dir=/data/beacon --validators-dir=/keys/validators
}

install_keys() {
  local pk
  for pk in "$@"; do
    install -d -m 700 -o "$NIMBUS_UID" -g "$NIMBUS_UID" "$NIMBUS_KEYS/validators/$pk"
    install -m 600 -o "$NIMBUS_UID" -g "$NIMBUS_UID" \
      "$KEYS_VC_DIR/validators/$pk/voting-keystore.json" "$NIMBUS_KEYS/validators/$pk/keystore.json"
    install -m 600 -o "$NIMBUS_UID" -g "$NIMBUS_UID" "$KEYS_VC_DIR/secrets/$pk" "$NIMBUS_KEYS/secrets/$pk"
  done
}

# Keystores and passwords only: nimbus's slashing DB in validators/ stays (it is the evidence).
remove_keys() {
  find "$NIMBUS_KEYS/validators" "$NIMBUS_KEYS/secrets" -mindepth 1 -maxdepth 1 -name '0x*' \
    -exec rm -rf {} +
}

stop_and_fail() {
  dc stop nimbus > /dev/null 2>&1 || true
  remove_keys
  die "FAIL: $1 (nimbus stopped, keys removed; slashing evidence kept in $work)"
}

# Watches nimbus until it exits. Stops it at the first signed duty.
watch_nimbus() {
  local since deadline line
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  deadline=$((SECONDS + MAX_WAIT_EPOCHS * SLOTS_PER_EPOCH * SECONDS_PER_SLOT))
  while [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" == true ]]; do
    line="$(docker logs --since "$since" "$CONTAINER" 2>&1 | grep -E -i -m1 "$SIGNED_RE" || true)"
    [[ -z "$line" ]] || stop_and_fail "nimbus signed a duty: $line"
    ((SECONDS < deadline)) || stop_and_fail "nimbus still running after $MAX_WAIT_EPOCHS epochs"
    sleep "$POLL_SECONDS"
  done
  docker logs --since "$since" "$CONTAINER" 2>&1 | grep -i -m3 doppelganger >&2 || true
}

# The nimbus DB may hold no attestation or block beyond the imported Lighthouse history.
assert_no_new_signatures() {
  nimbus_run slashingdb export /w/after.json > /dev/null
  python3 - "$work/interchange.json" "$work/after.json" <<'PY'
import json, sys
def marks(path):
    out = {}
    for v in json.load(open(path))["data"]:
        att = [int(a["target_epoch"]) for a in v["signed_attestations"]]
        blk = [int(b["slot"]) for b in v["signed_blocks"]]
        out[v["pubkey"]] = (max(att, default=-1), max(blk, default=-1))
    return out
before, after = marks(sys.argv[1]), marks(sys.argv[2])
newer = {k: (before.get(k), v) for k, v in after.items() if v > before.get(k, (-1, -1))}
if newer:
    sys.exit(f"nimbus slashing DB has newer entries than the import: {newer}")
print("nimbus slashing DB: nothing newer than the imported history")
PY
}

pubkeys=()
for index in "$@"; do pubkeys+=("$(pubkey_of "$index")"); done
joined="$(IFS=,; echo "${pubkeys[*]}")"
[[ -z "$(find "$NIMBUS_KEYS/validators" -mindepth 1 -maxdepth 1 -name '0x*')" ]] || die "keys/nimbus holds keys"

log "stopping nimbus; exporting Lighthouse history for $*"
dc stop nimbus > /dev/null
export_lighthouse_history "$joined"
chown -R "$NIMBUS_UID:$NIMBUS_UID" "$work"
install_keys "${pubkeys[@]}"
nimbus_run slashingdb import /w/interchange.json > /dev/null
log "starting nimbus with keys the Lighthouse vc still runs"
dc up -d nimbus > /dev/null 2>&1
watch_nimbus
code="$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER")"
[[ "$code" == "$DOPPELGANGER_EXIT" ]] || stop_and_fail "nimbus exited with $code, expected $DOPPELGANGER_EXIT"
assert_no_new_signatures || stop_and_fail "slashing DB check failed"
slashings="$(curl -sf -m 5 "$(beacon_url)/eth/v1/beacon/pool/attester_slashings" | json_get data)"
[[ "$slashings" == "[]" ]] || stop_and_fail "attester slashings in the pool: $slashings"
remove_keys
rm -f "$NIMBUS_KEYS/validators/slashing_protection.sqlite3"*
rm -rf "$work"
log "PASS: nimbus exited $DOPPELGANGER_EXIT before signing; keys removed. Start it again: dc up -d nimbus"
