#!/usr/bin/env bash
# Backup of one frozen server (migration plan 4.2 steps 10 to 12). Key files are never opened and
# never archived: only the files named below go in, and the finished archives are listed and refused
# if a key file name shows up. The maintainers back the keys up offline themselves, before the freeze.
#   backup.sh keys                      lists the key files' paths (names only) for that offline backup:
#                                       node keys, validator mnemonic, the TLS gateway's spare key
#   backup.sh [--dry-run] create [--out <dir>]
#       after `freeze.sh --production stop`: <datadir>.tar.zst for the node and the miner (chaindata,
#       static peers), kit.tar.zst (scripts, PM2 ecosystem, genesis, geth binary, nginx site),
#       freeze.json, balances-N.json if present, and SHA256SUMS. Refuses a kit file that mentions a
#       key; --dry-run, before the freeze, checks that too
#   backup.sh verify <dir>              every file matches SHA256SUMS and none is missing or extra.
#       Works on any machine: copy this one file along with the backup
#   backup.sh [--dry-run] restore-test <dir> --sample <balances-N.json>
#       unpacks into a scratch dir, starts the archived geth 1.10.26 on each datadir in an empty
#       network namespace, checks N, hash(N) and the sample balances, deletes the scratch dir
set -euo pipefail

readonly USAGE="usage: backup.sh [--dry-run] keys | create [--out <dir>] | verify <dir> | restore-test <dir> --sample <balances-N.json>"

# Before lib.sh, which needs this server's host.env: the machine that holds a copy has none.
verify() {
  local listed present
  cd "$1"
  sha256sum --strict -c SHA256SUMS || return 1
  listed="$(sed 's/^[0-9a-f]* [ *]//' SHA256SUMS | sort)"
  present="$(find . -type f ! -name SHA256SUMS -printf '%P\n' | sort)"
  [[ "$listed" == "$present" ]] || { echo "ERROR: files and SHA256SUMS differ:" >&2; diff <(echo "$listed") <(echo "$present") >&2; return 1; }
  echo "backup OK: $(wc -l < SHA256SUMS) files, $(sha256sum SHA256SUMS | cut -d' ' -f1) is the sha256 of SHA256SUMS"
}
if [[ "${1:-}" == verify ]]; then
  [[ $# == 2 && -s "$2/SHA256SUMS" ]] || { echo "$USAGE" >&2; exit 1; }
  verify "$2"
  exit
fi

source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-freeze.sh"

readonly KEY_NAMES='(^|/)(nodekey[^/]*|[^/]*\.(key|nodekey|pem)|keystore(/.*)?|UTC--[^/]*|jwtsecret|\.env[^/]*|password[^/]*)$'
readonly KIT_NAMES=('*.sh' 'ecosystem*.js' genesis.json)
readonly CHECK_HTTP_PORT=28545
readonly CHECK_AUTH_PORT=28551
readonly RPC_WAIT_SECONDS=300
readonly STOP_WAIT_SECONDS=120
readonly POLL_SECONDS=2

action="" dir="" out="" sample="" geth=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --out) out="${2:?}"; shift 2 ;;
    --sample) sample="${2:?}"; shift 2 ;;
    --geth) geth="${2:?}"; shift 2 ;;
    -*) die "$USAGE" ;;
    *) if [[ -z "$action" ]]; then action="$1"; else dir="$1"; fi; shift ;;
  esac
done
require_root
require_set PROD_USER PROD_DIR PROD_GETH_BIN PROD_NODE_DATADIR PROD_MINER_DATADIR

key_paths() { find "$PROD_DIR" -mindepth 1 -printf '%P\n' | grep -E "$KEY_NAMES" || true; }

list_keys() {
  local path
  log "back these up offline, from $PROD_DIR (a rollback needs the node keys; nothing here opens them):"
  while read -r path; do printf '%s\n' "$PROD_DIR/$path"; done <<< "$(key_paths)"
  list_validator_secrets
}

# list_validator_secrets : outside PROD_DIR. The mnemonic is the only way to rebuild this server's 21 keys.
list_validator_secrets() {
  local mnemonic="$MAINNET_SECRETS_DIR/keys/mnemonic.txt" spare="$MAINNET_SECRETS_DIR/tls/spare-key.pem"
  if [[ -s "$mnemonic" ]]; then printf '%s\n' "$mnemonic"
  else log "WARN: no $mnemonic: the validator keys are not created yet (init-validator-keys.sh). List again afterwards"; fi
  if [[ -s "$spare" ]]; then printf '%s\n' "$spare"; fi
}

