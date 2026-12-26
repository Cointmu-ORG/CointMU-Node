#!/usr/bin/env bash
# Alerts of the PoS stack on this server, every 5 minutes by cron (migration plan 4.7 item 6):
#   head         geth's head did not move since the last run, or geth does not answer
#   finality     more than 2 epochs behind the head
#   validators   fewer validators live than this server carries
#   behind       the beacon node's head is far behind the clock, on two runs in a row
#   liveness     the validators check could not run, on two runs in a row
#   docker       it does not answer, so nothing is known about the containers
#   process:*    a container does not run; for the validator client also why (hold, waiting)
#   el-peers, bn-peers  fewer than the other servers
#   ntp          not synchronized, or the offset is too large
#   disk-space, disk-stall   under 10 % free; everything on this server waited for the disk too long
# One message when a condition starts and one when it clears, to syslog (tag cointmu-alert) and, when
# <secrets dir>/alert-webhook-url exists, as {"content": "..."} to that URL (Discord).
# A dead server cannot report itself: the other two then report a missing peer.
#   pos-alert.sh <instance>
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"
source "$(dirname "$0")/../scripts/lib-vc.sh"
source "$(dirname "$0")/../scripts/lib-ntp.sh"

readonly ALERT_ROOT=/var/lib/cointmu-mainnet-alert
readonly WEBHOOK_TIMEOUT_SECONDS=10
readonly DOCKER_TIMEOUT_SECONDS=10
readonly MAX_FINALITY_LAG_EPOCHS=2
readonly MAX_SLOTS_BEHIND=32 # one epoch
readonly MIN_FREE_DISK_PERCENT=10
# Share of the last 5 minutes in which every runnable task waited for the disk (kernel PSI, "full
# avg300"). shortcut: a guess until Rehearsal 2 has read it on srv-c's shared disk under load.
readonly MAX_DISK_STALL_PERCENT=50

