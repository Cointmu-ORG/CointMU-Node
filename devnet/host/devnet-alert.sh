#!/usr/bin/env bash
# Devnet health alert, run every 5 minutes by cron (host/cointmu-devnet-alert.cron). It alerts when:
#   head-stuck        geth's head did not move since the last run, or geth does not answer;
#   exited:<name>     a devnet container has exited (one-shot init/prep/setup containers excepted);
#   geth-nimbus-lag   geth-nimbus is more than GETH_NIMBUS_MAX_LAG blocks behind geth, so it could
#                     not refill a rewound geth.
# Each alert is sent once when it starts and once when it clears, to syslog (tag
# cointmu-devnet-alert) and, when $SECRETS_DIR/alert-webhook-url exists, as a JSON POST
# {"content": "..."} to that URL (Discord-compatible).
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
require_root

readonly STATE_DIR=/var/lib/cointmu-devnet-alert
readonly WEBHOOK_FILE="$SECRETS_DIR/alert-webhook-url"
readonly GETH_NIMBUS_MAX_LAG=64
readonly WEBHOOK_TIMEOUT_SECONDS=10
# Containers that exit by design after doing their one job.
readonly ONE_SHOT_RE='-(init|prep|genesis)-[0-9]+$'
install -d -m 700 "$STATE_DIR"

notify() {
  logger -t cointmu-devnet-alert -p user.warning -- "$1"
  [[ -s "$WEBHOOK_FILE" ]] || return 0
  python3 -c 'import json, sys; print(json.dumps({"content": sys.argv[1]}))' "$1" |
    curl -sf -m "$WEBHOOK_TIMEOUT_SECONDS" -H 'Content-Type: application/json' --data @- \
      "$(cat "$WEBHOOK_FILE")" > /dev/null ||
    logger -t cointmu-devnet-alert -p user.err -- "webhook delivery failed"
}

# condition <key> <active: 0|1> <message> : notifies on the first active run and when it clears.
condition() {
  local flag="$STATE_DIR/active.${1//[^a-zA-Z0-9_.-]/_}"
  if [[ "$2" -eq 1 && ! -e "$flag" ]]; then
    printf '%s\n' "$3" > "$flag"
    notify "devnet ALERT: $3"
  elif [[ "$2" -eq 0 && -e "$flag" ]]; then
    notify "devnet resolved: $(cat "$flag")"
    rm -f "$flag"
  fi
}

check_head() {
  local head last_file="$STATE_DIR/head" last=""
  [[ -s "$last_file" ]] && last="$(cat "$last_file")"
  if ! head="$(rpc eth_blockNumber)"; then
    condition head-stuck 1 "geth RPC does not answer"
    return
  fi
  head=$((head))
  echo "$head" > "$last_file"
  if [[ -n "$last" && "$head" -le "$last" ]]; then
    condition head-stuck 1 "head stuck at block $head (no new block for 5 minutes)"
  else
    condition head-stuck 0 ""
  fi
}

check_containers() {
  local name status flag exited=" "
  while read -r name status; do
    [[ -z "$name" || "$name" =~ $ONE_SHOT_RE ]] && continue
    exited+="$name "
    condition "exited:$name" 1 "container $name exited ($status)"
  done < <(docker ps -a --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --filter status=exited --format '{{.Names}} {{.Status}}')
  for flag in "$STATE_DIR"/active.exited:*; do
    [[ -e "$flag" ]] || continue
    name="${flag##*/active.exited:}"
    [[ "$exited" == *" $name "* ]] || condition "exited:$name" 0 ""
  done
}

check_geth_nimbus_lag() {
  local head ours
  head="$(cat "$STATE_DIR/head" 2>/dev/null)" || return 0
  ours="$(docker exec "${COMPOSE_PROJECT_NAME}-geth-nimbus-1" \
    geth attach --exec eth.blockNumber /data/geth.ipc 2>/dev/null)" || ours=0
  if ((head - ours > GETH_NIMBUS_MAX_LAG)); then
    condition geth-nimbus-lag 1 "geth-nimbus at block $ours, geth at $head"
  else
    condition geth-nimbus-lag 0 ""
  fi
}

check_head
check_containers
check_geth_nimbus_lag
