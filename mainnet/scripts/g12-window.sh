#!/usr/bin/env bash
# Gate G12 (migration plan section 5): one outside, keyless Nimbus syncs through ONE rehearsal
# beacon node. REHEARSAL ONLY: refuses on any other host.
#   g12-window.sh [--dry-run] open    refuses unless the rehearsal is isolated and finalized past
#                                     Osaka (E+2) and past the first sync committee period, at
#                                     least 14 h after genesis; bn-b must custody 128 groups since then. Restarts bn-b with a
#                                     host-IP ENR, then opens its P2P port to G12_TEST_MACHINE
#                                     (host.env) only, and writes R_G12_BUNDLE (public chain config)
#   g12-window.sh check               the rules, and every beacon peer: bn, bn-b, one test machine
#   g12-window.sh [--dry-run] close   deletes the rules first, restarts bn-b on loopback and checks
#                                     the full isolation again. Safe to repeat
# A failed `open` closes the window again. While it is open every other rehearsal script refuses.
# The beacon API stays on loopback: the test machine reads it through an SSH tunnel.
# On the test machine: test-machine/g12-nimbus.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-beacon.sh"
source "$(dirname "$0")/lib-pos.sh"

readonly CUSTODY_GROUPS=128
# For the whole first sync committee period Lighthouse v8.3.3 serves a light client update that Nimbus
# refuses at start (Rehearsal 1), so the checkpoint must be from the second period or later.
readonly EPOCHS_PER_SYNC_COMMITTEE_PERIOD=256
readonly MIN_HOURS_AFTER_GENESIS=14
readonly SECONDS_PER_HOUR=3600
readonly BN_CONTAINER="${R_CONTAINER_PREFIX}bn-b"
readonly FW="$MAINNET_DIR/host/rehearsal-fw.sh"
# The freeze's nftables table (host/p2p-fw.sh --rehearsal) also drops what bn-b answers the test machine.
readonly FREEZE_FW="$MAINNET_DIR/host/p2p-fw.sh"
readonly FREEZE_TABLE=cmu_p2p_rehearsal

action=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    open | check | close) action="$arg" ;;
    *) die "usage: $0 [--dry-run] open|check|close" ;;
  esac
done
[[ -n "$action" ]] || die "usage: $0 [--dry-run] open|check|close"
require_root
require_rehearsal_identity
start_run_log "$REHEARSAL_LOG_DIR"
pos_load r-b

fw() { if ((DRY_RUN)); then "$FW" --dry-run "$@"; else "$FW" "$@"; fi; }

# The table is missing before the freeze and after a reboot: then $FW alone isolates the rehearsal.
freeze_table_loaded() { nft list table inet "$FREEZE_TABLE" > /dev/null 2>&1; }

# allow_answers <test machine> : bn-b's port may answer that one address. Everything else stays dropped.
allow_answers() {
  freeze_table_loaded || return 0
  run nft insert rule inet "$FREEZE_TABLE" p2p_out ip daddr "$1" meta l4proto '{ tcp, udp }' th sport "$R_BN2_P2P_PORT" accept
}

# restore_freeze_table : `apply` loads the table as the freeze made it, and checks it.
restore_freeze_table() {
  freeze_table_loaded || return 0
  if ((DRY_RUN)); then "$FREEZE_FW" --rehearsal --dry-run apply; else "$FREEZE_FW" --rehearsal apply; fi
}

# The production node's peers and boot nodes are the other 1912 servers: never one of those.
refuse_production_address() {
  local file own
  is_host_ipv4 "$G12_TEST_MACHINE" || die "G12_TEST_MACHINE='$G12_TEST_MACHINE' is not one IPv4 host address"
  own="$(ip -4 -o addr show | awk '{ sub("/.*", "", $4); print $4 }')"
  ! grep -qxF -- "$G12_TEST_MACHINE" <<< "$own" || die "G12_TEST_MACHINE is an address of this host"
  while IFS= read -r -d '' file; do
    ! grep -qwF -- "$G12_TEST_MACHINE" "$file" ||
      die "G12_TEST_MACHINE is a 1912 server: production peer in $file"
  done < <(find "$PROD_DIR" -maxdepth 3 -type f \( -name 'static-nodes.json' -o -name 'trusted-nodes.json' -o -name 'start-*.sh' \) -print0)
}

past_first_sync_period() {
  local final genesis_time
  final="$(finalized_epoch "$bn2_url")" genesis_time="$(pin genesis_time)"
  ((final >= EPOCHS_PER_SYNC_COMMITTEE_PERIOD)) ||
    die "finalized epoch $final is in the first sync committee period (needs $EPOCHS_PER_SYNC_COMMITTEE_PERIOD): open at least $MIN_HOURS_AFTER_GENESIS h after genesis"
  (($(date +%s) >= genesis_time + MIN_HOURS_AFTER_GENESIS * SECONDS_PER_HOUR)) ||
    die "open at least $MIN_HOURS_AFTER_GENESIS h after genesis ($(date -u -d "@$genesis_time" +%FT%TZ))"
}

past_osaka() {
  local osaka final
  osaka="$(pin osaka_epoch)"
  final="$(finalized_epoch "$bn2_url")"
  ((final > osaka)) || die "finalized epoch $final is not past Osaka (epoch $osaka): wait, then re-run"
  log "finalized epoch $final, Osaka at epoch $osaka"
}

