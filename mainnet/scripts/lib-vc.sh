#!/usr/bin/env bash
# When the validator client may start (migration plan 4.6, 4.7 item 5). Source it after lib-pos.sh.
#
# It stays down (hold) when
#   - a hold file exists: an operator's, or the one written here,
#   - its last container exited 1. Lighthouse exits 1 for a doppelganger and for every other failure
#     alike, so the code alone cannot tell them apart (maintainer decision, Dec 24), or
#   - its last container's log says that a doppelganger was detected, whatever the exit code.
# After a clean stop, a kill or a power loss it starts again.
#
# Before each start it waits until this beacon node is on the pinned genesis, is synced, and has
# trusted peers on the same chain: all of them for the very first start, one afterwards, so that two
# servers can go on without the third (42 of 63). Synced matters for slashing protection: a node
# that lags reports nobody live, and the doppelganger check would pass without having looked.
# The doppelganger check itself and the slashing DB are never switched off.
# shellcheck disable=SC2154 # the pos_* values come from lib-pos.sh

readonly DOPPELGANGER_LOG='Doppelganger(s) detected'
readonly VC_FAILURE_EXIT=1
readonly VC_POLL_SECONDS=6
readonly VC_WAIT_LOG_EVERY=10

vc_hold_file() { echo "$pos_state_dir/vc.hold"; }
# Written before the first start: from then on the slashing DB must exist.
vc_started_file() { echo "$pos_vc_dir/.started"; }
vc_allow_init_file() { echo "$pos_state_dir/vc.allow-init"; }

hold_vc() {
  local file
  file="$(vc_hold_file)"
  [[ -e "$file" ]] || printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" > "$file"
}

# vc_last_failure : prints why the last container must not be followed by another, or nothing.
# Fails when Docker does not answer: not knowing is not a reason to start.
vc_last_failure() {
  local found code hits
  found="$(docker ps -a --format '{{.Names}}' --filter "name=^$pos_vc_name\$")" || return 1
  [[ -n "$found" ]] || return 0
  code="$(docker inspect -f '{{.State.ExitCode}}' "$pos_vc_name")" || return 1
  # awk reads the whole log: a reader that leaves early would end docker with SIGPIPE.
  hits="$(docker logs "$pos_vc_name" 2>&1 | awk -v text="$DOPPELGANGER_LOG" 'index($0, text) { n++ } END { print n + 0 }')" || return 1
  if ((hits > 0)); then echo "a doppelganger was detected (exit $code)"
  elif ((code == VC_FAILURE_EXIT)); then echo "the validator client failed (exit $code)"; fi
}

# vc_hold_reason : prints why the validator client must stay down, or nothing when it need not.
vc_hold_reason() {
  local file reason
  file="$(vc_hold_file)"
  if [[ ! -e "$file" ]] && ! pos_running vc; then
    reason="$(vc_last_failure)" || { log "docker does not answer about $pos_vc_name"; return 1; }
    [[ -z "$reason" ]] || hold_vc "$reason"
  fi
  [[ ! -e "$file" ]] || cat "$file"
}

# vc_peers_needed : trusted peers on our chain that this start waits for.
vc_peers_needed() {
  if [[ -e "$(vc_started_file)" || -e "$(vc_allow_init_file)" ]]; then echo 1; else echo "$pos_peers_wanted"; fi
}

# vc_missing : prints what the start still waits for, or nothing.
vc_missing() {
  local genesis syncing peers needed
  genesis="$(bn_get "$pos_bn_url" /eth/v1/beacon/genesis 2> /dev/null | json_get data.genesis_validators_root 2> /dev/null)" ||
    { echo "the beacon node does not answer"; return; }
  [[ "$genesis" == "$(pin genesis_validators_root)" ]] || { echo "the beacon node is on another genesis ($genesis)"; return; }
  syncing="$(bn_get "$pos_bn_url" /eth/v1/node/syncing | json_get data.is_syncing)" || syncing=unknown
  peers="$(peers_on_chain)" || peers=0
  needed="$(vc_peers_needed)"
  if ((peers < needed)); then echo "$peers of $needed trusted peer(s) on our chain"
  elif [[ "$syncing" != false ]]; then echo "the beacon node is syncing"; fi
}

wait_vc_ready() {
  local missing polls=0
  while missing="$(vc_missing)" && [[ -n "$missing" ]]; do
    ((polls % VC_WAIT_LOG_EVERY)) || log "validator client waits: $missing"
    polls=$((polls + 1))
    sleep "$VC_POLL_SECONDS"
  done
  [[ -z "$missing" ]]
}

# forget_failed_first_start : the container of the first start never ran, so there is no slashing DB. Before
# genesis nothing can have been signed: it is still the first start.
forget_failed_first_start() {
  (($(date +%s) < $(pin genesis_time))) && [[ ! -e "$pos_vc_dir/validators/slashing_protection.sqlite" ]] || return 0
  rm -f "$(vc_started_file)"
}

# vc_first_start_allowed : without a slashing DB of its own, a client may only start before genesis,
# when these keys cannot have signed anything. Later a lost datadir looks the same as a first start.
vc_first_start_allowed() { (($(date +%s) < $(pin genesis_time))) || [[ -e "$(vc_allow_init_file)" ]]; }
