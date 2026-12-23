#!/usr/bin/env bash
# Renders the 1912 PoS chain config (migration plan 4.4, gate G3) from freeze.json, the deposit
# logs at N and the fork schedule:
#   genesis.json  today's 1912 genesis (same hash) + TTD = TD(N), Shanghai at time(1),
#                 Cancun at time(E), Prague at time(E+1), Osaka/BPO1/BPO2 at time(E+2) (Nimbus
#                 refuses two forks in one epoch), blobSchedule, deposit contract
#   config.yaml   the devnet generator's config with the 1912 values (fork versions, epochs
#                 0/0/1/E/E+1/E+2, TTD, 63 validators, MIN_GENESIS_TIME, GENESIS_DELAY, deposit chain and contract)
#   genesis.ssz   Bellatrix state on block N by eth-genesis-state-generator (shadow fork of the
#                 node at N), validators from the verified deposit logs, then eth1_data and
#                 eth1_deposit_index set to the contract's tree at N (py/beacon_state.py) and
#                 every field checked against freeze.json and validators.txt
#   pins.txt      sha256 of the three, plus genesis time and the three fork epochs
# Lighthouse loading genesis.ssz (the rest of G3) is checked by start.sh.
#
#   render-chain-config.sh [--dry-run] --rehearsal [--force]
#       srv-c only: genesis R_GENESIS_DELAY_SECONDS from now, E = R_FORK_E_EPOCH, rehearsal fork
#       versions; reads N from the read-only node; output in REHEARSAL_DIR/chain-config.
#   render-chain-config.sh [--dry-run] --state-dir <dir> --rpc <url at N> --genesis-time <unix>
#       --e-epoch <E> [--force]
#       Production: dir holds freeze.json, deposit-contract.env and the verified validators.txt;
#       output in mainnet/chain-config; E..E+2 must lie in E_WINDOW_START..END (R4).
# Idempotent: an existing render whose pins check is kept; --force renders again (new times).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

rehearsal=0 force=0 state_dir="" url="" genesis_time="" e_epoch=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) rehearsal=1; shift ;;
    --force) force=1; shift ;;
    --state-dir) state_dir="${2:?}"; shift 2 ;;
    --rpc) url="${2:?}"; shift 2 ;;
    --genesis-time) genesis_time="${2:?}"; shift 2 ;;
    --e-epoch) e_epoch="${2:?}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] --rehearsal [--force] | --state-dir <dir> --rpc <url> --genesis-time <unix> --e-epoch <E> [--force]" ;;
  esac
done

if ((rehearsal)); then
  require_root
  require_rehearsal_host
  start_run_log "$REHEARSAL_LOG_DIR"
  kind=rehearsal state_dir="$REHEARSAL_DIR/state" out="$REHEARSAL_DIR/chain-config"
  url="$(r_url "$R_RO_HTTP_PORT")" delay="$R_GENESIS_DELAY_SECONDS" e_epoch="$R_FORK_E_EPOCH"
  genesis_time=$(($(date +%s) + delay))
  fork_version="$R_GENESIS_FORK_VERSION" bellatrix_version="$R_BELLATRIX_FORK_VERSION"
  window=()
else
  start_run_log "$MAINNET_LOG_DIR"
  kind=production out="$MAINNET_DIR/chain-config" delay="$GENESIS_DELAY_SECONDS"
  fork_version="$GENESIS_FORK_VERSION" bellatrix_version="$BELLATRIX_FORK_VERSION"
  window=(--e-window "$E_WINDOW_START" "$E_WINDOW_END")
fi
if ((rehearsal)) && dry_without "$state_dir/freeze.json" freeze.sh; then
  log "DRY-RUN: render the $kind chain config: genesis ${delay}s after the render, E=$e_epoch, into $out"
  exit 0
fi
require_set state_dir url genesis_time e_epoch delay
[[ "$genesis_time" =~ ^[0-9]+$ && "$e_epoch" =~ ^[0-9]+$ ]] || die "genesis time and E must be numbers"
prague_epoch=$((e_epoch + 1)) osaka_epoch=$((e_epoch + 2))
freeze="$state_dir/freeze.json"
[[ -s "$freeze" ]] || die "$freeze missing: run freeze.sh first"
(cd "$state_dir" && sha256sum --quiet -c freeze.json.sha256) || die "freeze.json does not match its sha256"
# shellcheck source=/dev/null
source "$state_dir/deposit-contract.env" || die "$state_dir/deposit-contract.env missing"
n="$(json_get block < "$freeze")"
min_genesis_time=$((genesis_time - delay))

if [[ -s "$out/pins.txt" ]] && ((!force)); then
  (cd "$out" && grep -E '^[0-9a-f]{64} ' pins.txt | sha256sum --quiet -c) || die "$out differs from its pins.txt: re-render with --force"
  log "chain config already rendered: $(grep -E '^(genesis_time|e_epoch|prague_epoch|osaka_epoch)=' "$out/pins.txt" | tr '\n' ' ')"
  exit 0
