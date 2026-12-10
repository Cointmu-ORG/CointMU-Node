#!/usr/bin/env bash
# Derives the validator keystores from mnemonic.txt (EIP-2334 paths) into the two VC key dirs.
#   vc          indices 0-57 and 60-63 (62 keys)
#   vc-offline  indices 58-59           (2 keys, stopped by offline.sh)
# Idempotent: a key dir that already holds its keys is left alone.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly VC_EXPECTED=62
readonly OFFLINE_EXPECTED=2

count_keys() {
  [[ -d "$1/validators" ]] || { echo 0; return; }
  find "$1/validators" -mindepth 1 -maxdepth 1 -type d -name '0x*' | wc -l
}

# recover <key dir> <first index> <count>
recover() {
  local dir="$1" first="$2" count="$3"
  install -d -m 700 "$dir/validators" "$dir/secrets"
  docker run --rm --network none \
    -v "$GENESIS_VOLUME:/genesis:ro" \
    -v "$SECRETS_DIR/mnemonic.txt:/mnemonic.txt:ro" \
    -v "$dir:/keys" \
    "$LIGHTHOUSE_IMAGE" lighthouse account validator recover \
    --testnet-dir /genesis/metadata --mnemonic-path /mnemonic.txt --stdin-inputs \
    --first-index "$first" --count "$count" \
    --validator-dir /keys/validators --secrets-dir /keys/secrets > /dev/null
}

fill() {
  local dir="$1" expected="$2"; shift 2
  local have
  have="$(count_keys "$dir")"
  if [[ "$have" -eq "$expected" ]]; then
    log "keep $expected keys in $dir"
    return
  fi
  [[ "$have" -eq 0 ]] || die "$dir holds $have keys, expected 0 or $expected; fix by hand"
  while [[ $# -gt 0 ]]; do
    recover "$dir" "$1" "$2"
    shift 2
  done
  have="$(count_keys "$dir")"
  [[ "$have" -eq "$expected" ]] || die "$dir got $have keys, expected $expected"
  log "created $expected keys in $dir"
}

fill "$KEYS_VC_DIR" "$VC_EXPECTED" 0 58 60 4
fill "$KEYS_OFFLINE_DIR" "$OFFLINE_EXPECTED" 58 2

# The two VCs must never share a key (that would be slashable).
dupes="$(comm -12 \
  <(find "$KEYS_VC_DIR/validators" -mindepth 1 -maxdepth 1 -name '0x*' -printf '%f\n' | sort) \
  <(find "$KEYS_OFFLINE_DIR/validators" -mindepth 1 -maxdepth 1 -name '0x*' -printf '%f\n' | sort))"
[[ -z "$dupes" ]] || die "keys present in both vc and vc-offline: $dupes"

# A key moved to nimbus (move-validators.sh) must be disabled in the vc: never enabled in both.
if [[ -d "$KEYS_NIMBUS_DIR/validators" ]]; then
  for dir in "$KEYS_NIMBUS_DIR"/validators/0x*; do
    [[ -d "$dir" ]] || continue
    pk="$(basename "$dir")"
    # Not a pipe: under pipefail, grep -q closing early can SIGPIPE the first grep and hide a match.
    ! grep -qx -- "- enabled: true" < <(grep -B1 -x -- "  voting_public_key: $pk" \
      "$KEYS_VC_DIR/validators/validator_definitions.yml") || die "$pk is enabled in both the vc and nimbus"
  done
fi

chmod -R go-rwx "$SECRETS_DIR/keys"
