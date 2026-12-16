#!/usr/bin/env bash
# Starts the stopped nimbus container again after a host boot, unless it must stay down.
# nimbus keeps restart "no", so Docker never starts it on its own. This script is the one
# exception, run once per boot by cointmu-devnet-nimbus.service. It leaves nimbus down when:
#   - its last exit code is 129 (doppelganger detection hit: a maintainer must look first), or
#   - the hold file exists (an operator stopped it on purpose: `touch $SECRETS_DIR/nimbus.hold`).
# Any other exit code (255 after an unclean host stop, 0/143 after a clean one) starts it again.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
require_root

readonly DOPPELGANGER_EXIT=129
readonly CONTAINER="${COMPOSE_PROJECT_NAME}-nimbus-1"
readonly HOLD_FILE="$SECRETS_DIR/nimbus.hold"

state="$(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$CONTAINER" 2>/dev/null)" ||
  { log "no $CONTAINER container: nothing to start"; exit 0; }
read -r running exit_code <<< "$state"

if [[ "$running" == true ]]; then
  log "$CONTAINER already running"
elif [[ "$exit_code" -eq "$DOPPELGANGER_EXIT" ]]; then
  warn "$CONTAINER exited $DOPPELGANGER_EXIT (doppelganger): left down for a maintainer"
elif [[ -e "$HOLD_FILE" ]]; then
  log "$HOLD_FILE present: $CONTAINER left down"
else
  log "$CONTAINER exited $exit_code before the boot: starting it"
  docker start "$CONTAINER" > /dev/null
fi