[[ $# == 1 ]] || die "usage: $0 <instance>"
require_root
pos_load "$1"
# preflight.sh --after-genesis looks at the age of the first of the two.
alert_dir="$ALERT_ROOT"
[[ "$1" == mainnet ]] || alert_dir="$ALERT_ROOT-$1"
install -d -m 700 "$alert_dir"

notify() {
  local text="$SERVER_LABEL $pos_instance $1" url_file="$pos_secrets_dir/alert-webhook-url"
  logger -t cointmu-alert -p user.warning -- "$text"
  [[ -s "$url_file" ]] || return 0
  # The URL is a secret: on stdin it does not show in the process list.
  python3 -I -c 'import json, sys; print(json.dumps({"content": sys.argv[1]}))' "$text" > "$alert_dir/message"
  curl -sf -m "$WEBHOOK_TIMEOUT_SECONDS" -H 'Content-Type: application/json' --data "@$alert_dir/message" -o /dev/null -K - \
    <<< "url = \"$(cat "$url_file")\"" || logger -t cointmu-alert -p user.err -- "webhook delivery failed"
}

# condition <key> <message, empty when all is well> : speaks on the first bad run and when it clears.
condition() {
  local flag="$alert_dir/active.$1"
  if [[ -n "$2" && ! -e "$flag" ]]; then
    printf '%s\n' "$2" > "$flag"
    notify "ALERT: $2"
  elif [[ -z "$2" && -e "$flag" ]]; then
    notify "resolved: $(cat "$flag")"
    rm -f "$flag"
  fi
}

# lasting <key> <message, empty when all is well> : a condition that must hold on two runs in a row. A normal
# restart, which one run at most can see, stays silent.
lasting() {
  local seen="$alert_dir/seen.$1"
  if [[ -z "$2" ]]; then rm -f "$seen"; condition "$1" ""
  elif [[ -e "$seen" ]]; then condition "$1" "$2"
  else touch "$seen"; fi
}

check_processes() {
  local role reason held
  timeout "$DOCKER_TIMEOUT_SECONDS" docker ps -q > /dev/null 2>&1 || { condition docker "docker does not answer: the state of the containers is unknown"; return; }
  condition docker ""
  for role in $pos_roles; do
    if pos_running "$role"; then condition "process:$role" ""; continue; fi
    reason="$(pos_name "$role") does not run"
    if [[ "$role" == vc ]]; then
      # Also right after an exit 1 or a doppelganger, when no start has written the hold file yet.
      if ! held="$(vc_hold_reason 2> /dev/null)"; then reason+=", reason unknown: docker does not answer"
      elif [[ -n "$held" ]]; then reason+=", HELD: $held"
      elif systemctl is-active --quiet "cointmu-vc@$pos_instance"; then reason+=", waiting: $(vc_missing)"; fi
    fi
    condition "process:$role" "$reason"
  done
}

check_head() {
  local head last="" file="$alert_dir/head"
  [[ ! -s "$file" ]] || last="$(cat "$file")"
  head="$(rpc "$pos_el_url" eth_blockNumber 2> /dev/null)" || { condition head "geth does not answer"; return; }
  head=$((head))
  echo "$head" > "$file"
  if [[ -n "$last" ]] && ((head <= last)); then condition head "no new block in 5 minutes, head $head"; else condition head ""; fi
}

check_finality() {
  local head final
  head="$(head_epoch "$pos_bn_url" 2> /dev/null)" && final="$(finalized_epoch "$pos_bn_url" 2> /dev/null)" ||
    { condition finality "the beacon node does not answer"; return; }
  if ((head - final > MAX_FINALITY_LAG_EPOCHS)); then condition finality "finality is $((head - final)) epochs behind (head $head, finalized $final)"
  else condition finality ""; fi
}

# A node that catches up moves its head and finalizes, so the head and finality alerts stay silent.
check_behind() {
  local distance
  distance="$(bn_get "$pos_bn_url" /eth/v1/node/syncing | json_get data.sync_distance 2> /dev/null)" || return 0 # the finality alert covers it
  if ((distance > MAX_SLOTS_BEHIND)); then lasting behind "the beacon node is $distance slots behind the clock"; else lasting behind ""; fi
}

# own_indices : the validator indices of the keys in this client's datadir.
own_indices() {
  local ids
  ids="$(find "$pos_vc_dir/validators" -mindepth 1 -maxdepth 1 -type d -name '0x*' -printf '%f\n' | paste -sd,)"
  [[ -n "$ids" ]] || return 1
  bn_get "${pos_vc_nodes%%,*}" "/eth/v1/beacon/states/head/validators?id=$ids" |
    python3 -I -c 'import json, sys; print(*sorted(int(v["index"]) for v in json.load(sys.stdin)["data"]))'
}

check_validators() {
  local node="${pos_vc_nodes%%,*}" indices epoch live want
  epoch="$(head_epoch "$node" 2> /dev/null)" || { lasting liveness "the validators check cannot run: the beacon node does not answer"; return; }
  ((epoch > 0)) || return 0 # no epoch to ask for yet
  indices="$(own_indices 2> /dev/null)" && [[ -n "$indices" ]] ||
    { lasting liveness "the validators check cannot run: no validator index is known for this server's keys"; return; }
  # Lighthouse answers 400 for an epoch that is old by the clock: the node is behind, or no block comes.
  # shellcheck disable=SC2086 # one index per word
  live="$(live_count "$node" "$((epoch - 1))" $indices 2> /dev/null)" ||
    { lasting liveness "the validators check cannot run: no liveness for epoch $((epoch - 1))"; return; }
  lasting liveness ""
  want="$(wc -w <<< "$indices")"
  if ((live < want)); then condition validators "$live of $want validators live in epoch $((epoch - 1))"; else condition validators ""; fi
}

check_peers() {
  local el bn
  el="$(rpc "$pos_el_url" net_peerCount 2> /dev/null)" || el=0x0
  bn="$(bn_get "$pos_bn_url" /eth/v1/node/peer_count 2> /dev/null | json_get data.connected 2> /dev/null)" || bn=0
  if ((el < pos_peers_wanted)); then condition el-peers "geth has $((el)) of $pos_peers_wanted peers"; else condition el-peers ""; fi
  if ((bn < pos_peers_wanted)); then condition bn-peers "the beacon node has $bn of $pos_peers_wanted peers"; else condition bn-peers ""; fi
}

# shortcut: a container (srv-b) runs on its Proxmox host's clock and cannot read an offset, so nothing is
# said there. The Proxmox host needs its own NTP alert.
check_ntp() {
  local offset
  offset="$(ntp_offset_s)"
  if [[ -z "$offset" ]]; then
    if systemd-detect-virt --container --quiet; then return; fi
    condition ntp "the clock offset is unknown: neither chronyc nor timesyncd answers"
  elif [[ "$(timedatectl show -p NTPSynchronized --value)" != yes ]] || ! offset_within_limit "$offset"; then
    condition ntp "the clock is not synchronized (offset ${offset}s)"
  else condition ntp ""; fi
}

check_disk() {
  local used stall
  used="$(df --output=pcent "$pos_state_dir" | tail -1 | tr -dc 0-9)"
  if ((100 - used < MIN_FREE_DISK_PERCENT)); then condition disk-space "only $((100 - used)) % of the disk is free"; else condition disk-space ""; fi
  stall="$(sed -n 's/^full .*avg300=\([0-9]*\).*/\1/p' "${PSI_IO_FILE:-/proc/pressure/io}" 2> /dev/null || true)"
  if ((${stall:-0} > MAX_DISK_STALL_PERCENT)); then condition disk-stall "everything waited for the disk $stall % of the last 5 minutes"; else condition disk-stall ""; fi
}

check_processes
if has_role geth; then check_head; check_peers; fi
if (($(date +%s) >= $(pin genesis_time))); then
  if has_role bn; then check_finality; check_behind; fi
  check_validators
fi
check_ntp
check_disk
touch "$alert_dir"
