#!/usr/bin/env bash
# geth 1.10.26 -> 1.17.11 on a COPY of the frozen datadir (migration plan 4.3; gates G1, G2, G4, G8).
#   --path direct   copy the frozen chaindata, `geth init` the new genesis.json on it (G4), open it
#                   with 1.17.11 (G1)
#   --path import   `geth export` 0..N with 1.10.26 (sha256 recorded), `geth init` + `geth import`
#                   with 1.17.11 into a new datadir: every block re-executed (G2)
# Both then start 1.17.11 alone (no peers, no CL) and check: head = N, hash(N) and stateRoot(N) =
# freeze.json, the balance sample at N, and blocks 1, N/2 and N served with --history.chain all
# (G8). The path that passed is recorded for start.sh (direct wins when both pass). The frozen
# datadir itself is never opened by 1.17 (rule R10: rollback only from copies and archives).
#
#   upgrade-el.sh [--dry-run] --rehearsal --path direct|import
# Production runs per server on Jan 5-12 and comes with the Rehearsal 2 scripts.
# Idempotent: a path whose datadir passed before is only re-checked. After another render
# (render-chain-config.sh --force) `geth init` first gives it the new fork times. A datadir that
# start.sh already ran is past N and fails the check: use rehearsal-wipe.sh --rewind then.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly FROZEN_DIR="$REHEARSAL_DIR/el110"
readonly STATE_DIR="$REHEARSAL_DIR/state"
readonly CC_DIR="$REHEARSAL_DIR/chain-config"
readonly RPC_WAIT_SECONDS=1800
readonly POLL_SECONDS=10
readonly STOP_TIMEOUT_SECONDS=300

rehearsal=0 path=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --rehearsal) rehearsal=1; shift ;;
    --path) path="${2:?}"; shift 2 ;;
    *) die "usage: $0 [--dry-run] --rehearsal --path direct|import" ;;
  esac
done
((rehearsal)) || die "production EL upgrade is not in this script yet; use --rehearsal"
[[ "$path" == direct || "$path" == import ]] || die "--path direct|import"
require_root
require_rehearsal_host
start_run_log "$REHEARSAL_LOG_DIR"
if dry_without "$STATE_DIR/freeze.json" freeze.sh || dry_without "$CC_DIR/pins.txt" render-chain-config.sh; then
  n="<N>"
else
  [[ -s "$STATE_DIR/freeze.json" && -s "$CC_DIR/genesis.json" ]] || die "run freeze.sh and render-chain-config.sh first"
  (cd "$CC_DIR" && grep -E '^[0-9a-f]{64} ' pins.txt | sha256sum --quiet -c) || die "chain config differs from its pins"
  n="$(json_get block < "$STATE_DIR/freeze.json")"
fi
! r_running el110 || die "geth 1.10.26 on the copy runs: it is not frozen"
! r_running el117 && ! r_running el117-b || die "geth 1.17 already runs (start.sh): stop it before re-checking an upgrade"
target="$REHEARSAL_DIR/el117-$path"
url="$(r_url "$R_EL117_HTTP_PORT")"

# io_limit_args : docker flags that cap the export and import on the disk under REHEARSAL_DIR (R11:
# srv-c shares one disk with the other guests of its Proxmox host). One flag per line.
io_limit_args() {
  local device flag
  device="$(findmnt -no SOURCE -T "$(dirname "$REHEARSAL_DIR")")"
  [[ -b "$device" ]] || die "no block device under $REHEARSAL_DIR ('$device'): the IO limit (R11) needs one"
  for flag in read write; do
    printf '%s\n' "--device-$flag-bps=$device:$R_IMPORT_IO_BPS" "--device-$flag-iops=$device:$R_IMPORT_IOPS"
  done
}

as_rehearsal() { docker run --rm --user "$(r_uid):$(r_gid)" --network none "$@"; }

prepare_direct() {
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$target" "$target/geth"
  run rsync -a --delete --exclude LOCK "$FROZEN_DIR/geth/chaindata/" "$target/geth/chaindata/"
  run chown -R "$REHEARSAL_USER:$REHEARSAL_USER" "$target"
}

geth_init() {
  run as_rehearsal -v "$target:/data" -v "$CC_DIR:/cc:ro" "$GETH_IMAGE" init --datadir /data /cc/genesis.json
}

