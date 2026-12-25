#!/usr/bin/env bash
# Rehearsal wipe on srv-c (migration plan section 5, rule R23). REHEARSAL ONLY: refuses on any
# other host. Removes EL and CL data, validator keys, slashing DBs, the throwaway key, the
# rehearsal containers, user and firewall rules. Production datadirs are never touched.
#
#   rehearsal-wipe.sh [--dry-run] --yes [--restart-prod-miner]
#     Logs and the public results (freeze.json, balances, deposit lists, pins) are kept first in
#     ARCHIVE_ROOT/<UTC stamp>/: they are the rehearsal's record. Secrets are not kept.
#     --restart-prod-miner starts the production miner that rehearsal-setup.sh stopped (R11).
#   rehearsal-wipe.sh [--dry-run] --rewind
#     Back to the frozen block N, to run steps 10 to 17 again with another chain config: archives as
#     above, then removes the PoS containers, their data (with the slashing DBs of the throwaway
#     keys: the new chain starts again at epoch 0) and the chain config. Keeps the frozen copy, the
#     read-only node, the export, the state files, the secrets, the firewall and production as is.
#   rehearsal-wipe.sh --verify
#     Exit 0 only when nothing of the rehearsal is left (required before srv-c's production keys).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly ARCHIVE_ROOT=/var/log/cointmu-rehearsal
readonly UID_RECORD=/var/lib/cointmu-rehearsal/last-uid
readonly STOP_TIMEOUT_SECONDS=180
readonly POS_CONTAINERS=(gateway vc-a vc-b vc-c bn-b bn el117-b el117 el117-check)
readonly POS_PATHS=(vc-a vc-b vc-c bn-b bn el117-b el117-direct el117-import chain-config state/el117-datadir state/g11.txt
  gateway state/el117-b-datadir state/peers-a state/peers-b state/pos-a state/pos-b state/pos-c)
readonly POS_UNITS='cointmu-*@r-[abc].*'
# host/pos-alert.sh: a flag that stays would keep the next rehearsal silent about a condition that is still on.
readonly ALERT_DIRS=(/var/lib/cointmu-mainnet-alert-r-{a,b,c})
readonly ALERT_CRONS=(/etc/cron.d/cointmu-rehearsal-alert-r-{a,b,c})
readonly KEPT_GLOBS=('*.json' '*.txt' '*.yaml' '*.env' '*.sha256' 'deployer-nonce' 'deployer-tx.hash')

mode="" restart_miner=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --yes) mode=wipe ;;
    --rewind) mode=rewind ;;
    --verify) mode=verify ;;
    --restart-prod-miner) restart_miner=1 ;;
    *) die "usage: $0 [--dry-run] --yes [--restart-prod-miner] | [--dry-run] --rewind | --verify" ;;
  esac
done
[[ -n "$mode" ]] || die "usage: $0 [--dry-run] --yes [--restart-prod-miner] | [--dry-run] --rewind | --verify"
require_root
require_rehearsal_identity
start_run_log "$ARCHIVE_ROOT"

