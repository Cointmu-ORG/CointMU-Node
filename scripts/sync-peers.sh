#!/usr/bin/env bash
# Sinkronkan peer sebuah node dengan bootnodes.txt, TANPA restart:
#  1. tulis <datadir>/geth/static-nodes.json (semua enode kecuali dirinya; dibaca geth saat start)
#  2. bila geth sedang jalan (IPC hidup): admin.addPeer tiap enode, berlaku langsung
#
#   scripts/sync-peers.sh --datadir ~/cointmu-network/node-data --self 192.0.2.11:30303 \
#     [--bootnodes FILE] [--geth PATH] [--dry-run]
set -euo pipefail
umask 077  # file di datadir hanya untuk user layanan

KIT_DIR=$(cd "$(dirname "$0")/.." && pwd)
ENODE_RE='^enode://[0-9a-f]{128}@[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{1,5}$'

die() { echo "sync-peers: $*" >&2; exit 1; }

datadir='' self='' bootnodes=$KIT_DIR/bootnodes.txt geth=$(command -v geth || true) dry_run=false
while [ $# -gt 0 ]; do
  case $1 in
    --datadir) datadir=${2:?}; shift 2 ;;
    --self) self=${2:?}; shift 2 ;;
    --bootnodes) bootnodes=${2:?}; shift 2 ;;
    --geth) geth=${2:?}; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) die "argumen tidak dikenal: $1" ;;
  esac
done
[ -n "$datadir" ] || die "--datadir wajib"
[[ $self =~ ^[0-9.]+:[0-9]+$ ]] || die "--self wajib, format IP:PORT"
[ -f "$bootnodes" ] || die "tidak ada: $bootnodes (salin bootnodes.example.txt, isi enode node asli)"

mapfile -t peers < <(grep -E "$ENODE_RE" "$bootnodes" | grep -v "@$self\$" || true)
[ ${#peers[@]} -gt 0 ] || die "tidak ada enode peer di $bootnodes (selain $self)"

json=$(printf '  "%s",\n' "${peers[@]}" | sed '$ s/,$//')
json=$(printf '[\n%s\n]\n' "$json")
target=$datadir/geth/static-nodes.json

if $dry_run; then
  echo "[dry-run] tulis $target:"; echo "$json"
else
  mkdir -p "$datadir/geth"
  if [ -f "$target" ] && ! diff -q <(echo "$json") "$target" >/dev/null; then
    cp -p "$target" "$target.bak-$(date +%Y%m%d-%H%M%S)"
  fi
  echo "$json" > "$target"
  echo "ditulis: $target (${#peers[@]} peer)"
fi

ipc=$datadir/geth.ipc
if [ ! -S "$ipc" ] || [ -z "$geth" ]; then
  echo "geth tidak jalan (atau tanpa IPC): peer dipakai saat start berikutnya"
  exit 0
fi
for e in "${peers[@]}"; do
  if $dry_run; then
    echo "[dry-run] $geth attach --exec \"admin.addPeer('$e')\" $ipc"
  else
    printf '%s addPeer=%s\n' "${e:8:16}" "$("$geth" attach --exec "admin.addPeer('$e')" "$ipc")"
  fi
done
$dry_run || echo "peerCount sekarang: $("$geth" attach --exec net.peerCount "$ipc")"
