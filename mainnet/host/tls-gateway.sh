#!/usr/bin/env bash
# The TLS gateway of this server (migration plan 4.8): one nginx container in front of geth 1.17 and the
# beacon node, for app 2.0. The rules are in nginx/tls-gateway.conf.
#   tls-gateway.sh [--dry-run] init     once: key, spare key, certificate and pins in <secrets dir>/tls, and
#                                       gateway-endpoint-<server>.json for the app build. That file holds
#                                       internal addresses: root only, never in a log or a tracked file
#   tls-gateway.sh [--dry-run] start    (re)starts it with today's client list. Before the relaunch:
#                                       GATEWAY_CLIENTS and the three servers. After `gateway.sh pos
#                                       --relaunch`: the clients that the :8585 site allows; run it again then
#   tls-gateway.sh [--dry-run] remove   stops it; keys and pins stay
#   ... --rehearsal                     srv-c: in front of pair 1, on loopback only
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"

readonly USAGE="usage: $0 [--dry-run] [--rehearsal] init|start|remove"
readonly CERT_DAYS=825
readonly START_WAIT_SECONDS=30
readonly STOP_SECONDS=10
readonly SITE_ORIGINAL="$MAINNET_STATE_DIR/gateway-original.conf"

action="" rehearsal=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rehearsal) rehearsal=1 ;;
    init | start | remove) action="$arg" ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$action" ]] || die "$USAGE"
require_root
if ((rehearsal)); then
  require_rehearsal_identity
  pos_load r-a
  container="${R_CONTAINER_PREFIX}gateway" user="$REHEARSAL_USER" conf_dir="$REHEARSAL_DIR/gateway" restart=no
  rpc_port="$R_GW_RPC_PORT" beacon_port="$R_GW_BEACON_PORT" listen=127.0.0.1: address=127.0.0.1
else
  pos_load mainnet
  container=cmu-pos-gateway user="$POS_GATEWAY_USER" conf_dir="$POS_DIR/gateway" restart=unless-stopped
  rpc_port="$POS_GATEWAY_RPC_PORT" beacon_port="$POS_GATEWAY_BEACON_PORT" listen=""
  if [[ "$action" == init ]]; then address="$(own_mesh_ip)"; fi
fi
tls_dir="$pos_secrets_dir/tls"

new_key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1"; }
spki_pin() { openssl pkey -in "$1" -pubout -outform der | openssl dgst -sha256 -binary | base64; }

create_user() {
  id "$user" > /dev/null 2>&1 || run useradd --system --no-create-home --shell /usr/sbin/nologin --user-group "$user"
}

# init : a second run changes nothing, because the app is built with these pins.
init() {
  local endpoint="$pos_secrets_dir/gateway-endpoint-$SERVER_LABEL.json"
  [[ ! -s "$endpoint" ]] || { log "keys and pins are there already: $endpoint"; return; }
  if ((DRY_RUN)); then log "DRY-RUN: create the keys, the certificate and the pins in $tls_dir, and $endpoint"; return; fi
  [[ ! -e "$tls_dir/pins.txt" ]] || die "$tls_dir is there without $endpoint: check by hand, a new key would break the app's pins"
  (
    umask 077
    install -d -m 700 "$tls_dir"
    new_key "$tls_dir/key.pem"
    new_key "$tls_dir/spare-key.pem"
    openssl req -x509 -new -key "$tls_dir/key.pem" -subj "/CN=cointmu-gateway" -addext "subjectAltName=IP:$address" \
      -days "$CERT_DAYS" -out "$tls_dir/cert.pem"
    spki_pin "$tls_dir/key.pem" > "$tls_dir/pins.txt"
    spki_pin "$tls_dir/spare-key.pem" >> "$tls_dir/pins.txt"
    python3 -I -c '
import json, sys
label, address, rpc, beacon, pins, out = sys.argv[1:]
json.dump([{"id": label, "kind": "internal", "rpcUrl": f"https://{address}:{rpc}", "beaconUrl": f"https://{address}:{beacon}",
            "pins": open(pins).read().split()}], open(out, "w"), indent=2)' \
      "$SERVER_LABEL" "$address" "$rpc_port" "$beacon_port" "$tls_dir/pins.txt" "$endpoint"
  )
  log "keys and certificate created. For the app build and check-services.sh: $endpoint"
}

