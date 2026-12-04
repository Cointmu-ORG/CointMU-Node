#!/usr/bin/env bash
# LAN-only access to the devnet's published ports. Docker-published ports skip ufw, so the limit
# lives in DOCKER-USER, which Docker consults before its own forwarding rules.
#
#   DOCKER-USER: new traffic to HOST_IP:RPC_PORT / HOST_IP:BEACON_PORT -> CMU-DEVNET
#   CMU-DEVNET:  DROP from the gateway (a forwarded+masqueraded connection would look like LAN)
#                RETURN (allow) from the allowed LAN ranges
#                DROP everything else
#
# Usage: devnet-fw.sh apply|remove|check. IPv4 only: the ports are not published on IPv6.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

readonly CHAIN=CMU-DEVNET
readonly GATEWAY_IP=10.64.24.1
readonly ALLOWED_SOURCES=(10.64.0.0/16 10.69.0.0/16)

# Only the original direction: replies share the conntrack tuple and must not be matched.
jump_rule() {
  echo DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdst "$HOST_IP" --ctorigdstport "$1" -j "$CHAIN"
}

apply() {
  iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"
  iptables -A "$CHAIN" -s "$GATEWAY_IP" -j DROP
  local src
  for src in "${ALLOWED_SOURCES[@]}"; do
    iptables -A "$CHAIN" -s "$src" -j RETURN
  done
  iptables -A "$CHAIN" -j DROP
  local port
  for port in "$RPC_PORT" "$BEACON_PORT"; do
    # shellcheck disable=SC2046 # word splitting of the rule is intended
    iptables -C $(jump_rule "$port") 2>/dev/null || iptables -I $(jump_rule "$port")
  done
  log "firewall applied"
}

remove() {
  local port
  for port in "$RPC_PORT" "$BEACON_PORT"; do
    # shellcheck disable=SC2046
    while iptables -C $(jump_rule "$port") 2>/dev/null; do iptables -D $(jump_rule "$port"); done
  done
  iptables -F "$CHAIN" 2>/dev/null || true
  iptables -X "$CHAIN" 2>/dev/null || true
  log "firewall removed"
}

check() {
  local port ok=0
  for port in "$RPC_PORT" "$BEACON_PORT"; do
    # shellcheck disable=SC2046
    iptables -C $(jump_rule "$port") 2>/dev/null || { warn "jump for port $port missing"; ok=1; }
  done
  iptables -C "$CHAIN" -s "$GATEWAY_IP" -j DROP 2>/dev/null || { warn "gateway DROP missing"; ok=1; }
  iptables -C "$CHAIN" -j DROP 2>/dev/null || { warn "default DROP missing"; ok=1; }
  return "$ok"
}

require_root
case "${1:-}" in
  apply) apply ;;
  remove) remove ;;
  check) check && log "firewall OK" ;;
  *) die "usage: $0 apply|remove|check" ;;
esac
