#!/usr/bin/env bash
# Validator keys and their public deposit data (migration plan 4.6). Nothing secret leaves the
# server: the mnemonic and keystores stay in a root-only dir; only deposits-<set>.json (pubkey,
# 0x01 credentials to WITHDRAWAL_ADDRESS, 32 CMU, signature for the 1912 GENESIS_FORK_VERSION,
# roots) and its sha256 are written where they can be shared.
#
#   init-validator-keys.sh [--dry-run] --rehearsal
#       srv-c only: 63 throwaway keys as three sets a, b, c of 21 (one mnemonic each), withdrawal
#       to the throwaway key, rehearsal fork versions.
#   init-validator-keys.sh [--dry-run] --count 21
#       Production, on each validating server: one set, named after SERVER_LABEL. Refuses while
#       GENESIS_FORK_VERSION is missing (R19) or deposits.env is missing or invalid (R24); on srv-c
#       also until `rehearsal-wipe.sh --verify` passes (R23). Back up the mnemonic offline after.
# Idempotent: a complete set is kept; a partial one stops the script (fix by hand).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

mode="" count=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) mode=rehearsal; shift ;;
    --count) mode=production count="${2:?}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] --rehearsal | --count <n>" ;;
  esac
done
[[ -n "$mode" ]] || die "usage: $0 [--dry-run] --rehearsal | --count <n>"
require_root

lighthouse_run() { docker run --rm --network none "$@"; }

new_mnemonic() {
  docker run --rm --network none --entrypoint cast "$FOUNDRY_IMAGE" \
    wallet new-mnemonic --words 24 --accounts 1 --json | json_get data.mnemonic
}

count_keystores() {
  [[ -d "$1/validators" ]] || { echo 0; return; }
  find "$1/validators" -mindepth 1 -maxdepth 1 -type d -name '0x*' | wc -l
}

# make_key_set <secret dir> <public deposits file> <count> <withdrawal address> <rehearsal|production>
make_key_set() {
  local dir="$1" public="$2" n="$3" withdrawal="$4" kind="$5" have testnet
  have="$(count_keystores "$dir")"
  if [[ -s "$public" && "$have" == "$n" ]]; then log "keep $n keys in $dir"; return; fi
  [[ "$have" == 0 && ! -e "$public" ]] || die "$dir holds $have keys (want 0 or $n) or $public exists: fix by hand"
  ((DRY_RUN)) && { log "DRY-RUN: new mnemonic, $n keystores in $dir, deposit data to $public"; return; }
  install -d -m 700 "$dir" "$dir/validators" "$dir/secrets" "$dir/create"
  [[ -s "$dir/mnemonic.txt" ]] || (umask 077 && new_mnemonic > "$dir/mnemonic.txt")
  testnet="$(mktemp -d)"
  write_testnet_dir "$testnet" "$kind"
  chmod 755 "$testnet"
  lighthouse_run -v "$testnet:/testnet:ro" -v "$dir/mnemonic.txt:/mnemonic.txt:ro" -v "$dir/create:/out" \
    "$LIGHTHOUSE_IMAGE" lighthouse validator-manager create --testnet-dir /testnet \
    --mnemonic-path /mnemonic.txt --first-index 0 --count "$n" \
    --eth1-withdrawal-address "$withdrawal" --suggested-fee-recipient "$withdrawal" --output-path /out > /dev/null
  lighthouse_run -v "$testnet:/testnet:ro" -v "$dir/mnemonic.txt:/mnemonic.txt:ro" -v "$dir:/keys" \
    "$LIGHTHOUSE_IMAGE" lighthouse account validator recover --testnet-dir /testnet \
    --mnemonic-path /mnemonic.txt --stdin-inputs --first-index 0 --count "$n" \
    --validator-dir /keys/validators --secrets-dir /keys/secrets > /dev/null
  rm -rf "$testnet"
  same_pubkeys "$dir" || die "keystores in $dir and the deposit data differ"
  install -m 644 "$dir/create/deposits.json" "$public"
  sha256sum "$public" | tee "$public.sha256" >&2
  # validators.json holds the keystores again with their passwords: the recovered copy is enough.
  rm -rf "$dir/create"
  chmod -R go-rwx "$dir"
  log "created $n keys in $dir"
}

same_pubkeys() {
  diff <(python3 -I -c 'import json, sys; [print("0x" + e["pubkey"].lower().removeprefix("0x")) for e in json.load(open(sys.argv[1]))]' \
    "$1/create/deposits.json" | sort) \
    <(find "$1/validators" -mindepth 1 -maxdepth 1 -type d -name '0x*' -printf '%f\n' | tr 'A-F' 'a-f' | sort) > /dev/null
}

rehearsal_sets() {
  if dry_without "$REHEARSAL_DIR/state/deposits.env" rehearsal-setup.sh; then
    WITHDRAWAL_ADDRESS="$(throwaway_address)"
  else
    # shellcheck source=/dev/null
    source "$REHEARSAL_DIR/state/deposits.env" || die "no rehearsal deposits.env: run rehearsal-setup.sh first"
    require_address WITHDRAWAL_ADDRESS
  fi
  local set
  for set in $R_KEY_SETS; do
    step "keys-$set" make_key_set "$REHEARSAL_SECRETS_DIR/keys/$set" "$REHEARSAL_DIR/state/deposits-$set.json" \
      "$R_KEYS_PER_SET" "$WITHDRAWAL_ADDRESS" rehearsal
  done
}

production_set() {
  [[ "$count" =~ ^[1-9][0-9]*$ ]] || die "--count must be a positive number"
  # shellcheck source=../config/deposits.env.example
  source "$CONFIG_DIR/deposits.env" || die "$CONFIG_DIR/deposits.env missing (plan 4.6, due Jan 1)"
  require_address WITHDRAWAL_ADDRESS
  local funder
  for funder in ${DEPOSIT_FUNDERS:-}; do FUNDER="$funder" require_address FUNDER; done
  require_set DEPOSIT_FUNDERS
  fork_version_values production > /dev/null
  if [[ "$SERVER_LABEL" == "$REHEARSAL_LABEL" ]]; then
    "$MAINNET_DIR/scripts/rehearsal-wipe.sh" --verify || die "rehearsal wipe not verified: no production key on $REHEARSAL_LABEL (R23)"
  fi
  run install -d -m 755 "$MAINNET_STATE_DIR"
  step "keys-$SERVER_LABEL" make_key_set "$MAINNET_SECRETS_DIR/keys" "$MAINNET_STATE_DIR/deposits-$SERVER_LABEL.json" \
    "$count" "$WITHDRAWAL_ADDRESS" production
  log "back up $MAINNET_SECRETS_DIR/keys/mnemonic.txt offline now (paper or encrypted media); it is the only way to rebuild the keys"
}

if [[ "$mode" == rehearsal ]]; then
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  rehearsal_sets
else
  start_run_log "$MAINNET_LOG_DIR"
  production_set
fi
