#!/usr/bin/env bash
# The server's legacy RPC front (nginx :8585) from the freeze to the relaunch (migration plan 4.2 steps
# 2 and 9, 4.8).
#   gateway.sh [--dry-run] maintenance   answers every call with a fixed "migration" error (also
#                                        clients that `deny` refuses: nginx runs `return` first)
#   gateway.sh [--dry-run] readonly      forwards to the read-only node, only if it answers with
#                                        chain 1912 at head N (READONLY_UPSTREAM in host.env)
#   gateway.sh [--dry-run] restore       the original file: 127.0.0.1:8545 again
#   gateway.sh [--dry-run] pos --relaunch   forwards to geth 1.17, sends included. The point of no return:
#                                        it writes the marker that ends every possibility of a rollback
# The original site file is kept in MAINNET_STATE_DIR. A file that nginx refuses is put back.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
source "$(dirname "$0")/../scripts/lib-pos.sh"

readonly USAGE="usage: $0 [--dry-run] maintenance|readonly|restore|pos --relaunch"
readonly ORIGINAL="$MAINNET_STATE_DIR/gateway-original.conf"
readonly PROXY_LINE='proxy_pass http://127.0.0.1:8545;'
readonly MIGRATION_ERROR='{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"CointMU 1912 is paused for the migration. Balances will be readable again soon."}}'

action="" relaunch=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --relaunch) relaunch=1 ;;
    maintenance | readonly | restore | pos) action="$arg" ;;
    *) die "$USAGE" ;;
  esac
done
[[ -n "$action" ]] || die "$USAGE"
[[ "$action" != pos || "$relaunch" == 1 ]] || die "pos opens the PoS chain to users, and no rollback is possible after it: add --relaunch"
require_root
require_set NGINX_RPC_SITE
[[ -s "$NGINX_RPC_SITE" ]] || die "$NGINX_RPC_SITE (NGINX_RPC_SITE in host.env) is missing"

[[ ! -e "$RELAUNCH_MARKER" || "$action" == pos || "$action" == maintenance ]] || die "relaunched already ($RELAUNCH_MARKER): $action would show users the old chain"

original() { if [[ -s "$ORIGINAL" ]]; then cat "$ORIGINAL"; else cat "$NGINX_RPC_SITE"; fi; }

# with_backend <nginx directives> : the original with its one proxy_pass line replaced.
with_backend() {
  [[ "$(original | grep -cF -- "$PROXY_LINE")" == 1 ]] || die "$NGINX_RPC_SITE does not have exactly one '$PROXY_LINE'"
  python3 -I -c 'import sys; sys.stdout.write(sys.stdin.read().replace(sys.argv[1], sys.argv[2]))' "$PROXY_LINE" "$1" < <(original)
}

install_site() {
  local previous
  if ((DRY_RUN)); then log "DRY-RUN: write $NGINX_RPC_SITE and reload nginx:"; printf '%s\n' "$1" >&2; return; fi
  previous="$(cat "$NGINX_RPC_SITE")"
  install -d -m 755 "$MAINNET_STATE_DIR"
  [[ -s "$ORIGINAL" ]] || cp "$NGINX_RPC_SITE" "$ORIGINAL"
  printf '%s\n' "$1" > "$NGINX_RPC_SITE"
  if ! nginx -t; then
    printf '%s\n' "$previous" > "$NGINX_RPC_SITE"
    die "nginx refuses the new site file: the previous one is back, nothing reloaded"
  fi
  systemctl reload nginx
}

# A wrong upstream would show users another chain or a moving head.
require_readonly_upstream() {
  local url="http://$READONLY_UPSTREAM" n head
  n="$(json_get block < "$MAINNET_STATE_DIR/n.json")" || die "no n.json: run freeze.sh --production agree first"
  [[ "$(rpc "$url" eth_chainId)" == "$CHAIN_ID_1912" ]] || die "$READONLY_UPSTREAM does not answer as chain 1912"
  head="$(hex_to_dec "$(rpc "$url" eth_blockNumber)")"
  [[ "$head" == "$n" ]] || die "$READONLY_UPSTREAM is at block $head, not at N = $n"
}

# geth 1.17 is at the chain that this server froze, and past N.
require_pos_upstream() {
  local freeze="$MAINNET_STATE_DIR/freeze.json" n block
  n="$(json_get block < "$freeze")" || die "no freeze.json"
  [[ "$(rpc "$pos_el_url" eth_chainId)" == "$CHAIN_ID_1912" ]] || die "geth 1.17 does not answer as chain 1912"
  block="$(rpc "$pos_el_url" eth_getBlockByNumber "[\"$(to_block_tag "$n")\",false]")"
  [[ "$(json_get hash <<< "$block")" == "$(json_get hash < "$freeze")" ]] || die "geth 1.17 has another block N"
  (($(hex_to_dec "$(rpc "$pos_el_url" eth_blockNumber)") > n)) || die "geth 1.17 has no block after N = $n"
}

case "$action" in
  maintenance) install_site "$(with_backend "default_type application/json; return 503 '$MIGRATION_ERROR';")" ;;
  readonly)
    require_set READONLY_UPSTREAM
    [[ "$READONLY_UPSTREAM" =~ ^[0-9.]+:[0-9]+$ ]] || die "READONLY_UPSTREAM must be <IPv4>:<port>"
    ((DRY_RUN)) || require_readonly_upstream
    install_site "$(with_backend "proxy_pass http://$READONLY_UPSTREAM;")"
    ;;
  pos)
    pos_load mainnet
    if ((!DRY_RUN)); then
      require_pos_upstream
      # Before the switch: from here on a user's transaction may be on the PoS chain, whatever fails next.
      install -d -m 755 "$MAINNET_STATE_DIR"
      [[ -e "$RELAUNCH_MARKER" ]] || date -u +%FT%TZ > "$RELAUNCH_MARKER"
    fi
    install_site "$(with_backend "proxy_pass $pos_el_url;")"
    ;;
  restore)
    [[ -s "$ORIGINAL" ]] || die "no original kept in $ORIGINAL: nothing to restore"
    install_site "$(original)"
    ;;
esac
log "RPC front: $action"
