#!/usr/bin/env bash
# The validator client's hold, and copies of its slashing DB (scripts/lib-vc.sh has the rules).
#   pos-vc.sh <instance> status                 held or not, and why
#   pos-vc.sh <instance> hold <reason>          keeps it down at the next start; does not stop it
#   pos-vc.sh <instance> release <reason>       a maintainer has read the log and knows that these keys
#                                               run nowhere else: removes the hold, starts nothing
#   pos-vc.sh <instance> allow-init <reason>    the very first start, but after genesis, and these keys
#                                               have never signed: allows ONE new slashing DB. Never
#                                               for a lost or deleted slashing DB
#   pos-vc.sh <instance> backup                 a checked copy of the slashing DB (daily timer)
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"
source "$(dirname "$0")/../scripts/lib-vc.sh"

readonly BACKUPS_KEPT=14
[[ $# -ge 2 ]] || die "usage: $0 <instance> status | hold <reason> | release <reason> | allow-init <reason> | backup"
require_root
pos_load "$1"
action="$2" reason="${3:-}"

require_reason() { [[ -n "$reason" ]] || die "give a reason: it is logged"; }
record() { printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$action" "$reason" >> "$pos_state_dir/vc-decisions.log"; }

backup() {
  local out="$pos_secrets_dir/slashing-backup" old
  [[ -e "$(vc_started_file)" ]] || { log "the validator client has never started: nothing to copy"; return; }
  install -d -m 700 "$out"
  python3 -I "$PY_DIR/slashing_copy.py" "$pos_vc_dir/validators/slashing_protection.sqlite" \
    "$out/$pos_instance-$(date -u +%Y%m%dT%H%M%SZ).sqlite"
  find "$out" -maxdepth 1 -name "$pos_instance-*.sqlite" -printf '%f\n' | sort -r | tail -n "+$((BACKUPS_KEPT + 1))" |
    while read -r old; do rm -f -- "${out:?}/${old:?}"; done
}

release() {
  local held
  ! pos_running vc || die "$pos_vc_name runs: nothing to release"
  held="$(vc_hold_reason)"
  [[ -n "$held" ]] || die "not held"
  # Its exit code and log would hold the next start again.
  docker rm "$pos_vc_name" > /dev/null 2>&1 || true
  rm -f "$(vc_hold_file)"
  record
  log "released (was: $held). Start it with: systemctl start cointmu-vc@$pos_instance"
}

allow_init() {
  [[ ! -e "$(vc_started_file)" && ! -e "$pos_vc_dir/validators/slashing_protection.sqlite" ]] ||
    die "this validator client has started before: a lost slashing DB is never replaced by an empty one"
  touch "$(vc_allow_init_file)"
  rm -f "$(vc_hold_file)"
  record
}

case "$action" in
  status) held="$(vc_hold_reason)"; echo "${held:-not held}" ;;
  hold) require_reason; hold_vc "operator: $reason"; record ;;
  release) require_reason; release ;;
  allow-init) require_reason; allow_init ;;
  backup) backup ;;
  *) die "unknown action '$action'" ;;
esac
