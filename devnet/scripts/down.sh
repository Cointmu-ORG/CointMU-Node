#!/usr/bin/env bash
# Stops the devnet containers. Chain data, genesis and keys are kept (use reset.sh to wipe).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

dc stop
