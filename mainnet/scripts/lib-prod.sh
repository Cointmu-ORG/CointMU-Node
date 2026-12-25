#!/usr/bin/env bash
# The old PoW nodes under PM2 of PROD_USER: used by the freeze and the rollback. Source it after
# lib.sh; do not run it.

# geth needs up to a minute to write its state to disk; PM2 kills it when this time is over.
readonly MIN_KILL_TIMEOUT_MS=60000
readonly STOP_LOG_WAIT_SECONDS=10

# attach <datadir> <javascript without single quotes> : over the local IPC of that geth process.
attach() { as_prod "'$PROD_GETH_BIN' attach --exec '$2' '$PROD_DIR/$1/geth.ipc'"; }

is_online() { [[ " $(prod_apps) " == *" $1=online "* ]]; }

# prod_app_field <app> <pm2_env field> : fails when PM2 does not know the app or the field.
prod_app_field() {
  as_prod 'pm2 jlist' 2> /dev/null | python3 -I -c '
import json, sys
print(next(a["pm2_env"][sys.argv[2]] for a in json.load(sys.stdin) if a["name"] == sys.argv[1]))' "$1" "$2" 2> /dev/null
}

# require_stop_time <app> : PM2 gives this app enough time to stop.
require_stop_time() {
  local timeout
  [[ $EUID -eq 0 ]] || ((!DRY_RUN)) || return 0 # --dry-run without root cannot become PROD_USER
  timeout="$(prod_app_field "$1" kill_timeout)" || die "PM2 of $PROD_USER does not tell kill_timeout of $1"
  ((timeout >= MIN_KILL_TIMEOUT_MS)) || die "PM2 kills $1 after $timeout ms: set kill_timeout to $MIN_KILL_TIMEOUT_MS or more"
}

stopped_cleanly() { grep -q "Blockchain stopped" < <(tail -c "+$(($2 + 1))" "$1"); }

# stop_prod_app <app> : stops this app only, and fails unless geth logged a clean stop. Not the kit's
# soft-shutdown.sh: srv-a's ignores its arguments and always stops the node and the miner together.
stop_prod_app() {
  local status error_log offset
  status="$(prod_app_field "$1" status)" || die "PM2 of $PROD_USER does not know $1"
  [[ "$status" == online ]] || { log "$1 is $status already"; return 0; }
  require_stop_time "$1"
  error_log="$(prod_app_field "$1" pm_err_log_path)"
  offset="$(stat -c %s "$error_log")"
  as_prod "pm2 stop '$1' > /dev/null"
  wait_until "$STOP_LOG_WAIT_SECONDS" 1 "'Blockchain stopped' in the log of $1" stopped_cleanly "$error_log" "$offset"
}
