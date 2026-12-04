#!/usr/bin/env bash
# Takes validators 58-59 (the vc-offline client) offline for <minutes>, so they show missed
# attestations and an offline status in the beacon API, then brings them back.
# Usage: offline.sh <minutes>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly SECONDS_PER_MINUTE=60
minutes="${1:-}"
[[ "$minutes" =~ ^[1-9][0-9]*$ ]] || die "usage: $0 <minutes>"

# Bring them back even if this script is interrupted. --no-deps: leave geth/beacon untouched.
trap 'dc up -d --no-deps vc-offline && log "vc-offline started again"' EXIT

dc stop vc-offline
log "validators 58-59 offline for $minutes min"
sleep "$((minutes * SECONDS_PER_MINUTE))"