fi
((DRY_RUN)) && { log "DRY-RUN: render $kind chain config for N=$n, genesis $genesis_time, E=$e_epoch into $out"; exit 0; }

at_n() {
  [[ "$(hex_to_dec "$(rpc "$url" eth_blockNumber)")" == "$n" ]] || die "$url is not at N=$n"
  [[ "$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$n")\",false]" | json_get hash)" == "$(json_get hash < "$freeze")" ]] ||
    die "hash(N) at $url differs from freeze.json"
  if ((rehearsal)); then "$MAINNET_DIR/scripts/verify-deposits.sh" --rehearsal --at "$n"; fi
  [[ -s "$state_dir/validators.txt" ]] || die "no verified validators.txt in $state_dir"
  (cd "$state_dir" && sha256sum --quiet -c validators.txt.sha256) || die "validators.txt changed after verify-deposits.sh"
}

render_el() {
  install -d -m 755 "$out"
  python3 -I "$PY_DIR/chain_config.py" genesis-json --base "$MAINNET_DIR/../genesis.json" \
    --blob-template "$MAINNET_DIR/../devnet/chain-config/genesis.json" --freeze "$freeze" \
    --genesis-time "$genesis_time" --e-epoch "$e_epoch" --prague-epoch "$prague_epoch" --osaka-epoch "$osaka_epoch" \
    --deposit-contract "$DEPOSIT_CONTRACT_ADDRESS" --out "$out/genesis.json" "${window[@]}"
}

render_cl_config() {
  write_testnet_dir "$out" "$kind" BLOB_SCHEDULE_EPOCH="$osaka_epoch" \
    TERMINAL_TOTAL_DIFFICULTY="$(json_get total_difficulty < "$freeze")" \
    MIN_GENESIS_ACTIVE_VALIDATOR_COUNT="$MIN_GENESIS_ACTIVE_VALIDATOR_COUNT" \
    MIN_GENESIS_TIME="$min_genesis_time" GENESIS_DELAY="$delay" \
    ALTAIR_FORK_EPOCH=0 BELLATRIX_FORK_EPOCH=0 CAPELLA_FORK_EPOCH=1 \
    DENEB_FORK_EPOCH="$e_epoch" ELECTRA_FORK_EPOCH="$prague_epoch" FULU_FORK_EPOCH="$osaka_epoch" \
    SLOT_DURATION_MS="$SLOT_DURATION_MS" DEPOSIT_CONTRACT_ADDRESS="$DEPOSIT_CONTRACT_ADDRESS"
  echo "$DEPOSIT_CONTRACT_BLOCK" > "$out/deploy_block.txt"
  echo "$DEPOSIT_CONTRACT_BLOCK" > "$out/deposit_contract_block.txt"
}

check_forks() {
  python3 -I "$PY_DIR/chain_config.py" check-forks --genesis-json "$out/genesis.json" \
    --config-yaml "$out/config.yaml" --genesis-time "$genesis_time" || die "an EL fork time differs from its CL epoch"
  log "EL fork times match the CL epochs: Shanghai 1, Cancun $e_epoch, Prague $prague_epoch, Osaka and BPO1/2 $osaka_epoch"
}

render_ssz() {
  install -m 644 "$state_dir/validators.txt" "$out/validators.txt"
  rm -f "$out/genesis.ssz"
  docker run --rm --network host -v "$out:/cc" --entrypoint eth-genesis-state-generator "$GENESIS_IMAGE" \
    beaconchain --eth1-config /cc/genesis.json --config /cc/config.yaml \
    --additional-validators /cc/validators.txt --shadow-fork-rpc "$url" --state-output /cc/genesis.ssz
  python3 -I "$PY_DIR/beacon_state.py" patch-eth1 "$out/genesis.ssz" \
    --deposit-root "$(json_get deposit_root < "$freeze")" --deposit-count "$(json_get deposit_count < "$freeze")"
  python3 -I "$PY_DIR/beacon_state.py" check "$out/genesis.ssz" --freeze "$freeze" \
    --validators "$out/validators.txt" --genesis-time "$genesis_time" --fork-version "$bellatrix_version"
  log "genesis.ssz: Bellatrix on N=$n, $MIN_GENESIS_ACTIVE_VALIDATOR_COUNT validators, eth1_data = the contract at N"
}

write_pins() {
  (cd "$out" && sha256sum genesis.json config.yaml genesis.ssz > pins.txt)
  printf 'genesis_time=%s\ne_epoch=%s\nprague_epoch=%s\nosaka_epoch=%s\nn=%s\ngenesis_fork_version=%s\n' \
    "$genesis_time" "$e_epoch" "$prague_epoch" "$osaka_epoch" "$n" "$fork_version" >> "$out/pins.txt"
  log "pins: $(tr '\n' ' ' < "$out/pins.txt")"
}

step check-node-at-n at_n
step render-genesis-json render_el
step render-config-yaml render_cl_config
step check-forks check_forks
step render-genesis-ssz render_ssz
step write-pins write_pins
