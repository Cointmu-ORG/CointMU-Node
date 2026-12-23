#!/usr/bin/env bash
# Checks every deposit before any CMU moves (migration plan 4.6, deposits step 1):
#   BLS signature valid for the 1912 deposit domain; amount 32 CMU; 0x01 credentials to
#   WITHDRAWAL_ADDRESS; deposit_message_root and deposit_data_root recomputed; no pubkey twice;
#   21 per server file. On success it records the files' sha256 in <state>/deposits-checked.sha256
#   (rehearsal-deposits.sh and the production send refuse other files) and prints the
#   deposit() calldata, one line per deposit, value 32 CMU and gas limit 200,000 each, for the maintainers' wallets.
#
#   check-deposit-data.sh [--dry-run] --rehearsal
#       srv-c only: state/deposits-a/b/c.json, rehearsal fork version, throwaway withdrawal.
#   check-deposit-data.sh [--dry-run] <deposits-srv-a.json> <deposits-srv-b.json> <deposits-srv-c.json>
#       Production: GENESIS_FORK_VERSION and config/deposits.env (R19, R24).
# The BLS check runs py_ecc (hash-pinned, config/requirements-bls.txt) in BLS_PYTHON_IMAGE; it
# needs network access to PyPI for the pip install. --dry-run checks and prints, records nothing.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly SERVERS=3

rehearsal=0 files=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    -*) die "usage: $0 [--dry-run] --rehearsal | <deposits file>..." ;;
    *) files+=("$arg") ;;
  esac
done

if ((rehearsal)); then
  require_root
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  for set in $R_KEY_SETS; do
    dry_without "$REHEARSAL_DIR/state/deposits-$set.json" init-validator-keys.sh || continue
    log "DRY-RUN: check the deposit data of sets $R_KEY_SETS ($R_KEYS_PER_SET each) and record it"
    exit 0
  done
  # shellcheck source=/dev/null
  source "$REHEARSAL_DIR/state/deposits.env" || die "no rehearsal deposits.env: run rehearsal-setup.sh"
  state_dir="$REHEARSAL_DIR/state" fork_version="$R_GENESIS_FORK_VERSION" per_file="$R_KEYS_PER_SET"
  files=()
  for set in $R_KEY_SETS; do files+=("$state_dir/deposits-$set.json"); done
else
  # shellcheck source=../config/deposits.env.example
  source "$CONFIG_DIR/deposits.env" || die "$CONFIG_DIR/deposits.env missing (plan 4.6)"
  state_dir="$MAINNET_STATE_DIR" fork_version="$GENESIS_FORK_VERSION" per_file=21
  ((${#files[@]} == SERVERS)) || die "give the $SERVERS servers' deposit files (srv-a, srv-b, srv-c)"
fi
require_set fork_version
[[ "$fork_version" =~ ^0x[0-9a-fA-F]{8}$ ]] || die "GENESIS_FORK_VERSION '$fork_version' not set (R19)"
require_address WITHDRAWAL_ADDRESS
for file in "${files[@]}"; do [[ -s "$file" ]] || die "deposit file $file missing"; done

check_in_container() {
  local mounts=() names=() i=0 file
  for file in "${files[@]}"; do
    mounts+=(-v "$(realpath "$file"):/in/$i.json:ro")
    names+=("/in/$i.json")
    i=$((i + 1))
  done
  docker run --rm --network host -v "$PY_DIR:/py:ro" -v "$CONFIG_DIR/requirements-bls.txt:/req.txt:ro" "${mounts[@]}" \
    "$BLS_PYTHON_IMAGE" sh -c 'pip install -q --disable-pip-version-check --root-user-action=ignore \
      --no-deps --require-hashes -r /req.txt && exec python -I /py/deposits.py check "$@"' check \
    --fork-version "$fork_version" --withdrawal-address "$WITHDRAWAL_ADDRESS" --per-file "$per_file" "${names[@]}"
}

record_checked() {
  if ((DRY_RUN)); then log "DRY-RUN: record $state_dir/deposits-checked.sha256"; return; fi
  install -d -m 755 "$state_dir"
  sha256sum "${files[@]}" > "$state_dir/deposits-checked.sha256"
  log "checked files recorded in $state_dir/deposits-checked.sha256"
}

step check-deposit-data check_in_container
step record-checked record_checked
log "deposit() calldata, to the deposit contract, value 32 CMU and gas limit $DEPOSIT_GAS_LIMIT each (do not use a wallet's estimate):"
python3 -I "$PY_DIR/deposits.py" calldata "${files[@]}"
