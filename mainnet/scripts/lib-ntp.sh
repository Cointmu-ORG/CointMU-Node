#!/usr/bin/env bash
# The clock's offset, for preflight.sh and host/pos-alert.sh. Source it; do not run it.

readonly MAX_NTP_OFFSET_S=0.1

# The offset in seconds from chronyc, else from timesyncd; empty when neither answers (an LXC).
ntp_offset_s() {
  local offset=""
  command -v chronyc > /dev/null && offset="$(chronyc -c tracking 2> /dev/null | cut -d, -f5 || true)"
  [[ -n "$offset" ]] || offset="$(timedatectl timesync-status 2> /dev/null |
    sed -n 's/^ *Offset: *\([-+0-9.]*\)\(us\|ms\|s\)$/\1 \2/p' |
    awk '{ f = ($2 == "us") ? 1e-6 : ($2 == "ms") ? 1e-3 : 1; print $1 * f }' || true)"
  printf '%s' "$offset"
}

offset_within_limit() {
  [[ "$1" =~ ^[-+]?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$ ]] &&
    awk -v o="$1" -v m="$MAX_NTP_OFFSET_S" 'BEGIN { exit !(o < m && -o < m) }'
}