# no_keys_in <archive> : the last guard, on the finished file.
no_keys_in() {
  local names
  names="$(tar --zstd -tf "$1")" || die "cannot list $1"
  ! grep -E "$KEY_NAMES" <<< "$names" || die "$1 holds a key file (listed above): delete it, do not copy it"
}

pack_datadir() {
  local datadir="$1" paths=(geth/chaindata)
  [[ -d "$PROD_DIR/$datadir/geth/chaindata" ]] || die "no chaindata in $PROD_DIR/$datadir"
  [[ ! -e "$PROD_DIR/$datadir/geth/static-nodes.json" ]] || paths+=(geth/static-nodes.json)
  tar --zstd --exclude=LOCK -cf "$out/$datadir.tar.zst" -C "$PROD_DIR/$datadir" "${paths[@]}"
  no_keys_in "$out/$datadir.tar.zst"
}

# geth_binary : the file PROD_GETH_BIN runs, also when it is only a name on the PATH.
geth_binary() { realpath "$(command -v "$PROD_GETH_BIN")"; }

# list_kit : sets kit_files. A key inside one of them would leave with the archive, so it is refused.
list_kit() {
  local name file found
  kit_files=()
  [[ -r "$PROD_DIR" && -x "$PROD_DIR" ]] || die "cannot read $PROD_DIR"
  for name in "${KIT_NAMES[@]}"; do
    while IFS= read -r -d '' file; do
      found=0
      grep -qiE -- 'nodekeyhex|private.?key|mnemonic' "$file" || found=$?
      ((found != 0)) || die "$file mentions a key: check it by hand"
      ((found == 1)) || die "cannot read $file"
      kit_files+=("$file")
    done < <(find "$PROD_DIR" -maxdepth 1 -type f -name "$name" -print0)
  done
  ((${#kit_files[@]})) || die "no kit files in $PROD_DIR"
}

pack_kit() {
  local stage="$out/.kit"
  install -d "$stage/kit" "$stage/bin"
  cp -p "${kit_files[@]}" "$stage/kit/"
  cp "$(geth_binary)" "$stage/bin/geth"
  if [[ -s "$MAINNET_STATE_DIR/gateway-original.conf" ]]; then cp "$MAINNET_STATE_DIR/gateway-original.conf" "$stage/nginx-rpc.conf"; fi
  tar --zstd -cf "$out/kit.tar.zst" -C "$stage" .
  rm -r "$stage"
  no_keys_in "$out/kit.tar.zst"
}

require_space() {
  local need free
  need="$(du -sbc "$PROD_DIR/$PROD_NODE_DATADIR/geth/chaindata" "$PROD_DIR/$PROD_MINER_DATADIR/geth/chaindata" | tail -1 | cut -f1)"
  free="$(df -B1 --output=avail "$1" | tail -1 | tr -dc 0-9)"
  ((free > need)) || die "$free bytes free on $1, need up to $need"
}

create() {
  local datadir
  [[ -e "$MAINNET_STATE_DIR/freeze-steps/stop" ]] || ((DRY_RUN)) || die "this server is not frozen: freeze.sh --production stop comes first"
  ! prod_geth_running || ((DRY_RUN)) || die "geth of $PROD_USER runs: a copy of a running database is not usable"
  list_kit
  if ((DRY_RUN)); then log "DRY-RUN: archive $PROD_NODE_DATADIR, $PROD_MINER_DATADIR and the kit into $out"; return; fi
  [[ ! -e "$out" ]] || die "$out exists already: it is not overwritten"
  install -d -m 700 "$out"
  require_space "$out"
  for datadir in "$PROD_NODE_DATADIR" "$PROD_MINER_DATADIR"; do pack_datadir "$datadir"; done
  pack_kit
  cp "$MAINNET_STATE_DIR/freeze.json" "$out/"
  if [[ -s "$MAINNET_STATE_DIR/balances-N.json" ]]; then cp "$MAINNET_STATE_DIR/balances-N.json" "$out/"; fi
  (cd "$out" && find . -type f ! -name SHA256SUMS -printf '%P\n' | sort | xargs -d '\n' sha256sum > SHA256SUMS)
  (verify "$out")
  log "backup in $out, $(du -sh "$out" | cut -f1). Not included: $(key_paths | wc -l) key file(s), see 'backup.sh keys'"
}

archived_geth_up() { [[ "$(rpc "http://127.0.0.1:$CHECK_HTTP_PORT" eth_chainId 2> /dev/null)" == "$CHAIN_ID_1912" ]]; }
process_gone() { ! kill -0 "$1" 2> /dev/null; }

# check_datadir <geth> <datadir> : runs inside the empty network namespace, as the datadir's owner, so
# that a production datadir (rollback.sh) gets no file that its own geth cannot write.
check_datadir() {
  local url="http://127.0.0.1:$CHECK_HTTP_PORT" pid n uid gid
  read -r uid gid < <(stat -c '%u %g' "$2")
  n="$(json_get block < "$dir/freeze.json")"
  no_p2p_config > "$2/no-p2p.toml"
  setpriv --reuid "$uid" --regid "$gid" --clear-groups "$1" --config "$2/no-p2p.toml" --datadir "$2" --networkid 1912 --syncmode full --nodiscover --maxpeers 0 \
    --http --http.addr 127.0.0.1 --http.port "$CHECK_HTTP_PORT" --authrpc.port "$CHECK_AUTH_PORT" > "$2/check.log" 2>&1 &
  pid=$!
  # shellcheck disable=SC2064 # the pid of now
  trap "kill -9 $pid 2> /dev/null || true" EXIT
  wait_until "$RPC_WAIT_SECONDS" 1 "the archived geth" archived_geth_up || { tail -5 "$2/check.log" >&2; exit 1; }
  [[ "$(head_block "$url")" == "$n" ]] || die "$(basename "$2"): head $(head_block "$url"), N is $n"
  [[ "$(block_hash "$url" "$n")" == "$(json_get hash < "$dir/freeze.json")" ]] || die "$(basename "$2"): hash(N) differs"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$url" --sample "$sample" || die "$(basename "$2"): balances differ"
  kill -INT "$pid"
  wait_until "$STOP_WAIT_SECONDS" "$POLL_SECONDS" "the archived geth to stop" process_gone "$pid"
  rm -f "$2/no-p2p.toml" "$2/check.log"
  log "$(basename "$2"): restored, head N = $n, hash and sample balances equal"
}

restore_test() {
  local scratch datadir
  require_set sample
  dir="$(realpath "$dir")" sample="$(realpath "$sample")"
  if ((DRY_RUN)); then log "DRY-RUN: unpack $dir into a scratch dir and check it at N"; return; fi
  (verify "$dir")
  scratch="$(mktemp -d "$(dirname "$dir")/restore-test.XXXXXX")"
  # shellcheck disable=SC2064 # the path of now
  trap "rm -rf --one-file-system -- '$scratch'" EXIT
  tar --zstd -xf "$dir/kit.tar.zst" -C "$scratch"
  for datadir in "$PROD_NODE_DATADIR" "$PROD_MINER_DATADIR"; do
    install -d "$scratch/$datadir"
    tar --zstd -xf "$dir/$datadir.tar.zst" -C "$scratch/$datadir"
    # A namespace without any interface but loopback: the restored node cannot reach 1912.
    unshare -n -- "$0" inside-namespace "$dir" --sample "$sample" --out "$scratch/$datadir"
    rm -rf --one-file-system -- "${scratch:?}/$datadir"
  done
}

case "$action" in
  keys) list_keys ;;
  create)
    out="${out:-/var/backups/cointmu-mainnet/$SERVER_LABEL}"
    start_run_log "$MAINNET_LOG_DIR"
    step backup-create create
    ;;
  restore-test)
    [[ -n "$dir" ]] || die "$USAGE"
    start_run_log "$MAINNET_LOG_DIR"
    step restore-test restore_test
    ;;
  inside-namespace) # restore-test and rollback.sh only; --out is the datadir
    [[ "$(ip -o link show | grep -cv ' lo:')" == 0 ]] || die "not in an empty network namespace"
    ip link set lo up
    check_datadir "${geth:-$(dirname "$out")/bin/geth}" "$out"
    ;;
  *) die "$USAGE" ;;
esac
