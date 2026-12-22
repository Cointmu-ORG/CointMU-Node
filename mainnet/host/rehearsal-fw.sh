#!/usr/bin/env bash
# Isolation of the rehearsal stack on srv-c (plan section 5, setup step 3), IPv4 and IPv6:
#   OUTPUT  every packet of the rehearsal user goes to loopback addresses only, and never to a
#           production P2P port on this host (the production geth listens on all addresses).
#   INPUT   the rehearsal P2P ports drop everything that does not come over loopback.
# Usage: rehearsal-fw.sh [--dry-run] apply|check|remove
#        rehearsal-fw.sh [--dry-run] g12-open|g12-check|g12-close <test machine IPv4>
#   apply   idempotent: rebuilds both chains and puts one jump to each at the top
#   check   exit 0 only when the rules are in place and the rehearsal user cannot open a
#           connection to a production P2P port
#   g12-*   gate G12 only, called by g12-window.sh: bn-b's P2P port, TCP and UDP, in from and back
#           out to that one address. Rules are inserted and deleted one by one, so the drop rules
#           never leave the chains. `check` fails while the window is open.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

readonly OUT_CHAIN=CMU-REHEARSAL-OUT
readonly IN_CHAIN=CMU-REHEARSAL-IN
readonly PROBE_TIMEOUT_SECONDS=3

readonly USAGE="usage: $0 [--dry-run] apply|check|remove | g12-open|g12-check|g12-close <test machine IPv4>"
action="" test_machine=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    apply | check | remove | g12-open | g12-check | g12-close) action="$arg" ;;
    *.*.*.*) test_machine="$arg" ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$action" ]] || die "$USAGE"
if [[ "$action" == g12-* ]]; then is_host_ipv4 "$test_machine" || die "$USAGE"; else
  [[ -z "$test_machine" ]] || die "$USAGE"; fi
require_root
require_set PROD_P2P_PORTS

r_p2p_ports() {
  printf '%s\n' "$R_EL110_P2P_PORT" "$R_RO_P2P_PORT" "$R_EL117_P2P_PORT" "$R_BN_P2P_PORT" "$R_BN_QUIC_PORT" \
    "$R_EL117B_P2P_PORT" "$R_BN2_P2P_PORT" "$R_BN2_QUIC_PORT"
}

# rules <iptables|ip6tables> : the wanted rules of both chains, in `-A` form.
rules() {
  local loopback=127.0.0.0/8 port proto
  [[ "$1" == ip6tables ]] && loopback=::1/128
  for port in $PROD_P2P_PORTS; do
    for proto in tcp udp; do echo "-A $OUT_CHAIN -p $proto -m $proto --dport $port -j DROP"; done
  done
  echo "-A $OUT_CHAIN -d $loopback -o lo -j RETURN"
  echo "-A $OUT_CHAIN -j DROP"
  while read -r port; do
    for proto in tcp udp; do echo "-A $IN_CHAIN ! -i lo -p $proto -m $proto --dport $port -j DROP"; done
  done < <(r_p2p_ports)
}

# g12_rules : the window, in the order the chains list it (IPv4 only).
g12_rules() {
  local proto
  for proto in tcp udp; do
    echo "$OUT_CHAIN -d $test_machine/32 -p $proto -m $proto --sport $R_BN2_P2P_PORT -j RETURN"
  done
  for proto in tcp udp; do
    echo "$IN_CHAIN -s $test_machine/32 -p $proto -m $proto --dport $R_BN2_P2P_PORT -j RETURN"
  done
}

g12_open() {
  local rule
  while read -r rule; do
    # shellcheck disable=SC2086 # a rule is a list of iptables words by construction
    iptables -C ${rule} 2> /dev/null || run iptables -I ${rule%% *} 1 ${rule#* }
  done < <(g12_rules | tac)
}

g12_close() {
  local rule
  while read -r rule; do
    # shellcheck disable=SC2086
    while iptables -C ${rule} 2> /dev/null; do
      run iptables -D ${rule}
      ((!DRY_RUN)) || break
    done
  done < <(g12_rules)
}

jumps() {
  echo "OUTPUT -m owner --uid-owner $(r_uid) -j $OUT_CHAIN"
  echo "INPUT -j $IN_CHAIN"
}

apply_family() {
  local ipt="$1" chain jump rule
  for chain in "$OUT_CHAIN" "$IN_CHAIN"; do
    "$ipt" -nL "$chain" > /dev/null 2>&1 || run "$ipt" -N "$chain"
    run "$ipt" -F "$chain"
  done
  while read -r rule; do
    # shellcheck disable=SC2086 # a rule is a list of iptables words by construction
    run "$ipt" ${rule}
  done < <(rules "$ipt")
  while read -r jump; do
    # shellcheck disable=SC2086
    "$ipt" -C ${jump} 2> /dev/null || run "$ipt" -I ${jump%% *} 1 ${jump#* }
  done < <(jumps)
}

check_family() {
  local ipt="$1" want have jump
  want="$(rules "$ipt")"
  # With the window open, its rules come first in each chain.
  [[ "$action" == g12-check && "$ipt" == iptables ]] &&
    want="$({ g12_rules | sed 's/^/-A /'; echo "$want"; } | sort -s -r -k2,2)"
  have="$({ "$ipt" -S "$OUT_CHAIN"; "$ipt" -S "$IN_CHAIN"; } 2> /dev/null | grep -- '^-A ' || true)"
  [[ "$have" == "$want" ]] || { log "$ipt: rehearsal chains differ from the wanted rules"; return 1; }
  while read -r jump; do
    # shellcheck disable=SC2086
    "$ipt" -C ${jump} 2> /dev/null || { log "$ipt: jump missing: $jump"; return 1; }
  done < <(jumps)
}

# The decisive test: as the rehearsal user, a production P2P port on loopback must not connect.
probe_prod_ports() {
  local port
  for port in $PROD_P2P_PORTS; do
    if runuser -u "$REHEARSAL_USER" -- timeout "$PROBE_TIMEOUT_SECONDS" \
      bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2> /dev/null; then
      log "rehearsal user reached production P2P port $port"
      return 1
    fi
  done
}

remove_family() {
  local ipt="$1" jump chain
  while read -r jump; do
    # shellcheck disable=SC2086
    while "$ipt" -C ${jump} 2> /dev/null; do
      run "$ipt" -D ${jump}
      ((!DRY_RUN)) || break
    done
  done < <(jumps)
  for chain in "$OUT_CHAIN" "$IN_CHAIN"; do
    "$ipt" -nL "$chain" > /dev/null 2>&1 || continue
    run "$ipt" -F "$chain"
    run "$ipt" -X "$chain"
  done
}

case "$action" in
  apply)
    apply_family iptables
    apply_family ip6tables
    log "rehearsal firewall applied"
    ;;
  check)
    check_family iptables && check_family ip6tables && probe_prod_ports || die "rehearsal firewall check FAILED"
    log "rehearsal firewall OK"
    ;;
  g12-open)
    g12_open
    log "G12 window open: port $R_BN2_P2P_PORT for $test_machine only"
    ;;
  g12-check)
    check_family iptables && check_family ip6tables && probe_prod_ports || die "G12 window firewall check FAILED"
    log "G12 window firewall OK"
    ;;
  g12-close)
    g12_close
    log "G12 window rules deleted"
    ;;
  remove)
    remove_family iptables
    remove_family ip6tables
    log "rehearsal firewall removed"
    ;;
esac
