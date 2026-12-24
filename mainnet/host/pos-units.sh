#!/usr/bin/env bash
# Installs the systemd units of the PoS stack (host/units/). scripts/start.sh --production uses it.
#   pos-units.sh [--dry-run] install                  writes the unit files; starts nothing
#   pos-units.sh [--dry-run] alert <instance>         the alert's cron file (host/pos-alert.sh)
#   pos-units.sh [--dry-run] remove <instance>...     stops and disables an instance; the last one
#                                                     takes the unit files with it. Data stays
#   pos-units.sh [--dry-run] --rehearsal adopt        srv-c only: hands the running rehearsal
#       containers of start.sh --rehearsal to the units (instances r-a, r-b, r-c), so that Rehearsal 2
#       tests the production units: peers, boot order, holds and alerts
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"
source "$(dirname "$0")/../scripts/lib-vc.sh"

readonly UNIT_DIR=/etc/systemd/system
readonly CRON_DIR=/etc/cron.d
readonly USAGE="usage: $0 [--dry-run] install | alert <instance> | remove <instance>... | --rehearsal adopt"

rehearsal=0 action="" instances=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    install | remove | alert | adopt) action="$arg" ;;
    -*) die "$USAGE" ;;
    *) instances+=("$arg") ;;
  esac
done
require_root

install_units() {
  local file
  [[ "$MAINNET_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "unit files cannot name the path '$MAINNET_DIR'"
  for file in "$MAINNET_DIR"/host/units/*; do
    if ((DRY_RUN)); then log "DRY-RUN: install $UNIT_DIR/$(basename "$file")"; continue; fi
    sed "s#@MAINNET_DIR@#$MAINNET_DIR#g" "$file" > "$UNIT_DIR/$(basename "$file")"
  done
  run systemctl daemon-reload
}

# instance_units <instance> : in start order.
instance_units() {
  local role
  pos_load "$1"
  for role in $pos_roles; do echo "cointmu-$role@$1.service"; done
  ! has_role bn || echo "cointmu-peers@$1.timer"
  echo "cointmu-slashing-backup@$1.timer"
}

cron_file() { if [[ "$1" == mainnet ]]; then echo "$CRON_DIR/cointmu-mainnet-alert"; else echo "$CRON_DIR/cointmu-rehearsal-alert-$1"; fi; }

install_alert() {
  local line="*/5 * * * * root $MAINNET_DIR/host/pos-alert.sh $1 2>&1 | logger -t cointmu-alert"
  if ((DRY_RUN)); then log "DRY-RUN: write $(cron_file "$1")"; else printf '%s\n' "$line" > "$(cron_file "$1")"; fi
}

remove_instances() {
  local instance unit units file
  for instance in "${instances[@]}"; do
    units="$(instance_units "$instance" | tac)"
    run rm -f "$(cron_file "$instance")"
    while read -r unit; do run systemctl disable --now "$unit"; done <<< "$units"
  done
  ((!DRY_RUN)) || return 0
  if [[ -n "$(find "$UNIT_DIR" -path '*.wants/cointmu-*@*' -print -quit)" ]]; then return; fi
  for file in "$MAINNET_DIR"/host/units/*; do rm -f -- "${UNIT_DIR:?}/$(basename "$file")"; done
  systemctl daemon-reload
}

# start.sh --rehearsal records both datadirs, and the identities of both pairs.
adopt_ready() {
  local instance role
  for instance in "${REHEARSAL_INSTANCES[@]}"; do
    pos_load "$instance"
    for role in $pos_roles; do pos_running "$role" || die "$(pos_name "$role") does not run: start.sh --rehearsal first"; done
    ! has_role geth || [[ -d "$pos_geth_dir" ]] || die "no datadir recorded for $pos_geth_name: run start.sh --rehearsal again"
    [[ -n "$(peer_field peer_id)" ]] || die "no peer identity in $pos_peers_dir: run start.sh --rehearsal again"
  done
}

adopt_instance() {
  local role unit units
  pos_load "$1"
  run install -d -m 750 "$pos_state_dir"
  if ((!DRY_RUN)); then
    throwaway_address > "$pos_state_dir/fee-recipient"
    touch "$(vc_started_file)" # its slashing DB exists since start.sh
  fi
  for role in vc bn geth; do
    ! has_role "$role" || run docker stop -t "$EL_STOP_SECONDS" "$(pos_name "$role")" > /dev/null
  done
  units="$(instance_units "$1")"
  while read -r unit; do run systemctl enable --now "$unit"; done <<< "$units"
  install_alert "$1"
}

case "$action" in
  install) step install-units install_units ;;
  alert)
    [[ ${#instances[@]} == 1 ]] || die "$USAGE"
    pos_load "${instances[0]}" # refuses an unknown name
    install_alert "${instances[0]}"
    ;;
  remove)
    [[ ${#instances[@]} -gt 0 ]] || die "$USAGE"
    step remove-units remove_instances
    ;;
  adopt)
    ((rehearsal)) || die "$USAGE"
    require_rehearsal_host
    ((DRY_RUN)) || step adopt-ready adopt_ready
    step install-units install_units
    for instance in "${REHEARSAL_INSTANCES[@]}"; do step "adopt-$instance" adopt_instance "$instance"; done
    ;;
  *) die "$USAGE" ;;
esac
