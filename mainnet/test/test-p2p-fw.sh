#!/usr/bin/env bash
# host/p2p-fw.sh with the real nft in its own network namespace: this host's rules are not touched.
# A second namespace plays the other machines: a server of the mesh and a stranger, IPv4 and IPv6.
# Needs root in a namespace of its own, nft, ip and python3. systemctl is a stub.
#   CI:        sudo unshare -n mainnet/test/test-p2p-fw.sh
#   as a user: unshare -rn mainnet/test/test-p2p-fw.sh   (one uid only: skips the other-user checks)
set -euo pipefail
[[ $EUID == 0 && "$(ip -o link show | grep -cv ' lo:')" == 0 ]] ||
  { echo "run it as root in an empty network namespace: unshare -rn $0"; exit 1; }
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"

readonly SERVER=192.0.2.11 MESH=192.0.2.12 STRANGER=192.0.2.66 SERVER6=2001:db8::11 STRANGER6=2001:db8::66
readonly P2P=30303 WEB=8585 REMOTE_PORT=41234 POS_GETH=30313 POS_BN=9100 SSH=2222 BN_B=19002 BN_B_OTHER=19003

pids=()
trap 'kill "${pids[@]}" "$fake_pid" "$fake2_pid" 2> /dev/null || true; rm -rf "$work"' EXIT
unshare -n sleep 600 &
peer=$!; pids+=("$peer")
until [[ "$(readlink "/proc/$peer/ns/net")" != "$(readlink /proc/self/ns/net)" ]]; do sleep 0.1; done
there() { nsenter -t "$peer" -n "$@"; }
ip link set lo up
ip link add server0 type veth peer name peer0
ip link set peer0 netns "$peer"
ip addr add "$SERVER/24" dev server0; ip addr add "$SERVER6/64" dev server0 nodad; ip link set server0 up
there ip link set lo up
for address in "$MESH/24" "$STRANGER/24"; do there ip addr add "$address" dev peer0; done
there ip addr add "$STRANGER6/64" dev peer0 nodad
there ip link set peer0 up
python3 -I "$here/probe.py" serve :: "$P2P" "$WEB" "$POS_GETH" "$POS_BN" & pids+=($!)
# One server per address: a UDP answer from a shared one would come from the first address.
for address in "$MESH" "$STRANGER" "$STRANGER6"; do
  there python3 -I "$here/probe.py" serve "$address" "$REMOTE_PORT" & pids+=($!)
done

# The geth user: `nobody` as real root, else the namespace's only uid.
geth_user=root
if setpriv --reuid nobody --clear-groups true 2> /dev/null; then geth_user=nobody; fi
as_geth() { if [[ "$geth_user" == root ]]; then "$@"; else setpriv --reuid "$geth_user" --clear-groups "$@"; fi; }
cp "$here/probe.py" "$work/probe.py"; chmod 755 "$work"
listens() { for _ in $(seq 50); do [[ -z "$(ss -Hltn "sport = :$1")" ]] || return 0; sleep 0.1; done; echo "nothing listens on $1"; return 1; }
probe() { python3 -I "$work/probe.py" "$@"; }
in_from() { there python3 -I "$work/probe.py" "$1" "$3" "$4" "$2"; }           # <proto> <source> <host> <port>
out_geth() { as_geth python3 -I "$work/probe.py" "$@"; }
for _ in $(seq 50); do probe tcp 127.0.0.1 "$P2P" && probe tcp "$MESH" "$REMOTE_PORT" && probe tcp "$STRANGER" "$REMOTE_PORT" && probe tcp "$STRANGER6" "$REMOTE_PORT" && break; sleep 0.1; done

cp -R "$mainnet" "$work/mainnet"
sed -i -e "s#^readonly CONF_DIR=.*#readonly CONF_DIR=$work/etc#" -e "s#^readonly UNIT_DIR=.*#readonly UNIT_DIR=$work/units#" "$work/mainnet/host/p2p-fw.sh"
mkdir -p "$work/units"
cat > "$work/bin/systemctl" << EOF
#!/usr/bin/env bash
echo "\$*" >> "$work/systemctl-calls"
# Like systemd: \`show\` exits 0 for a missing unit too.
[[ "\$1" != show ]] || { grep -qxF -- "\${*: -1}" "$work/pm2-unit" && echo loaded || echo not-found; }
EOF
chmod +x "$work/bin/systemctl"
host_env srv-a
printf 'PROD_USER=%s\nMESH_SERVERS="%s 192.0.2.13"\n' "$geth_user" "$MESH" >> "$work/config/host.env"
echo pm2-other.service > "$work/pm2-unit"
fw() { "$work/mainnet/host/p2p-fw.sh" "$@"; }

all_open() {
  local proto
  for proto in tcp udp; do
    in_from "$proto" "$MESH" "$SERVER" "$P2P" && in_from "$proto" "$STRANGER" "$SERVER" "$P2P" &&
      in_from "$proto" "$STRANGER6" "$SERVER6" "$P2P" && out_geth "$proto" "$STRANGER" "$REMOTE_PORT" &&
      out_geth "$proto" "$STRANGER6" "$REMOTE_PORT" || { echo "$proto is not open"; return 1; }
  done
}

