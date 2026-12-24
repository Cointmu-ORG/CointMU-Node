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
#   ... --batch <new file> --contract-env <file> --nonce <n> --rpc <1912 url>  (production only)
#       After every check passed, also writes the unsigned deposits for the offline signer
#       (offline-sign/), all from the one DEPOSIT_FUNDERS account, whose next nonce on the chain
#       must be <n>. The contract must verify first; pubkeys already deposited are left out.
# The BLS check runs py_ecc (hash-pinned, config/requirements-bls.txt) in BLS_PYTHON_IMAGE; it
# needs network access to PyPI for the pip install. --dry-run checks and prints, records nothing.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-batch.sh"

readonly SERVERS=3
readonly USAGE="usage: $0 [--dry-run] --rehearsal | <deposits file>... [--batch <file> --contract-env <file> --nonce <n> --rpc <url>]"

rehearsal=0 files=() batch="" contract_env="" nonce="" rpc_url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) rehearsal=1; shift ;;
    --batch) batch="${2:?}"; shift 2 ;;
    --contract-env) contract_env="${2:?}"; shift 2 ;;
    --nonce) nonce="${2:?}"; shift 2 ;;
    --rpc) rpc_url="${2:?}"; shift 2 ;;
    -*) die "$USAGE" ;;
    *) files+=("$1"); shift ;;
  esac
done

if ((rehearsal)); then
  [[ -z "$batch" ]] || die "--batch is for production: rehearsal-deposits.sh sends the rehearsal deposits"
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

# write_batch : the unsigned deposits. A deposit to a wrong contract is lost, so the contract is
# verified again right here.
write_batch() {
  require_chain_1912 "$rpc_url"
  "$MAINNET_DIR/scripts/deploy-deposit.sh" --verify "$DEPOSIT_CONTRACT_ADDRESS" --block "$DEPOSIT_CONTRACT_BLOCK" --rpc "$rpc_url"
  require_next_nonce "$rpc_url" "$DEPOSIT_FUNDERS" "$nonce"
  if ((DRY_RUN)); then log "DRY-RUN: write the unsigned deposits from nonce $nonce to $batch"; return; fi
  require_new_file "$batch"
  fetch_deposit_logs "$rpc_url" "$DEPOSIT_CONTRACT_ADDRESS" "$DEPOSIT_CONTRACT_BLOCK" \
    "$(hex_to_dec "$(rpc "$rpc_url" eth_blockNumber)")" "$work/logs.json"
  python3 -I "$PY_DIR/deposits.py" logged-pubkeys "$work/logs.json" > "$work/done.txt"
  python3 -I "$PY_DIR/tx_batch.py" deposits --from "$DEPOSIT_FUNDERS" --nonce "$nonce" --gas "$DEPOSIT_GAS_LIMIT" \
    --gas-price "$BATCH_GAS_PRICE_WEI" --out "$batch" --contract "$DEPOSIT_CONTRACT_ADDRESS" --done "$work/done.txt" "${files[@]}"
}

record_checked() {
  if ((DRY_RUN)); then log "DRY-RUN: record $state_dir/deposits-checked.sha256"; return; fi
  install -d -m 755 "$state_dir"
  sha256sum "${files[@]}" > "$state_dir/deposits-checked.sha256"
  log "checked files recorded in $state_dir/deposits-checked.sha256"
}

if [[ -n "$batch" ]]; then
  require_set contract_env nonce rpc_url DEPOSIT_FUNDERS
  # One sender, so one batch with consecutive nonces. Two addresses fail this check.
  require_address DEPOSIT_FUNDERS
  # shellcheck source=/dev/null
  source "$contract_env" || die "$contract_env missing"
  require_set DEPOSIT_CONTRACT_BLOCK
  require_address DEPOSIT_CONTRACT_ADDRESS
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
fi

step check-deposit-data check_in_container
step record-checked record_checked
log "deposit() calldata, to the deposit contract, value 32 CMU and gas limit $DEPOSIT_GAS_LIMIT each (do not use a wallet's estimate):"
python3 -I "$PY_DIR/deposits.py" calldata "${files[@]}"
[[ -z "$batch" ]] || step write-deposit-batch write_batch