# clients : nginx allow lines.
clients() {
  local address found
  echo "allow 127.0.0.1;"
  if ((rehearsal)); then return; fi
  if [[ -e "$RELAUNCH_MARKER" ]]; then
    found="$(grep -oE '^[[:space:]]*allow [0-9./]+;' "$SITE_ORIGINAL")" || die "no allow line in $SITE_ORIGINAL"
    printf '%s\n' "$found"
    return
  fi
  for address in $MESH_SERVERS $GATEWAY_CLIENTS; do
    is_host_ipv4 "$address" || die "MESH_SERVERS, GATEWAY_CLIENTS: '$address' is not an IPv4 address of one machine"
    echo "allow $address;"
  done
}

render() {
  local allowed
  allowed="$(clients)" || exit 1
  CLIENTS="$(sed 's/^[[:space:]]*/    /' <<< "$allowed")" python3 -I -c '
import os, sys
text = open(sys.argv[1]).read()
for pair in sys.argv[2:] + ["CLIENTS=" + os.environ["CLIENTS"]]:
    key, value = pair.split("=", 1)
    text = text.replace(f"@{key}@", value)
sys.stdout.write(text)' "$MAINNET_DIR/nginx/tls-gateway.conf" LISTEN="$listen" RPC_PORT="$rpc_port" BEACON_PORT="$beacon_port" \
    GETH_URL="$pos_el_url" BN_URL="$pos_bn_url"
}

answers() {
  local pin reply
  pin="$(head -1 "$tls_dir/pins.txt")"
  reply="$(curl -sf -m "$HTTP_TIMEOUT_SECONDS" --insecure --pinnedpubkey "sha256//$pin" -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "https://127.0.0.1:$rpc_port")" || return 1
  [[ "$reply" == *"\"$CHAIN_ID_1912\""* ]]
}

remove_container() {
  docker inspect "$container" > /dev/null 2>&1 || return 0
  run docker stop -t "$STOP_SECONDS" "$container" > /dev/null
  run docker rm "$container" > /dev/null
}

start() {
  local config owner
  if ((!rehearsal)); then require_set MESH_SERVERS GATEWAY_CLIENTS; fi
  ((DRY_RUN)) || [[ -s "$tls_dir/pins.txt" ]] || die "no keys: $0 init first"
  config="$(render)" || exit 1
  create_user
  if ((DRY_RUN)); then log "DRY-RUN: start $container on ports $rpc_port and $beacon_port"; return; fi
  owner="$(id -u "$user"):$(id -g "$user")"
  # The container's user reads this one key; the spare key stays with root.
  install -d -m 750 -o root -g "$user" "$conf_dir" "$conf_dir/tls"
  install -m 640 -o root -g "$user" "$tls_dir/key.pem" "$tls_dir/cert.pem" "$conf_dir/tls/"
  printf '%s\n' "$config" > "$conf_dir/nginx.conf"
  chmod 644 "$conf_dir/nginx.conf"
  remove_container
  docker run -d --name "$container" --user "$owner" --network host --restart "$restart" --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges --memory 128m --log-opt max-size=10m --log-opt max-file=3 \
    -v "$conf_dir/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$conf_dir/tls:/tls:ro" \
    --entrypoint nginx "$NGINX_IMAGE" -g 'daemon off;' > /dev/null
  wait_until "$START_WAIT_SECONDS" 1 "the gateway" answers || die "the gateway does not answer as chain 1912: docker logs $container"
  log "the gateway answers on ports $rpc_port and $beacon_port. If ufw is active, allow the same clients there"
}

case "$action" in
  init) step gateway-init init ;;
  start) step gateway-start start ;;
  remove) step gateway-remove remove_container ;;
esac