expect "without the firewall everything connects" 0 "" all_open
expect "check fails before apply" 1 "is not loaded" fw check
expect "apply refuses without the geth user's PM2 unit" 1 "no pm2-$geth_user.service" fw apply
expect "and so does its --dry-run" 1 "no pm2-$geth_user.service" fw --dry-run apply
expect "and loads nothing" 1 "is not loaded" fw check
echo "pm2-$geth_user.service" > "$work/pm2-unit"
expect "apply --dry-run prints the rules" 0 "tcp dport \{ 30303,30304 \} jump p2p_in" fw --dry-run apply
expect "  and says that nothing was applied" 0 "P2P firewall NOT applied" fw --dry-run apply
expect "and loads none" 1 "is not loaded" fw check
there python3 -I "$work/probe.py" hold "$SERVER" "$P2P" "$STRANGER" "$work/go" > "$work/hold" & hold=$!
until grep -q connected "$work/hold"; do sleep 0.1; done

expect "apply" 0 "P2P firewall applied" fw apply
expect "apply again" 0 "P2P firewall applied" fw apply
expect "check" 0 "P2P firewall OK" fw check
touch "$work/go"
expect "a stranger's open connection is cut" 1 "" wait "$hold"
for proto in tcp udp; do
  expect "$proto in: a mesh server connects" 0 "" in_from "$proto" "$MESH" "$SERVER" "$P2P"
  expect "$proto in: loopback connects" 0 "" probe "$proto" 127.0.0.1 "$P2P"
  expect "$proto in: IPv6 loopback connects" 0 "" probe "$proto" ::1 "$P2P"
  expect "$proto in: a stranger does not" 1 "" in_from "$proto" "$STRANGER" "$SERVER" "$P2P"
  expect "$proto in: a stranger on IPv6 does not" 1 "" in_from "$proto" "$STRANGER6" "$SERVER6" "$P2P"
  expect "$proto out: geth reaches a mesh server" 0 "" out_geth "$proto" "$MESH" "$REMOTE_PORT"
  expect "$proto out: geth does not reach a stranger" 1 "" out_geth "$proto" "$STRANGER" "$REMOTE_PORT"
  expect "$proto out: nor on IPv6" 1 "" out_geth "$proto" "$STRANGER6" "$REMOTE_PORT"
done
expect "other ports stay open" 0 "" in_from tcp "$STRANGER" "$SERVER" "$WEB"
if [[ "$geth_user" != root ]]; then
  expect "other users still reach everything" 0 "" probe tcp "$STRANGER" "$REMOTE_PORT"
  # srv-a's geth user is also a login user: sshd accepts as root, so a login from outside keeps working.
  python3 -I "$work/probe.py" session "$SERVER" "$SSH" "$(id -u "$geth_user")" & pids+=($!)
  listens "$SSH"
  expect "a login of the geth user from a stranger works" 0 "" in_from tcp "$STRANGER" "$SERVER" "$SSH"
  expect "what root starts reaches a stranger" 0 "" probe tcp "$STRANGER" "$REMOTE_PORT"
else
  echo "skip other users: only one uid in this namespace"
fi

expect "the boot unit loads the same rules before PM2 and is required by it" 0 "^3$" \
  grep -cE "^ExecStart=.*nft -f $work/etc/p2p-fw.nft|^Before=pm2-$geth_user.service|^RequiredBy=pm2-$geth_user.service" "$work/units/cointmu-p2p-fw.service"
echo pm2-other.service > "$work/pm2-unit"
expect "check fails when the PM2 unit is gone" 1 "no pm2-$geth_user.service" fw check
echo "pm2-$geth_user.service" > "$work/pm2-unit"
nft delete table inet cmu_p2p
expect "check fails when the table is gone" 1 "is not loaded" fw check
nft -f "$work/etc/p2p-fw.nft"
expect "the file that the unit loads brings it back" 0 "P2P firewall OK" fw check
nft insert rule inet cmu_p2p p2p_in accept
expect "check finds an added rule" 1 "was changed after apply" fw check
expect "apply replaces it" 0 "P2P firewall applied" fw apply
sed -i 's/192.0.2.13/192.0.2.14/' "$work/config/host.env"
expect "check finds other servers in host.env" 1 "does not match today's settings" fw check
sed -i 's/^MESH_SERVERS=.*/MESH_SERVERS="192.0.2.12 example.org"/' "$work/config/host.env"
expect "apply refuses a server that is not an IPv4 address" 1 "is not a server's IPv4 address" fw apply
sed -i "s/^MESH_SERVERS=.*/MESH_SERVERS=\"$MESH 192.0.2.13\"/" "$work/config/host.env"

expect "remove" 0 "outside peers can connect again" fw remove
expect "opens everything again" 0 "" all_open
expect "takes the boot unit away without stopping PM2" 1 "" grep -E '(^| )stop ' "$work/systemctl-calls"
expect "remove again is fine" 0 "" fw remove