export_import() {
  local rlp="$REHEARSAL_DIR/export/chain-0-$n.rlp" limits io
  limits="$(io_limit_args)"
  mapfile -t io <<< "$limits"
  run install -d -m 750 -o "$REHEARSAL_USER" -g "$REHEARSAL_USER" "$REHEARSAL_DIR/export" "$target"
  if [[ ! -s "$rlp.sha256" ]]; then
    # Read-write: geth takes its LOCK file even to export. Only 1.10.26, the version that wrote
    # the datadir, opens it here (R10 keeps 1.17 off it).
    run as_rehearsal "${io[@]}" -v "$FROZEN_DIR:/data" -v "$REHEARSAL_DIR/export:/out" "$GETH110_IMAGE" \
      export --datadir /data "/out/$(basename "$rlp")" 0 "$n"
    ((DRY_RUN)) || sha256sum "$rlp" > "$rlp.sha256"
  fi
  ((DRY_RUN)) || sha256sum --quiet -c "$rlp.sha256"
  geth_init
  run as_rehearsal "${io[@]}" -v "$target:/data" -v "$REHEARSAL_DIR/export:/in:ro" "$GETH_IMAGE" \
    import --datadir /data "/in/$(basename "$rlp")"
}

el117_up() { [[ "$(rpc "$url" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }

start_check_node() {
  r_remove_stopped el117-check
  r_container el117-check "$GETH_IMAGE" --stop-timeout "$STOP_TIMEOUT_SECONDS" -v "$target:/data" -- \
    --datadir /data --networkid 1912 --syncmode full --history.chain all \
    --nodiscover --maxpeers 0 --netrestrict 127.0.0.1/32 --port "$R_EL117_P2P_PORT" \
    --http --http.addr 127.0.0.1 --http.port "$R_EL117_HTTP_PORT" --http.api eth,net,web3 \
    --authrpc.addr 127.0.0.1 --authrpc.port "$R_EL117_AUTH_PORT"
  ((DRY_RUN)) || wait_until "$RPC_WAIT_SECONDS" "$POLL_SECONDS" "geth 1.17 RPC" el117_up
}

check_at_n() {
  local block number
  [[ "$(hex_to_dec "$(rpc "$url" eth_blockNumber)")" == "$n" ]] || die "1.17 head is not N=$n (G1)"
  block="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$n")\",false]")"
  [[ "$(json_get hash <<< "$block")" == "$(json_get hash < "$STATE_DIR/freeze.json")" ]] || die "hash(N) differs (G1)"
  [[ "$(json_get stateRoot <<< "$block")" == "$(json_get state_root < "$STATE_DIR/freeze.json")" ]] || die "stateRoot(N) differs (G1)"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$url" --sample "$STATE_DIR/balances-N.json" ||
    die "balance sample differs at N (G1)"
  for number in 1 $((n / 2)) "$n"; do
    block="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$number")\",true]")"
    [[ "$block" != null && "$(json_get number <<< "$block")" == "$(to_block_tag "$number")" ]] ||
      die "block $number not served by 1.17 (G8)"
  done
  log "1.17.11 on the $path datadir: head N=$n, hash and stateRoot equal, sample equal, blocks 1, $((n / 2)), $n served"
}

stop_check_node() {
  run docker stop -t "$STOP_TIMEOUT_SECONDS" "${R_CONTAINER_PREFIX}el117-check" > /dev/null
  run docker rm "${R_CONTAINER_PREFIX}el117-check" > /dev/null
}

record_path() {
  ((DRY_RUN)) && return
  chain_genesis_sha > "$target/.passed"
  if [[ "$path" == direct ]] || ! made_for_genesis "$REHEARSAL_DIR/el117-direct/.passed"; then
    echo "$target" > "$STATE_DIR/el117-datadir"
  fi
  log "start.sh will use $(cat "$STATE_DIR/el117-datadir")"
}

# A failed check must not leave the check node running on the datadir.
trap '((DRY_RUN)) || docker rm -f "${R_CONTAINER_PREFIX}el117-check" > /dev/null 2>&1 || true' EXIT
if ! made_for_genesis "$target/.passed"; then
  if [[ -e "$target/.passed" ]]; then
    log "$target was upgraded for another genesis.json: geth init with the current one"
    step geth-init geth_init
  elif [[ "$path" == direct ]]; then
    step direct-copy prepare_direct
    step geth-init geth_init
  else
    step export-import export_import
  fi
fi
step start-check-node start_check_node
((DRY_RUN)) || step check-at-n check_at_n
step stop-check-node stop_check_node
step record-path record_path
