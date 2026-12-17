#!/usr/bin/env bash
# Preflight on one server, every run (migration plan 4.1). Read-only: changes nothing, so
# --dry-run is the same as a normal run. Exit 1 when any check FAILs.
#   preflight.sh [--dry-run] [--rehearsal] [--after-freeze] [--after-genesis]
#     --rehearsal      srv-c rehearsal host: the rehearsal guard, its disk factor, the pinned images
#                      and its firewall (once rehearsal-setup.sh applied it)
#     --after-freeze   the keyless-sender guard no longer runs (plan 4.2 step 1)
#     --after-genesis  the alert cron must be installed and fresh (plan 4.7)
set -euo pipefail
source "$(dirname "$0")/lib.sh"

readonly GETH110_VERSION=1.10.26-stable
readonly MAX_NTP_OFFSET_S=0.1
readonly PROD_DISK_FACTOR=2.5
readonly ALERT_CRON=/etc/cron.d/cointmu-mainnet-alert
readonly ALERT_STATE_DIR=/var/lib/cointmu-mainnet-alert
readonly ALERT_MAX_AGE_MIN=10

rehearsal=0 after_freeze=0 after_genesis=0 fails=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    --after-freeze) after_freeze=1 ;;
    --after-genesis) after_genesis=1 ;;
    *) die "usage: $0 [--dry-run] [--rehearsal] [--after-freeze] [--after-genesis]" ;;
  esac
done
require_set PROD_USER PROD_DIR PROD_NODE_APP PROD_NODE_DATADIR PROD_GETH_BIN
((rehearsal)) && { require_root; require_rehearsal_host; }

ok() { log "OK   $*"; }
fail() { log "FAIL $*"; fails=$((fails + 1)); }

ntp_offset_s() {
  if command -v chronyc > /dev/null; then
    chronyc -c tracking | cut -d, -f5
  else
    timedatectl timesync-status 2> /dev/null | sed -n 's/^ *Offset: *\([-+0-9.]*\)\(us\|ms\|s\)$/\1 \2/p' |
      awk '{ f = ($2 == "us") ? 1e-6 : ($2 == "ms") ? 1e-3 : 1; print $1 * f }'
  fi
}

check_ntp() {
  local synced offset
  synced="$(timedatectl show -p NTPSynchronized --value 2> /dev/null || true)"
  [[ "$synced" == yes ]] || { fail "NTP not synchronized (timedatectl NTPSynchronized=$synced)"; return; }
  offset="$(ntp_offset_s || true)"
  [[ -n "$offset" ]] || { fail "NTP offset unknown (no chronyc, no timesync-status)"; return; }
  if awk -v o="$offset" -v m="$MAX_NTP_OFFSET_S" 'BEGIN { exit !(o < m && -o < m) }'; then
    ok "NTP synchronized, offset ${offset}s"
  else
    fail "NTP offset ${offset}s exceeds ${MAX_NTP_OFFSET_S}s"
  fi
}

check_disk() {
  local factor="$PROD_DISK_FACTOR" target="$PROD_DIR" used free need
  ((rehearsal)) && factor="$R_DISK_FACTOR" target="$(dirname "$REHEARSAL_DIR")"
  used="$(du -sb "$PROD_DIR/$PROD_NODE_DATADIR" | cut -f1)"
  free="$(df -B1 --output=avail "$target" | tail -1 | tr -dc 0-9)"
  need="$(awk -v u="$used" -v f="$factor" 'BEGIN { printf "%.0f", u * f }')"
  if ((free >= need)); then ok "disk: $free bytes free on $target >= $factor x datadir ($used)"; else
    fail "disk: $free bytes free on $target < $factor x datadir ($used) = $need"; fi
}

check_geth() {
  local version status
  version="$("$PROD_GETH_BIN" version 2> /dev/null | sed -n 's/^Version: //p' || true)"
  [[ "$version" == "$GETH110_VERSION" ]] && ok "production geth $version" ||
    fail "production geth is '$version', expected $GETH110_VERSION ($PROD_GETH_BIN)"
  status="$(runuser -u "$PROD_USER" -- bash -lc 'pm2 jlist' 2> /dev/null | python3 -I -c '
import json, sys
apps = {a["name"]: a["pm2_env"]["status"] for a in json.load(sys.stdin)}
print(" ".join(f"{n}={s}" for n, s in sorted(apps.items())))' || true)"
  [[ " $status " == *" $PROD_NODE_APP=online "* ]] && ok "PM2: $status" || fail "PM2: $PROD_NODE_APP not online ($status)"
}