# ---- --pos: the new stack's own table, next to the old node's or without it ---------------------------------
pos_users=(root root root)
[[ "$geth_user" == root ]] || pos_users=(nobody daemon bin)
sed -i -e "s/^POS_GETH_USER=.*/POS_GETH_USER=${pos_users[0]}/" -e "s/^POS_BN_USER=.*/POS_BN_USER=${pos_users[1]}/" \
  -e "s/^POS_VC_USER=.*/POS_VC_USER=${pos_users[2]}/" "$work/config/pos.env"
expect "--pos refuses without the units it must start before" 1 "no cointmu-geth@mainnet.service" fw --pos apply
printf '%s\n' cointmu-geth@mainnet.service cointmu-bn@mainnet.service "pm2-$geth_user.service" > "$work/pm2-unit"
expect "--pos apply" 0 "P2P firewall applied" fw --pos apply
expect "--pos check" 0 "P2P firewall OK" fw --pos check
expect "the old node's table is not touched" 1 "is not loaded" fw check
for proto in tcp udp; do
  for p2p_port in "$POS_GETH" "$POS_BN"; do
    expect "$proto $p2p_port in: a mesh server connects" 0 "" in_from "$proto" "$MESH" "$SERVER" "$p2p_port"
    expect "$proto $p2p_port in: a stranger does not" 1 "" in_from "$proto" "$STRANGER" "$SERVER" "$p2p_port"
    expect "$proto $p2p_port in: nor on IPv6" 1 "" in_from "$proto" "$STRANGER6" "$SERVER6" "$p2p_port"
  done
  expect "$proto in: the old node's port is not its business" 0 "" in_from "$proto" "$STRANGER" "$SERVER" "$P2P"
done
if [[ "$geth_user" != root ]]; then
  for user in "${pos_users[@]}"; do
    expect "out: $user reaches a mesh server" 0 "" setpriv --reuid "$user" --clear-groups python3 -I "$work/probe.py" udp "$MESH" "$REMOTE_PORT"
    expect "out: $user does not reach a stranger" 1 "" setpriv --reuid "$user" --clear-groups python3 -I "$work/probe.py" udp "$STRANGER" "$REMOTE_PORT"
  done
fi
expect "its boot unit comes before geth and the beacon node" 0 "^Before=cointmu-geth@mainnet.service cointmu-bn@mainnet.service$" \
  cat "$work/units/cointmu-p2p-fw-pos.service"
expect "both tables together" 0 "P2P firewall applied" fw apply
expect "--pos remove leaves the old node's firewall" 0 "" fw --pos remove
expect "(still on)" 0 "P2P firewall OK" fw check
expect "and opens the new ports" 0 "" in_from udp "$STRANGER" "$SERVER" "$POS_BN"
expect "remove the old one too" 0 "" fw remove

# ---- the rehearsal's table and the rule that g12-window.sh adds for bn-b ------------------------------------
sed -i "s/^REHEARSAL_USER=.*/REHEARSAL_USER=$geth_user/" "$work/config/rehearsal.env"
host_env srv-c
as_geth python3 -I "$work/probe.py" serve "$SERVER" "$BN_B" "$BN_B_OTHER" & pids+=($!)
listens "$BN_B_OTHER"
allow_answers() {
  (source "$mainnet/scripts/lib.sh"
    eval "$(sed -n '/^readonly FREEZE_TABLE=/p; /^freeze_table_loaded()/p; /^allow_answers()/,/^}/p' "$mainnet/scripts/g12-window.sh")"
    allow_answers "$1")
}
expect "bn-b answers a test machine without the table" 0 "" in_from tcp "$STRANGER" "$SERVER" "$BN_B"
expect "--rehearsal apply" 0 "P2P firewall applied" fw --rehearsal apply
for proto in tcp udp; do expect "$proto: bn-b does not answer any more" 1 "" in_from "$proto" "$STRANGER" "$SERVER" "$BN_B"; done
expect "g12-window.sh's rule" 0 "" allow_answers "$STRANGER"
for proto in tcp udp; do
  expect "$proto: bn-b answers the test machine" 0 "" in_from "$proto" "$STRANGER" "$SERVER" "$BN_B"
  expect "$proto: not from another port" 1 "" in_from "$proto" "$STRANGER" "$SERVER" "$BN_B_OTHER"
  expect "$proto: no other machine" 1 "" in_from "$proto" "$MESH" "$SERVER" "$BN_B"
  expect "$proto: and it dials nobody" 1 "" out_geth "$proto" "$STRANGER" "$REMOTE_PORT"
done
expect "check finds the rule" 1 "was changed after apply" fw --rehearsal check
expect "apply takes it away" 0 "P2P firewall applied" fw --rehearsal apply
expect "check" 0 "P2P firewall OK" fw --rehearsal check
expect "bn-b answers nobody again" 1 "" in_from tcp "$STRANGER" "$SERVER" "$BN_B"
expect "--rehearsal remove" 0 "" fw --rehearsal remove

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
