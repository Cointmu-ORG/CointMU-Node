#!/usr/bin/env bash
# Follows devnet logs. Usage: logs.sh [service...]  (e.g. logs.sh beacon vc)
set -euo pipefail
source "$(dirname "$0")/lib.sh"

dc logs -f --tail=100 "$@"