check_ups() {
  local ups_status
  ups_status="$(upsc "${UPS_NAME:-}" ups.status 2> /dev/null || true)"
  [[ "$ups_status" == OL* ]] && ok "UPS ${UPS_NAME} on line ($ups_status)" ||
    fail "UPS: upsc '${UPS_NAME:-}' gives '$ups_status' (need OL; set UPS_NAME in host.env)"
  if [[ -n "${GUEST_SHUTDOWN_TIMEOUT_S:-}" && -n "${CLEAN_STOP_S:-}" ]] &&
    ((GUEST_SHUTDOWN_TIMEOUT_S >= CLEAN_STOP_S)); then
    ok "guest shutdown timeout ${GUEST_SHUTDOWN_TIMEOUT_S}s >= clean stop ${CLEAN_STOP_S}s"
  else
    fail "guest shutdown timeout '${GUEST_SHUTDOWN_TIMEOUT_S:-}' must be >= clean stop '${CLEAN_STOP_S:-}' (host.env)"
  fi
}

check_alert_cron() {
  [[ -f "$ALERT_CRON" ]] || { fail "alert cron $ALERT_CRON not installed"; return; }
  [[ -n "$(find "$ALERT_STATE_DIR" -maxdepth 0 -mmin "-$ALERT_MAX_AGE_MIN" 2> /dev/null)" ]] &&
    ok "alert cron ran in the last $ALERT_MAX_AGE_MIN min" || fail "alert cron has not run in $ALERT_MAX_AGE_MIN min"
}

check_firewall() {
  if ((rehearsal)); then
    if ! id "$REHEARSAL_USER" > /dev/null 2>&1; then ok "rehearsal firewall: not applied yet (rehearsal-setup.sh does it)"
    elif "$MAINNET_DIR/host/rehearsal-fw.sh" check > /dev/null 2>&1; then ok "rehearsal firewall in place"
    else fail "rehearsal firewall missing or wrong (host/rehearsal-fw.sh check)"; fi
    return
  fi
  # shortcut: the production P2P rule set comes with host/ in the Rehearsal 2 scripts; until then
  # the chain named in host.env must exist.
  [[ -n "${P2P_FW_CHAIN:-}" ]] && iptables -nL "$P2P_FW_CHAIN" > /dev/null 2>&1 &&
    ok "P2P firewall chain $P2P_FW_CHAIN present" || fail "P2P firewall chain '${P2P_FW_CHAIN:-}' missing (P2P_FW_CHAIN in host.env)"
}

check_images() {
  local image missing=""
  command -v docker > /dev/null || { fail "docker not installed"; return; }
  for image in "$GETH110_IMAGE" "$GETH_IMAGE" "$LIGHTHOUSE_IMAGE" "$GENESIS_IMAGE" "$FOUNDRY_IMAGE"; do
    docker image inspect "$image" > /dev/null 2>&1 || missing+=" ${image%@*}"
  done
  [[ -z "$missing" ]] && ok "pinned images present" || ok "pinned images to pull by rehearsal-setup.sh:$missing"
}

check_guard() {
  [[ -n "${GUARD_ENV:-}" ]] || { fail "GUARD_ENV not set in host.env: the keyless guard must report OK until the freeze"; return; }
  if GUARD_ENV="$GUARD_ENV" "$MAINNET_DIR/guard/guard-keyless.sh" --no-post > /dev/null 2>&1; then
    ok "keyless-sender guard OK"
  else
    fail "keyless-sender guard not OK: run mainnet/guard/guard-keyless.sh --no-post (plan 4.5.1)"
  fi
}

log "preflight on $SERVER_LABEL$( ((rehearsal)) && echo ' (rehearsal)')"
check_ntp
check_disk
check_geth
check_ups
check_firewall
((rehearsal)) && check_images
((after_freeze)) || check_guard
((after_genesis)) && check_alert_cron
((fails == 0)) || die "preflight: $fails check(s) FAILED"
log "preflight: all checks OK"
