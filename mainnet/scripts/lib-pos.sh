#!/usr/bin/env bash
# The PoS stack as systemd units run it (migration plan 4.6, 4.7): what each instance is made of.
# Source it after lib.sh; do not run it.
#   mainnet        this server's geth, beacon node and validator client
#   r-a, r-b, r-c  the rehearsal's containers on srv-c: pair 1 with keys a, pair 2 with keys b, and
#                  keys c alone. The same code runs them, so Rehearsal 2 tests what production uses
# shellcheck disable=SC2034 # the pos_* values are read by the scripts that source this file

# shellcheck source=../config/pos.env
source "$CONFIG_DIR/pos.env" || die "$CONFIG_DIR/pos.env missing"

readonly REHEARSAL_INSTANCES=(r-a r-b r-c)
readonly EL_STOP_SECONDS=300
readonly CL_STOP_SECONDS=120
readonly VC_STOP_SECONDS=60

# pos_load <instance> : sets every pos_* value.
pos_load() {
  pos_instance="$1"
  case "$1" in
    mainnet) load_mainnet ;;
    r-a | r-b | r-c) load_rehearsal "${1#r-}" ;;
    *) die "unknown instance '$1' (mainnet, ${REHEARSAL_INSTANCES[*]})" ;;
  esac
  pos_el_url="$(r_url "$pos_geth_http")" pos_bn_url="$(r_url "$pos_bn_http")"
  PINS_FILE="$pos_cc_dir/pins.txt"
}

load_mainnet() {
  pos_roles="geth bn vc" pos_geth_name=cmu-pos-geth pos_bn_name=cmu-pos-bn pos_vc_name=cmu-pos-vc
  pos_geth_user="$POS_GETH_USER" pos_bn_user="$POS_BN_USER" pos_vc_user="$POS_VC_USER"
  pos_geth_dir="$POS_DIR/geth" pos_bn_dir="$POS_DIR/bn" pos_vc_dir="$POS_DIR/vc"
  pos_cc_dir="$POS_DIR/chain-config" pos_state_dir="$POS_DIR/state" pos_peers_dir="$POS_DIR/peers"
  pos_jwt="$MAINNET_SECRETS_DIR/jwt.hex" pos_secrets_dir="$MAINNET_SECRETS_DIR"
  pos_geth_http="$POS_GETH_HTTP_PORT" pos_geth_auth="$POS_GETH_AUTH_PORT" pos_geth_p2p="$POS_GETH_P2P_PORT"
  pos_bn_http="$POS_BN_HTTP_PORT" pos_bn_p2p="$POS_BN_P2P_PORT" pos_vc_http="$POS_VC_HTTP_PORT"
  pos_vc_nodes="$(r_url "$POS_BN_HTTP_PORT")" pos_peers_wanted="$POS_PEERS"
}

load_rehearsal() {
  local index=0
  pos_geth_user="$REHEARSAL_USER" pos_bn_user="$REHEARSAL_USER" pos_vc_user="$REHEARSAL_USER"
  pos_roles="geth bn vc" pos_geth_name="${R_CONTAINER_PREFIX}el117" pos_bn_name="${R_CONTAINER_PREFIX}bn"
  pos_geth_dir="$(cat "$REHEARSAL_DIR/state/el117-datadir" 2> /dev/null || true)" pos_bn_dir="$REHEARSAL_DIR/bn"
  pos_geth_http="$R_EL117_HTTP_PORT" pos_geth_auth="$R_EL117_AUTH_PORT" pos_geth_p2p="$R_EL117_P2P_PORT"
  pos_bn_http="$R_BN_HTTP_PORT" pos_bn_p2p="$R_BN_P2P_PORT" pos_bn_quic="$R_BN_QUIC_PORT"
  pos_vc_nodes="$(r_url "$R_BN_HTTP_PORT"),$(r_url "$R_BN2_HTTP_PORT")"
  case "$1" in
    b)
      index=1 pos_geth_name+=-b pos_bn_name+=-b pos_bn_dir+=-b
      pos_geth_dir="$(cat "$REHEARSAL_DIR/state/el117-b-datadir" 2> /dev/null || true)"
      pos_geth_http="$R_EL117B_HTTP_PORT" pos_geth_auth="$R_EL117B_AUTH_PORT" pos_geth_p2p="$R_EL117B_P2P_PORT"
      pos_bn_http="$R_BN2_HTTP_PORT" pos_bn_p2p="$R_BN2_P2P_PORT" pos_bn_quic="$R_BN2_QUIC_PORT"
      pos_vc_nodes="$(r_url "$R_BN2_HTTP_PORT"),$(r_url "$R_BN_HTTP_PORT")"
      ;;
    c) index=2 pos_roles=vc ;;
  esac
  pos_vc_name="${R_CONTAINER_PREFIX}vc-$1" pos_vc_dir="$REHEARSAL_DIR/vc-$1" pos_vc_http=$((R_VC_HTTP_PORT_BASE + index))
  pos_cc_dir="$REHEARSAL_DIR/chain-config" pos_state_dir="$REHEARSAL_DIR/state/pos-$1"
  # Keys c use bn, so their gate reads the same peer as pair 1's.
  pos_peers_dir="$REHEARSAL_DIR/state/peers-${1/c/a}"
  pos_jwt="$REHEARSAL_SECRETS_DIR/jwt.hex" pos_secrets_dir="$REHEARSAL_SECRETS_DIR" pos_peers_wanted=1
}

has_role() { [[ " $pos_roles " == *" $1 "* ]]; }
pos_name() { local var="pos_$1_name"; printf '%s' "${!var}"; }
pos_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$(pos_name "$1")" 2> /dev/null)" == true ]]; }
# pos_owner <role> : uid:gid of the role's user.
pos_owner() { local var="pos_$1_user"; printf '%s:%s' "$(id -u "${!var}")" "$(id -g "${!var}")"; }

