#!/usr/bin/env bash
# Preflight on one server, every run (migration plan 4.1). Read-only: changes nothing, so
# --dry-run is the same as a normal run. Exit 1 when any check FAILs.
#   preflight.sh [--dry-run] [--rehearsal] [--after-freeze] [--pos] [--after-genesis]
#     --rehearsal      srv-c rehearsal host: the rehearsal guard, its disk factor, the pinned images
#                      and its firewall (once rehearsal-setup.sh applied it)
#     --after-freeze   the P2P firewall must be on; the keyless-sender guard no longer runs (plan 4.2)
#     --pos            before the PoS stack starts on a frozen server: Docker, images, memory, free ports,
#                      no old geth. The checks of the old node and the tools of the freeze are past
#     --after-genesis  the alert cron must be installed and fresh (plan 4.7)
set -euo pipefail
source "$(dirname "$0")/lib.sh"
source "$(dirname "$0")/lib-ntp.sh"

readonly GETH110_VERSION=1.10.26-stable
readonly MAX_HOST_NTP_AGE_S=86400
# Rehearsal 1 (Dec 22) is the only run allowed without a UPS reading (plan 4.1): UPS_OVERRIDE is
# refused after this UTC day, so Rehearsal 2 and the migration cannot use it.
readonly UPS_OVERRIDE_LAST_DAY=2026-12-23
readonly PROD_DISK_FACTOR=2.5
# srv-b had 6 GiB (plan D16); the kernel shows a little less than the configured 8 GiB.
readonly MIN_POS_MEMORY_KIB=$((7 * 1024 * 1024 + 768 * 1024))
readonly ALERT_CRON=/etc/cron.d/cointmu-mainnet-alert
readonly ALERT_STATE_DIR=/var/lib/cointmu-mainnet-alert
readonly ALERT_MAX_AGE_MIN=10

rehearsal=0 after_freeze=0 pos=0 after_genesis=0 fails=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    --after-freeze) after_freeze=1 ;;
    --pos) pos=1 after_freeze=1 ;;
    --after-genesis) after_genesis=1 ;;
    *) die "usage: $0 [--dry-run] [--rehearsal] [--after-freeze] [--pos] [--after-genesis]" ;;
  esac
done
require_set PROD_USER PROD_PATH PROD_DIR PROD_NODE_APP PROD_NODE_DATADIR PROD_GETH_BIN
((rehearsal)) && { require_root; require_rehearsal_host; }

ok() { log "OK   $*"; }
fail() { log "FAIL $*"; fails=$((fails + 1)); }
warn() { log "WARN $*"; }

# A container runs on the Proxmox host's clock and usually cannot read an offset. HOST_NTP in
# host.env carries the host's state, "yes <offset_s> <UTC time read>", read there by a maintainer
# with `chronyc -c tracking` before the run; it counts for 24 h.
check_host_ntp() {
  local synced="" offset="" at="" at_s
  read -r synced offset at <<< "${HOST_NTP:-}"
  [[ -n "$at" ]] || {
    fail "NTP: container without its own clock source; set HOST_NTP=\"yes <offset_s> <UTC time>\" in host.env from 'chronyc -c tracking' on the Proxmox host"
    return
  }
  at_s="$(date -u -d "$at" +%s 2> /dev/null)" || { fail "NTP: HOST_NTP time '$at' is not a date"; return; }
  (($(date -u +%s) - at_s <= MAX_HOST_NTP_AGE_S && at_s <= $(date -u +%s))) ||
    { fail "NTP: HOST_NTP was read at $at, not within the last 24 h: read the Proxmox host again"; return; }
  [[ "$synced" == yes ]] || { fail "NTP: the Proxmox host is not synchronized (HOST_NTP='$HOST_NTP')"; return; }
  offset_within_limit "$offset" ||
    { fail "NTP: the Proxmox host's offset '${offset}' s is not within ${MAX_NTP_OFFSET_S}s (HOST_NTP)"; return; }
  ok "NTP: container on the Proxmox host's clock, synchronized, offset ${offset}s (HOST_NTP, read $at)"
}

check_ntp() {
  local synced offset
  offset="$(ntp_offset_s)"
  if [[ -z "$offset" ]]; then
    if systemd-detect-virt --container --quiet 2> /dev/null; then check_host_ntp; else
      fail "NTP offset unknown: neither chronyc nor timesyncd answers; enable one of them"; fi
    return
  fi
  synced="$(timedatectl show -p NTPSynchronized --value 2> /dev/null || true)"
  [[ "$synced" == yes ]] || { fail "NTP not synchronized (timedatectl NTPSynchronized=$synced)"; return; }
  if offset_within_limit "$offset"; then ok "NTP synchronized, offset ${offset}s"; else
    fail "NTP offset ${offset}s exceeds ${MAX_NTP_OFFSET_S}s"; fi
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
  status="$(prod_apps || true)"
  [[ " $status " == *" $PROD_NODE_APP=online "* ]] && ok "PM2: $status" || fail "PM2: $PROD_NODE_APP not online ($status)"
}

