#!/usr/bin/env bash
# LAN-only access to the devnet's published ports. Docker-published ports skip ufw, so the limit
# lives in DOCKER-USER, which Docker consults before its own forwarding rules.
#
#   DOCKER-USER: new TCP traffic to HOST_IP on the API ports (PORTS)      -> CMU-DEVNET
#                new TCP and UDP traffic to HOST_IP on the P2P ports       -> CMU-DEVNET-P2P
#   CMU-DEVNET:     DROP from GATEWAY_IP (a forwarded+masqueraded connection would look like LAN)
#                   RETURN (allow) from the ALLOWED_SOURCES ranges
#                   DROP everything else
#   CMU-DEVNET-P2P: the same, with the P2P_ALLOWED_SOURCES ranges
#
# GATEWAY_IP, ALLOWED_SOURCES and P2P_ALLOWED_SOURCES come from config/host.env.
# Usage: devnet-fw.sh apply|remove|check. IPv4 only: the ports are not published on IPv6.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

readonly CHAIN=CMU-DEVNET
readonly P2P_CHAIN=CMU-DEVNET-P2P
readonly PORTS=("$RPC_PORT" "$BEACON_PORT" "$TLS_RPC_PORT" "$TLS_BEACON_PORT"
  "$NIMBUS_TLS_RPC_PORT" "$NIMBUS_TLS_BEACON_PORT")
readonly P2P_PORTS=("$GETH_P2P_PORT" "$NIMBUS_P2P_PORT" "$LIGHTHOUSE_P2P_PORT")
readonly P2P_PROTOCOLS=(tcp udp)
readonly IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
readonly IPV4_CIDR_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
read -ra ALLOWED_RANGES <<< "${ALLOWED_SOURCES:-}"
readonly ALLOWED_RANGES
# Comma separated, because geth's --netrestrict reads the same value.
IFS=, read -ra P2P_RANGES <<< "${P2P_ALLOWED_SOURCES:-}"
readonly P2P_RANGES

# $1: the variable name, for the error; the rest: its ranges.
validate_ranges() {
  local name="$1" src
  shift
  (($# > 0)) || die "$name in config/host.env is empty"
  for src in "$@"; do
    [[ "$src" =~ $IPV4_CIDR_RE ]] || die "$name entry is not an IPv4 range (a.b.c.d/n): $src"
  done
}

# Fails before any rule changes: a chain flushed and then left half-built could miss its DROP.
validate_config() {
  [[ "${GATEWAY_IP:-}" =~ $IPV4_RE ]] || die "GATEWAY_IP in config/host.env must be one IPv4 address"
  validate_ranges ALLOWED_SOURCES "${ALLOWED_RANGES[@]}"
  validate_ranges P2P_ALLOWED_SOURCES "${P2P_RANGES[@]}"
}

# Only the original direction: replies share the conntrack tuple and must not be matched.
# $1: protocol, $2: port, $3: chain.
jump_rule() {
  echo DOCKER-USER -p "$1" -m conntrack --ctdir ORIGINAL --ctorigdst "$HOST_IP" --ctorigdstport "$2" -j "$3"
}

# Every jump as "protocol port chain", one per line.
jumps() {
  local port proto
  for port in "${PORTS[@]}"; do
    echo "tcp $port $CHAIN"
  done
  for port in "${P2P_PORTS[@]}"; do
    for proto in "${P2P_PROTOCOLS[@]}"; do
      echo "$proto $port $P2P_CHAIN"
    done
  done
}

# $1: chain; the rest: the ranges it allows.
build_chain() {
  local chain="$1" src
  shift
  iptables -N "$chain" 2>/dev/null || iptables -F "$chain"
  iptables -A "$chain" -s "$GATEWAY_IP" -j DROP
  for src in "$@"; do
    iptables -A "$chain" -s "$src" -j RETURN
  done
  iptables -A "$chain" -j DROP
}

apply() {
  validate_config
  build_chain "$CHAIN" "${ALLOWED_RANGES[@]}"
  build_chain "$P2P_CHAIN" "${P2P_RANGES[@]}"
  local proto port chain
  while read -r proto port chain; do
    # shellcheck disable=SC2046 # word splitting of the rule is intended
    iptables -C $(jump_rule "$proto" "$port" "$chain") 2>/dev/null ||
      iptables -I $(jump_rule "$proto" "$port" "$chain")
  done < <(jumps)
  log "firewall applied"
}

remove() {
  local proto port chain
  while read -r proto port chain; do
    # shellcheck disable=SC2046
    while iptables -C $(jump_rule "$proto" "$port" "$chain") 2>/dev/null; do
      iptables -D $(jump_rule "$proto" "$port" "$chain")
    done
  done < <(jumps)
  for chain in "$CHAIN" "$P2P_CHAIN"; do
    iptables -F "$chain" 2>/dev/null || true
    iptables -X "$chain" 2>/dev/null || true
  done
  log "firewall removed"
}

check() {
  validate_config
  local proto port chain ok=0
  while read -r proto port chain; do
    # shellcheck disable=SC2046
    iptables -C $(jump_rule "$proto" "$port" "$chain") 2>/dev/null ||
      { warn "jump for $proto port $port missing"; ok=1; }
  done < <(jumps)
  for chain in "$CHAIN" "$P2P_CHAIN"; do
    iptables -C "$chain" -s "$GATEWAY_IP" -j DROP 2>/dev/null || { warn "$chain gateway DROP missing"; ok=1; }
    iptables -C "$chain" -j DROP 2>/dev/null || { warn "$chain default DROP missing"; ok=1; }
  done
  return "$ok"
}

require_root
case "${1:-}" in
  apply) apply ;;
  remove) remove ;;
  check) check && log "firewall OK" ;;
  *) die "usage: $0 apply|remove|check" ;;
esac