# Refuse to delete anything that is not clearly a rehearsal path.
safe_path() {
  [[ "$1" == /*/* && "$1" != *..* && "$1" == *rehearsal* ]] || die "refusing to delete '$1'"
  [[ -z "${PROD_DIR:-}" || ("$1" != "$PROD_DIR"* && "$PROD_DIR" != "$1"*) ]] || die "'$1' overlaps PROD_DIR"
}

r_containers() { docker ps -a --format '{{.Names}}' --filter "name=^$R_CONTAINER_PREFIX"; }

archive_results() {
  local dest pattern
  dest="$ARCHIVE_ROOT/$(date -u +%Y%m%dT%H%M%SZ)"
  run install -d -m 750 "$dest"
  [[ -d "$REHEARSAL_LOG_DIR" ]] && run cp -a "$REHEARSAL_LOG_DIR" "$dest/logs"
  for pattern in "${KEPT_GLOBS[@]}"; do
    # Only from the public output dirs: never from the secrets dir or a key or datadir.
    while IFS= read -r -d '' file; do run cp -a "$file" "$dest/"; done < <(
      find "$REHEARSAL_DIR/state" "$REHEARSAL_DIR/chain-config" -maxdepth 1 -type f -name "$pattern" -print0 2> /dev/null)
  done
  log "rehearsal record kept in $dest"
}

remind_self_tx() {
  [[ -s "$REHEARSAL_DIR/state/deployer-nonce" ]] || return 0
  log "REMINDER (R5): the maintainers send one self-transaction from ${DEPLOYER_ADDRESS:-the deployer}" \
    "with nonce $(cat "$REHEARSAL_DIR/state/deployer-nonce") on real 1912, if not done yet"
}

restart_prod_miner() {
  ((restart_miner)) || { log "production miner left as it is (add --restart-prod-miner to start it)"; return; }
  require_set PROD_USER PROD_PATH PROD_MINER_APP
  run as_prod "pm2 start '$PROD_MINER_APP' > /dev/null"
}

# adopted_units : enabled units of pos-units.sh --rehearsal adopt.
adopted_units() { find /etc/systemd/system -path "*.wants/$POS_UNITS" -print -quit 2> /dev/null; }

# Before the containers: a unit would start its container again.
remove_units() {
  if [[ -n "$(adopted_units)" ]]; then
    if ((DRY_RUN)); then "$MAINNET_DIR/host/pos-units.sh" --dry-run remove r-a r-b r-c; else "$MAINNET_DIR/host/pos-units.sh" remove r-a r-b r-c; fi
  fi
  # Also without units: the alert can run on its own. Its cron line first, or it would write a flag again.
  run rm -f -- "${ALERT_CRONS[@]}"
  run rm -rf --one-file-system -- "${ALERT_DIRS[@]}"
}

remove_containers() {
  local name
  while read -r name; do
    [[ -n "$name" ]] || continue
    run docker stop -t "$STOP_TIMEOUT_SECONDS" "$name" > /dev/null
    run docker rm "$name" > /dev/null
  done < <(r_containers)
}

remove_files() {
  local dir leftover
  if id "$REHEARSAL_USER" > /dev/null 2>&1; then
    run install -d -m 700 "$(dirname "$UID_RECORD")"
    ((DRY_RUN)) || r_uid > "$UID_RECORD"
    leftover="$(find / -xdev -user "$REHEARSAL_USER" -not -path "$REHEARSAL_DIR/*" -not -path "$REHEARSAL_DIR" \
      -print -quit 2> /dev/null || true)"
    [[ -z "$leftover" ]] || die "file of $REHEARSAL_USER outside $REHEARSAL_DIR: $leftover (check by hand)"
  fi
  run rm -f "$R_G12_BUNDLE"
  for dir in "$REHEARSAL_DIR" "$REHEARSAL_SECRETS_DIR"; do
    safe_path "$dir"
    [[ -e "$dir" ]] && run rm -rf --one-file-system -- "$dir"
  done
  return 0
}

remove_user_and_firewall() {
  if ((DRY_RUN)); then
    "$MAINNET_DIR/host/rehearsal-fw.sh" --dry-run remove
    "$MAINNET_DIR/host/p2p-fw.sh" --rehearsal --dry-run remove
  else
    "$MAINNET_DIR/host/rehearsal-fw.sh" remove
    "$MAINNET_DIR/host/p2p-fw.sh" --rehearsal remove
  fi
  if id "$REHEARSAL_USER" > /dev/null 2>&1; then run userdel "$REHEARSAL_USER"; fi
}

remove_pos() {
  local name path
  for name in "${POS_CONTAINERS[@]}"; do
    grep -qxF -- "$R_CONTAINER_PREFIX$name" <<< "$(r_containers)" || continue
    run docker stop -t "$STOP_TIMEOUT_SECONDS" "$R_CONTAINER_PREFIX$name" > /dev/null
    run docker rm "$R_CONTAINER_PREFIX$name" > /dev/null
  done
  for path in "${POS_PATHS[@]}"; do
    safe_path "$REHEARSAL_DIR/$path"
    [[ ! -e "$REHEARSAL_DIR/$path" ]] || run rm -rf --one-file-system -- "${REHEARSAL_DIR:?}/$path"
  done
}

# verify : prints every leftover and fails when there is one.
verify() {
  local left=0 chain ipt uid found
  [[ -z "$(r_containers)" ]] || { log "LEFT: containers $(r_containers | tr '\n' ' ')"; left=1; }
  for found in "$REHEARSAL_DIR" "$REHEARSAL_SECRETS_DIR" "$R_G12_BUNDLE" "${ALERT_CRONS[@]}" "${ALERT_DIRS[@]}"; do
    [[ ! -e "$found" ]] || { log "LEFT: $found"; left=1; }
  done
  [[ -z "$(adopted_units)" ]] || { log "LEFT: systemd units of the rehearsal"; left=1; }
  ! id "$REHEARSAL_USER" > /dev/null 2>&1 || { log "LEFT: user $REHEARSAL_USER"; left=1; }
  for ipt in iptables ip6tables; do
    for chain in CMU-REHEARSAL-OUT CMU-REHEARSAL-IN; do
      ! "$ipt" -nL "$chain" > /dev/null 2>&1 || { log "LEFT: $ipt chain $chain"; left=1; }
    done
  done
  ! nft list table inet cmu_p2p_rehearsal > /dev/null 2>&1 || { log "LEFT: nft table cmu_p2p_rehearsal"; left=1; }
  if [[ -s "$UID_RECORD" ]]; then
    uid="$(cat "$UID_RECORD")"
    found="$(find / -xdev -uid "$uid" -print -quit 2> /dev/null || true)"
    [[ -z "$found" ]] || { log "LEFT: file of the rehearsal uid $uid: $found"; left=1; }
  fi
  ((left == 0)) || die "rehearsal wipe NOT complete"
  log "rehearsal wipe verified: no container, data, key, slashing DB, alert flag, user or firewall rule left"
}

if [[ "$mode" == verify ]]; then
  step verify verify
  exit 0
fi
if [[ "$mode" == rewind ]]; then
  [[ ! -e "$G12_MARKER" ]] || die "the G12 window is open: run g12-window.sh close first"
  [[ -s "$REHEARSAL_DIR/state/freeze.json" ]] || die "no freeze.json: nothing to go back to"
  step archive archive_results
  step remove-units remove_units
  step remove-pos remove_pos
  log "back at the frozen block N: go on with render-chain-config.sh --rehearsal (step 10)"
  exit 0
fi
remind_self_tx
step archive archive_results
step remove-units remove_units
step stop-containers remove_containers
step remove-files remove_files
step remove-user-firewall remove_user_and_firewall
step prod-miner restart_prod_miner
((DRY_RUN)) || step verify verify
