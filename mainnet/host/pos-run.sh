#!/usr/bin/env bash
# What the systemd units of the PoS stack run (host/units/). One container in the foreground, so the
# unit ends with the container's own exit code.
#   pos-run.sh <instance> geth|bn|vc          starts it; vc first passes scripts/lib-vc.sh
#   pos-run.sh <instance> geth|bn|vc --stop   the unit's ExecStop: a clean stop, with time for it
# Exit 1 means that the container itself exited 1. This script's own failures exit 75 (try again),
# and a validator client that must stay down exits 78 (the unit does not retry).
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"
source "$(dirname "$0")/../scripts/lib-vc.sh"

readonly EXIT_RETRY=75
readonly EXIT_HELD=78
trap 'status=$?; ((status != 1)) || exit "$EXIT_RETRY"' EXIT

[[ $# == 2 || ($# == 3 && "$3" == --stop) ]] || die "usage: $0 <instance> geth|bn|vc [--stop]"
require_root
role="$2"
pos_load "$1"
has_role "$role" || die "instance $1 has no '$role'"
name="$(pos_name "$role")"

if [[ "${3:-}" == --stop ]]; then
  declare -A stop_seconds=([geth]=$EL_STOP_SECONDS [bn]=$CL_STOP_SECONDS [vc]=$VC_STOP_SECONDS)
  ! pos_running "$role" || docker stop -t "${stop_seconds[$role]}" "$name" > /dev/null
  exit 0
fi

# start_container <image> <stop seconds> <docker args>... -- <container args>... : replaces this process.
start_container() {
  local image="$1" stop="$2" docker_args=() owner
  shift 2
  while [[ "$1" != -- ]]; do docker_args+=("$1"); shift; done
  shift
  owner="$(pos_owner "$role")"
  # The last container is kept until here: its exit code and log decide whether vc may start.
  docker rm "$name" > /dev/null 2>&1 || true
  exec docker run --name "$name" --user "$owner" --network host --restart no --stop-timeout "$stop" \
    --log-opt max-size=50m --log-opt max-file=5 "${docker_args[@]}" "$image" "$@"
}

stay_down_if_held() {
  local reason
  reason="$(vc_hold_reason)"
  [[ -n "$reason" ]] || return 0
  log "HELD: the validator client stays down: $reason (host/pos-vc.sh)"
  exit "$EXIT_HELD"
}

start_vc() {
  local list args init=()
  stay_down_if_held
  forget_failed_first_start
  if [[ ! -e "$(vc_started_file)" ]]; then
    vc_first_start_allowed || hold_vc "first start after genesis: a maintainer decides"
    stay_down_if_held
    init=(--init-slashing-protection)
  fi
  wait_vc_ready
  stay_down_if_held # someone may have asked for it during the wait
  list="$(vc_args "${init[@]}")"
  mapfile -t args <<< "$list"
  touch "$(vc_started_file)"
  rm -f "$(vc_allow_init_file)"
  start_container "$LIGHTHOUSE_IMAGE" "$VC_STOP_SECONDS" -v "$pos_vc_dir:/data" -v "$pos_cc_dir:/cc:ro" -- "${args[@]}"
}

# A reboot of srv-c loses the rehearsal's iptables rules, and its containers must never run without them.
# Several units start at once: one of them applies the rules.
isolate_rehearsal() {
  local fw="$MAINNET_DIR/host/rehearsal-fw.sh"
  require_rehearsal_identity
  exec 9> /run/lock/cointmu-rehearsal-fw
  flock 9
  "$fw" check > /dev/null 2>&1 || { "$fw" apply && "$fw" check; } || die "the rehearsal is not isolated: $name does not start"
  exec 9>&-
}

! pos_running "$role" || die "$name runs already, outside this unit: stop it first"
[[ "$pos_instance" == mainnet ]] || isolate_rehearsal
case "$role" in
  geth)
    list="$(geth_args)"
    mapfile -t args <<< "$list"
    start_container "$GETH_IMAGE" "$EL_STOP_SECONDS" -v "$pos_geth_dir:/data" -v "$pos_jwt:/secrets/jwt.hex:ro" -- "${args[@]}"
    ;;
  bn)
    list="$(bn_args)"
    mapfile -t args <<< "$list"
    start_container "$LIGHTHOUSE_IMAGE" "$CL_STOP_SECONDS" -v "$pos_bn_dir:/data" -v "$pos_cc_dir:/cc:ro" \
      -v "$pos_jwt:/secrets/jwt.hex:ro" -- "${args[@]}"
    ;;
  vc) start_vc ;;
esac