# pos_unit <role> : the role's systemd unit.
pos_unit() { echo "cointmu-$1@$pos_instance.service"; }
pos_unit_enabled() { systemctl is-enabled --quiet "$(pos_unit "$1")" 2> /dev/null; }

# pos_service <stop|start> <role> : through the unit where there is one, else the rehearsal's plain
# container. Never docker alone: a unit starts its container again, or loses track of it.
pos_service() {
  if pos_unit_enabled "$2"; then run systemctl "$1" "$(pos_unit "$2")"
  elif [[ "$1" == stop ]]; then run docker stop -t "$EL_STOP_SECONDS" "$(pos_name "$2")" > /dev/null
  else run docker start "$(pos_name "$2")" > /dev/null; fi
}

# own_mesh_ip : this server's address in MESH_SERVERS, the one the other servers know.
own_mesh_ip() {
  local address own
  own="$(ip -4 -o addr show | awk '{ sub("/.*", "", $4); print $4 }')"
  for address in ${MESH_SERVERS:-}; do
    if grep -qxF -- "$address" <<< "$own"; then echo "$address"; return; fi
  done
  die "no address of this host is in MESH_SERVERS"
}

# ---- container arguments, one per line -------------------------------------------------------------

geth_args() {
  # The HTTP modules are what users get after the relaunch (host/gateway.sh pos, host/tls-gateway.sh).
  local address args=(--datadir /data --networkid 1912 --syncmode full --history.chain all --nodiscover --port "$pos_geth_p2p"
    --http --http.addr 127.0.0.1 --http.port "$pos_geth_http" --http.api "eth,net,web3"
    --authrpc.addr 127.0.0.1 --authrpc.port "$pos_geth_auth" --authrpc.jwtsecret /secrets/jwt.hex)
  if [[ "$pos_instance" == mainnet ]]; then
    address="$(own_mesh_ip)" || exit 1
    args+=(--nat "extip:$address")
    # Only while deploy-system.sh submits the four keyless transactions (plan 4.5).
    [[ ! -e "$pos_state_dir/allow-unprotected-txs" ]] || args+=(--rpc.allow-unprotected-txs)
  else
    args+=(--nat extip:127.0.0.1 --maxpeers 2 --netrestrict 127.0.0.1/32 --rpc.allow-unprotected-txs)
  fi
  printf '%s\n' "${args[@]}"
}

bn_args() {
  local address ids args=(lighthouse bn --testnet-dir /cc --datadir /data --execution-endpoint "http://127.0.0.1:$pos_geth_auth"
    --execution-jwt /secrets/jwt.hex --prune-payloads=false --supernode --port "$pos_bn_p2p"
    --disable-upnp --disable-enr-auto-update --http --http-address 127.0.0.1 --http-port "$pos_bn_http")
  if [[ "$pos_instance" == mainnet ]]; then
    address="$(own_mesh_ip)" || exit 1
    args+=(--listen-address 0.0.0.0 --enr-address "$address" --disable-quic)
  else
    args+=(--quic-port "$pos_bn_quic" --listen-address 127.0.0.1 --disable-discovery --enr-address 127.0.0.1)
  fi
  # Lighthouse refuses to start on a head older than 256 epochs (13 h 39 min): a server that was down for
  # a day, or every server after such a stop of the chain. A maintainer allows it with this file, once
  # the other servers' finalized root is known to be right (mainnet/README.md), and deletes it afterwards.
  [[ ! -e "$pos_state_dir/ignore-ws-check" ]] || args+=(--ignore-ws-check)
  ids="$(peer_field peer_id | paste -sd,)"
  [[ -z "$ids" ]] || args+=(--trusted-peers "$ids")
  printf '%s\n' "${args[@]}"
}

# vc_args [--init-slashing-protection]
vc_args() {
  local recipient
  recipient="$(cat "$pos_state_dir/fee-recipient")" || exit 1
  printf '%s\n' lighthouse vc --testnet-dir /cc --validators-dir /data/validators --secrets-dir /data/secrets \
    --beacon-nodes "$pos_vc_nodes" --enable-doppelganger-protection \
    --suggested-fee-recipient "$recipient" --http --http-port "$pos_vc_http" "$@"
}

# ---- the other servers -----------------------------------------------------------------------------

# peer_field <field> : that field of every peer's identity file, one per line.
peer_field() {
  local file
  for file in "$pos_peers_dir"/*.json; do
    [[ ! -e "$file" ]] || json_get "$1" < "$file"
  done
}

# write_identity <file> <label> : this node pair's public identity, for the other servers. geth and
# the beacon node must run.
write_identity() {
  local enode identity
  enode="$(geth_attach "$pos_geth_name" admin.nodeInfo.enode | tr -d '"')" || die "geth does not answer over IPC"
  identity="$(bn_get "$pos_bn_url" /eth/v1/node/identity)" || die "the beacon node does not answer its identity"
  python3 -I "$PY_DIR/pos_peers.py" identity --label "$2" --enode "$enode" --chain-config "$pos_cc_dir" <<< "$identity" > "$1"
}

# peers_on_chain : how many of the trusted peers are connected and passed the Status handshake. That
# compares the fork digest, which contains the genesis validators root, and the finalized root.
peers_on_chain() {
  local ids
  ids="$(peer_field peer_id | paste -sd' ')"
  curl -sf -m "$HTTP_TIMEOUT_SECONDS" "$pos_bn_url/lighthouse/peers/connected" |
    python3 -I "$PY_DIR/pos_peers.py" on-chain "$ids"
}
