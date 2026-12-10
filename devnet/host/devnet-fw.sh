#!/usr/bin/env bash
# LAN-only access to the devnet's published ports. Docker-published ports skip ufw, so the limit
# lives in DOCKER-USER, which Docker consults before its own forwarding rules.
#
#   DOCKER-USER: new traffic to HOST_IP on the published ports (PORTS) -> CMU-DEVNET
#   CMU-DEVNET:  DROP from GATEWAY_IP (a forwarded+masqueraded connection would look like LAN)
#                RETURN (allow) from the ALLOWED_SOURCES ranges
#                DROP everything else
#
# GATEWAY_IP and ALLOWED_SOURCES come from config/host.env.
# Usage: devnet-fw.sh apply|remove|check. IPv4 only: the ports are not published on IPv6.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

readonly CHAIN=CMU-DEVNET
readonly PORTS=("$RPC_PORT" "$BEACON_PORT" "$TLS_RPC_PORT" "$TLS_BEACON_PORT")
readonly IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
readonly IPV4_CIDR_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
read -ra ALLOWED_RANGES <<< "${ALLOWED_SOURCES:-}"
readonly ALLOWED_RANGES

# Fails before any rule changes: a chain flushed and then left half-built could miss its DROP.
validate_config() {
  [[ "${GATEWAY_IP:-}" =~ $IPV4_RE ]] || die "GATEWAY_IP in config/host.env must be one IPv4 address"
  ((${#ALLOWED_RANGES[@]} > 0)) || die "ALLOWED_SOURCES in config/host.env is empty"
  local src
  for src in "${ALLOWED_RANGES[@]}"; do
    [[ "$src" =~ $IPV4_CIDR_RE ]] || die "ALLOWED_SOURCES entry is not an IPv4 range (a.b.c.d/n): $src"
  done
}

# Only the original direction: replies share the conntrack tuple and must not be matched.
jump_rule() {
  echo DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdst "$HOST_IP" --ctorigdstport "$1" -j "$CHAIN"
}

apply() {
  validate_config
  iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"
  iptables -A "$CHAIN" -s "$GATEWAY_IP" -j DROP
  local src
  for src in "${ALLOWED_RANGES[@]}"; do
    iptables -A "$CHAIN" -s "$src" -j RETURN
  done
  iptables -A "$CHAIN" -j DROP
  local port
  for port in "${PORTS[@]}"; do
    # shellcheck disable=SC2046 # word splitting of the rule is intended
    iptables -C $(jump_rule "$port") 2>/dev/null || iptables -I $(jump_rule "$port")
  done
  log "firewall applied"
}

remove() {
  local port
  for port in "${PORTS[@]}"; do
    # shellcheck disable=SC2046
    while iptables -C $(jump_rule "$port") 2>/dev/null; do iptables -D $(jump_rule "$port"); done
  done
  iptables -F "$CHAIN" 2>/dev/null || true
  iptables -X "$CHAIN" 2>/dev/null || true
  log "firewall removed"
}

check() {
  validate_config
  local port ok=0
  for port in "${PORTS[@]}"; do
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
