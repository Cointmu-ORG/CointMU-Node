#!/usr/bin/env bash
# P2P only between the three servers (migration plan 4.2 step 3), IPv4 and IPv6, in one nftables
# table of its own. A drop here holds whatever ufw or another table accepts.
#   input   the geth P2P ports, TCP and UDP: only from loopback and MESH_SERVERS
#   output  everything the geth service user opens, and everything from those ports: only to
#           loopback and MESH_SERVERS (geth dials out from random ports, so ports alone miss it)
# SSH, nginx and other users are not matched. While it is on, the service user's own git or curl to
# other hosts fails too. Native nft on purpose: srv-b's container cannot load iptables' xt_owner.
#
#   p2p-fw.sh [--dry-run] apply    idempotent; replaces the table at once and restores it at boot,
#                                  before the PM2 service of the geth user may start
#   p2p-fw.sh check                exit 0 only when the loaded table is the one `apply` made from
#                                  today's settings, the boot unit is enabled and the PM2 unit
#                                  that it must start before exists (apply refuses without it too)
#   p2p-fw.sh [--dry-run] remove   at the public relaunch only (runbook in mainnet/README.md)
#   ... --rehearsal                srv-c's isolated copy: its own table, the rehearsal user, no peers
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"

readonly USAGE="usage: $0 [--dry-run] [--rehearsal] apply|check|remove"
readonly CONF_DIR=/etc/cointmu
readonly UNIT_DIR=/etc/systemd/system
readonly UNIT=cointmu-p2p-fw.service

action="" rehearsal=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    apply | check | remove) action="$arg" ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$action" ]] || die "$USAGE"
require_root
if ((rehearsal)); then
  require_rehearsal_identity
  table=cmu_p2p_rehearsal user="$REHEARSAL_USER" ports="$R_EL110_P2P_PORT" mesh="" conf_dir="$REHEARSAL_DIR/state"
else
  require_set PROD_USER PROD_P2P_PORTS MESH_SERVERS
  table=cmu_p2p user="$PROD_USER" ports="$PROD_P2P_PORTS" mesh="$MESH_SERVERS" conf_dir="$CONF_DIR"
  for address in $mesh; do is_host_ipv4 "$address" || die "MESH_SERVERS: '$address' is not a server's IPv4 address"; done
fi
rules_file="$conf_dir/p2p-fw.nft" loaded_file="$conf_dir/p2p-fw.loaded"

comma() { tr -s ' \n' ',' <<< "$1" | sed 's/^,//; s/,$//'; }

# render : the nft file. The first two lines make loading it a replacement in one transaction.
render() {
  local uid port_set from="" to=""
  uid="$(id -u "$user")" || die "no user $user"
  port_set="{ $(comma "$ports") }"
  if [[ -n "$mesh" ]]; then from="ip saddr { $(comma "$mesh") } accept" to="ip daddr { $(comma "$mesh") } accept"; fi
  cat << EOF
table inet $table
delete table inet $table
table inet $table {
  chain input {
    type filter hook input priority -10; policy accept;
    tcp dport $port_set jump p2p_in
    udp dport $port_set jump p2p_in
  }
  chain p2p_in {
    iifname "lo" accept
    $from
    drop
  }
  chain output {
    type filter hook output priority -10; policy accept;
    meta skuid $uid jump p2p_out
    tcp sport $port_set jump p2p_out
    udp sport $port_set jump p2p_out
  }
  chain p2p_out {
    oifname "lo" accept
    $to
    drop
  }
}
EOF
}

boot_unit() {
  cat << EOF
[Unit]
Description=CointMU: P2P only between the 1912 servers (mainnet/host/p2p-fw.sh)
After=nftables.service ufw.service
Before=pm2-$user.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f $rules_file

[Install]
WantedBy=multi-user.target
RequiredBy=pm2-$user.service
EOF
}

loaded() { nft -s list table inet "$table" 2> /dev/null; }

# has_pm2_unit : the boot unit is ordered before this one. With another name geth could start first.
has_pm2_unit() {
  [[ "$(systemctl show -p LoadState --value "pm2-$user.service")" == loaded ]] ||
    { log "no pm2-$user.service on this server: a reboot could start geth before the firewall"; return 1; }
}

apply() {
  local rules
  ((rehearsal)) || has_pm2_unit || die "nothing changed"
  rules="$(render)"
  # Loads nothing; as root it also shows that this kernel (srv-b is a container) has what the rules need.
  if ((!DRY_RUN || EUID == 0)); then nft -c -f - <<< "$rules" || die "nft refuses the rules: nothing changed"; fi
  if ((DRY_RUN)); then log "DRY-RUN: load and keep at boot:"; printf '%s\n' "$rules" >&2; return; fi
  install -d -m 755 "$conf_dir"
  printf '%s\n' "$rules" > "$rules_file"
  nft -f "$rules_file"
  loaded > "$loaded_file"
  ((!rehearsal)) || return 0
  boot_unit > "$UNIT_DIR/$UNIT"
  systemctl daemon-reload
  systemctl enable "$UNIT" 2> /dev/null
}

check() {
  local now
  now="$(loaded)" || { log "table inet $table is not loaded"; return 1; }
  [[ -s "$rules_file" && "$(cat "$rules_file")" == "$(render)" ]] ||
    { log "$rules_file does not match today's settings: apply again"; return 1; }
  [[ "$now" == "$(cat "$loaded_file")" ]] || { log "table inet $table was changed after apply"; return 1; }
  ((rehearsal)) || has_pm2_unit || return 1
  ((rehearsal)) || systemctl is-enabled --quiet "$UNIT" || { log "$UNIT is not enabled: a reboot would reopen P2P"; return 1; }
}

remove() {
  if ((!rehearsal)) && [[ -e "$UNIT_DIR/$UNIT" ]]; then
    # disable, not stop: PM2's service requires this unit and would stop with it.
    run systemctl disable "$UNIT"
    run rm -f "$UNIT_DIR/$UNIT"
    run systemctl daemon-reload
  fi
  if loaded > /dev/null; then run nft delete table inet "$table"; fi
  run rm -f "$rules_file" "$loaded_file"
}

case "$action" in
  apply)
    apply
    ((DRY_RUN)) || { check || die "P2P firewall check FAILED right after apply"; }
    log "P2P firewall applied ($table)"
    ;;
  check)
    check || die "P2P firewall check FAILED ($table)"
    log "P2P firewall OK ($table)"
    ;;
  remove)
    remove
    log "P2P firewall removed ($table): outside peers can connect again"
    ;;
esac