# UPS state from the Proxmox host's NUT server over the network (UPS_NAME=<ups>@<host>, NUT client
# only in the guest), or UPS_OVERRIDE where the host has no NUT yet: Rehearsal 1 on srv-c only.
check_ups_state() {
  local ups_status
  if [[ -n "${UPS_OVERRIDE:-}" ]]; then
    if [[ "$SERVER_LABEL" == "$REHEARSAL_LABEL" && ! "$(date -u +%F)" > "$UPS_OVERRIDE_LAST_DAY" ]]; then
      warn "UPS NOT CHECKED: UPS_OVERRIDE='$UPS_OVERRIDE' (host.env). Allowed for Rehearsal 1 on $REHEARSAL_LABEL until $UPS_OVERRIDE_LAST_DAY only; never for Rehearsal 2 or the migration"
    else
      fail "UPS_OVERRIDE is set, but it is allowed only for Rehearsal 1 on $REHEARSAL_LABEL until $UPS_OVERRIDE_LAST_DAY: install NUT on the Proxmox host, set UPS_NAME and remove UPS_OVERRIDE"
    fi
    return
  fi
  command -v upsc > /dev/null || { fail "UPS: upsc missing: install the NUT client only (apt install nut-client)"; return; }
  ups_status="$(upsc "${UPS_NAME:-}" ups.status 2> /dev/null || true)"
  if [[ "$ups_status" == OL* ]]; then ok "UPS ${UPS_NAME} on line ($ups_status)"; else
    fail "UPS: upsc '${UPS_NAME:-}' gives '$ups_status' (need OL; UPS_NAME=<ups>@<Proxmox host> in host.env, and upsd there must listen on the LAN)"
  fi
}

check_ups() {
  check_ups_state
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
  # Until freeze step 3 outside nodes must still connect.
  if ((!after_freeze)); then ok "P2P firewall: due at freeze step 3, checked with --after-freeze"
  elif "$MAINNET_DIR/host/p2p-fw.sh" check > /dev/null 2>&1; then ok "P2P firewall in place"
  else fail "P2P firewall missing or wrong (host/p2p-fw.sh check)"; fi
}

check_images() {
  local image missing=""
  command -v docker > /dev/null || { fail "docker not installed"; return; }
  for image in "$GETH110_IMAGE" "$GETH_IMAGE" "$LIGHTHOUSE_IMAGE" "$GENESIS_IMAGE" "$FOUNDRY_IMAGE"; do
    docker image inspect "$image" > /dev/null 2>&1 || missing+=" ${image%@*}"
  done
  [[ -z "$missing" ]] && ok "pinned images present" || ok "pinned images to pull by rehearsal-setup.sh:$missing"
}

# What the freeze and the backup need on every server.
check_tools() {
  local tool
  for tool in nft zstd rsync unshare ip; do
    command -v "$tool" > /dev/null && ok "$tool installed" || fail "$tool missing: install its package (nftables, zstd, rsync, util-linux, iproute2)"
  done
}

check_pos_host() {
  local port memory_kib listeners
  # shellcheck source=../config/pos.env
  source "$CONFIG_DIR/pos.env"
  if "$MAINNET_DIR/host/install-docker.sh" --check > /dev/null 2>&1; then ok "Docker at the pinned version"
  else fail "Docker is missing or not as pinned: host/install-docker.sh --check"; fi
  # Docker in a Proxmox container (srv-b) can be installed and still refuse to start any container.
  if docker run --rm --network host "$GETH_IMAGE" version > /dev/null 2>&1; then ok "a pinned container runs"
  else fail "docker cannot run the pinned geth image (pull it first; on srv-b see mainnet/README.md)"; fi
  if docker image inspect "$LIGHTHOUSE_IMAGE" > /dev/null 2>&1; then ok "Lighthouse image present"; else fail "docker pull $LIGHTHOUSE_IMAGE first"; fi
  ! pgrep -u "$PROD_USER" -x geth > /dev/null && ok "no old geth runs" || fail "the old geth runs"
  memory_kib="$(sed -n 's/^MemTotal: *\([0-9]*\) kB$/\1/p' /proc/meminfo)"
  ((memory_kib >= MIN_POS_MEMORY_KIB)) && ok "memory $((memory_kib / 1024)) MiB" || fail "memory $((memory_kib / 1024)) MiB, need 8 GiB"
  # On a repeated run the stack itself holds its ports.
  systemctl is-active --quiet cointmu-geth@mainnet.service && return
  listeners="$(ss -Hltnu | awk '{ print $5 }')"
  for port in "$POS_GETH_HTTP_PORT" "$POS_GETH_AUTH_PORT" "$POS_GETH_P2P_PORT" "$POS_BN_HTTP_PORT" "$POS_BN_P2P_PORT" "$POS_VC_HTTP_PORT"; do
    ! grep -qE ":$port\$" <<< "$listeners" || fail "port $port is taken (config/pos.env)"
  done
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
((pos)) || check_geth
check_ups
check_firewall
((rehearsal)) && check_images
((rehearsal || pos)) || check_tools
((!pos)) || check_pos_host
((after_freeze)) || check_guard
((after_genesis)) && check_alert_cron
((fails == 0)) || die "preflight: $fails check(s) FAILED"
log "preflight: all checks OK"
