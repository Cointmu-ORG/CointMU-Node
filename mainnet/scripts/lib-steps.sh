#!/usr/bin/env bash
# Steps that must run in order on one server: each refuses until the one before it is done. Source it
# after lib.sh; do not run it. The caller sets STEPS (the order), DONE_DIR (one marker per step) and action.
# shellcheck disable=SC2154 # action comes from the caller

require_previous_step() {
  local step previous=""
  ((DRY_RUN)) && return
  for step in "${STEPS[@]}"; do
    [[ "$step" != "$action" ]] || break
    previous="$step"
  done
  [[ -z "$previous" || -e "$DONE_DIR/$previous" ]] || die "step '$previous' is not done on this server"
}

# forget_later_steps : a repeated step makes everything after it out of date.
forget_later_steps() {
  local step later=0
  for step in "${STEPS[@]}"; do
    ((!later)) || rm -f "$DONE_DIR/$step"
    [[ "$step" != "$action" ]] || later=1
  done
}