# Column sidecars exist from Osaka (Fulu) on, and Lighthouse reports no earlier slot than that.
check_custody() {
  local info count slot osaka osaka_slot
  osaka="$(pin osaka_epoch)"
  osaka_slot=$((osaka * SLOTS_PER_EPOCH))
  info="$(bn_get "$bn2_url" /lighthouse/custody/info)" || die "bn-b does not answer /lighthouse/custody/info"
  count="$(json_get custody_group_count <<< "$info")" slot="$(json_get earliest_custodied_data_column_slot <<< "$info")"
  [[ "$count" == "$CUSTODY_GROUPS" ]] && ((slot <= osaka_slot)) ||
    die "bn-b custodies $count groups from slot $slot, needs $CUSTODY_GROUPS from slot $osaka_slot (G12, plan 4.7 item 7)"
  log "bn-b custodies $count groups from slot $slot"
}

# restart_bn2 loopback | <host IPv4> : bn-b's unit always starts it on loopback. While the window is open
# the unit is stopped and bn-b is a plain container; `close` hands it back.
restart_bn2() {
  if pos_unit_enabled bn; then pos_service stop bn; fi
  run docker stop -t "$CL_STOP_TIMEOUT_SECONDS" "$BN_CONTAINER" > /dev/null
  if [[ "$1" == loopback ]] && pos_unit_enabled bn; then
    pos_service start bn
    # The unit has no boot node: do not wait for the peers timer.
    ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn-b's trusted peers" "$MAINNET_DIR/host/pos-peers.sh" r-b
  else
    start_bn2 "$1"
  fi
  ((DRY_RUN)) || wait_until "$WAIT_SECONDS" "$POLL_SECONDS" "bn-b API" bn_up "$bn2_url"
}

check_public_enr() {
  bn_get "$bn2_url" /eth/v1/node/identity | python3 -I "$PY_DIR/enr.py" check --ip "$1" --port "$R_BN2_P2P_PORT" ||
    die "bn-b's ENR does not carry this host's address and port $R_BN2_P2P_PORT for TCP and UDP"
}

write_bundle() {
  local files=(config.yaml genesis.ssz deploy_block.txt deposit_contract_block.txt)
  run tar -C "$CC_DIR" -czf "$R_G12_BUNDLE" "${files[@]}"
  run chmod 644 "$R_G12_BUNDLE"
}

open_window() {
  local host_ip
  host_ip="$(ip -4 route get "$G12_TEST_MACHINE" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  is_host_ipv4 "$host_ip" || die "no route from this host to the test machine"
  run touch "$G12_MARKER"
  step restart-bn-b restart_bn2 "$host_ip"
  if ((!DRY_RUN)); then
    step bns-peered wait_bns_peered
    step check-enr check_public_enr "$host_ip"
    step check-custody check_custody
  fi
  step firewall-open fw g12-open "$G12_TEST_MACHINE"
  step freeze-table-open allow_answers "$G12_TEST_MACHINE"
  ((DRY_RUN)) || step firewall-check fw g12-check "$G12_TEST_MACHINE"
  step bundle write_bundle
}

# delete_rules : also for an address that host.env no longer holds, `apply` restores both chains.
delete_rules() {
  if is_host_ipv4 "${G12_TEST_MACHINE:-}"; then fw g12-close "$G12_TEST_MACHINE"; fi
  ((DRY_RUN)) && return
  "$FW" check || { "$FW" apply && "$FW" check; }
}

still_isolated() {
  require_rehearsal_host
  wait_bns_peered
  "$FW" check
  if freeze_table_loaded; then "$FREEZE_FW" --rehearsal check; fi
}

close_window() {
  step firewall-close delete_rules
  step freeze-table-close restore_freeze_table
  step restart-bn-b restart_bn2 loopback
  run rm -f "$G12_MARKER" "$R_G12_BUNDLE"
  ((DRY_RUN)) || step isolation-check still_isolated
}

on_open_failed() {
  local status=$?
  ((status != 0)) || return 0
  trap - EXIT
  log "open failed: closing the window again"
  close_window
  exit "$status"
}

case "$action" in
  open)
    require_rehearsal_host
    require_set G12_TEST_MACHINE PROD_DIR
    refuse_production_address
    if ((DRY_RUN)) && ! r_running bn-b; then
      log "DRY-RUN: bn-b does not run yet (start.sh starts it); going on without its finality and custody"
    else
      r_running bn && r_running bn-b || die "bn and bn-b must run (start.sh)"
      step isolated-before still_isolated
      step past-osaka past_osaka
      step past-first-sync-period past_first_sync_period
      step check-custody check_custody
    fi
    ((DRY_RUN)) || trap on_open_failed EXIT
    open_window
    trap - EXIT
    ((!DRY_RUN)) || { log "DRY-RUN: nothing opened"; exit 0; }
    log "G12 window OPEN for $G12_TEST_MACHINE. On the test machine run test-machine/g12-nimbus.sh, then here: $0 close"
    ;;
  check)
    require_set G12_TEST_MACHINE
    [[ -e "$G12_MARKER" ]] || die "the G12 window is not open"
    step firewall-check fw g12-check "$G12_TEST_MACHINE"
    step peers check_bn_peers "$G12_TEST_MACHINE"
    log "bn-b peers: $(peer_count "$bn2_url"), all allowed (bn and at most one test machine)"
    ;;
  close)
    close_window
    ((!DRY_RUN)) || { log "DRY-RUN: nothing changed"; exit 0; }
    log "G12 window closed: bn-b on loopback, firewall and isolation re-checked"
    ;;
esac
