#!/usr/bin/env bash
# Buat satu proses geth CointMU (geth 1.10.26, chain 1912) di host ini, dengan satu perintah.
# Node dan miner dipisah: satu host = proses node + (opsional) proses miner.
#
#   scripts/new-node.sh --role node  --name node-a --ip 192.0.2.11 [--nodekey FILE]
#   scripts/new-node.sh --role miner --name node-a-miner --ip 192.0.2.11 \
#     --mine --etherbase 0x... [--threads 1] [--nodekey FILE]
#   opsi lain: [--rpc-port N] [--p2p-port N] [--dir ~/cointmu-network] [--geth PATH]
#              [--vhosts 'localhost,127.0.0.1'] [--dry-run]
#
# role  app            datadir     P2P    HTTP RPC             authrpc  mining
# node  cointmu-node   node-data   30303  127.0.0.1:8545 *)    8551     dilarang
#       *) publik lewat nginx :8585 (allow $CMU_RPC_ALLOW_CIDR dari env atau kit.env)
#          (templates/nginx-rpc.conf.tmpl); kit mencetak blok sudo pemasangannya.
# miner cointmu-miner  miner-data  30304  127.0.0.1:8546       8552     wajib (--mine --etherbase)
# Peer dibaca dari bootnodes.txt (salin dari bootnodes.example.txt; tidak di-commit).
#
# Idempoten: aman diulang. Datadir yang sudah ada tidak di-init ulang, nodekey yang ada tidak
# ditimpa, file yang berubah dibackup (.bak-<waktu>). geth hanya di-start bila pm2-$USER.service
# aktif dan memiliki daemon pm2 (pelajaran insiden 2026-10-23: daemon manual = tanpa soft stop).
set -euo pipefail
umask 077  # datadir dan file node hanya untuk user layanan

KIT_DIR=$(cd "$(dirname "$0")/.." && pwd)
GENESIS_HASH_SHORT='e878d2..dd36ac'
IPC_WAIT_SECONDS=60
MINER_NICE='nice -n 10 '
BOOTNODES_FILE=$KIT_DIR/bootnodes.txt
KIT_ENV_FILE=$KIT_DIR/kit.env
IPV4_CIDR_RE='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'

die() { echo "new-node: $*" >&2; exit 1; }

role=node name='' ip='' rpc_port='' p2p_port='' mine=false etherbase='' threads=1
nodekey='' dir=$HOME/cointmu-network geth='' vhosts='localhost,127.0.0.1' dry_run=false
while [ $# -gt 0 ]; do
  case $1 in
    --role) role=${2:?}; shift 2 ;;
    --name) name=${2:?}; shift 2 ;;
    --ip) ip=${2:?}; shift 2 ;;
    --rpc-port) rpc_port=${2:?}; shift 2 ;;
    --p2p-port) p2p_port=${2:?}; shift 2 ;;
    --mine) mine=true; shift ;;
    --etherbase) etherbase=${2:?}; shift 2 ;;
    --threads) threads=${2:?}; shift 2 ;;
    --nodekey) nodekey=${2:?}; shift 2 ;;
    --dir) dir=${2:?}; shift 2 ;;
    --geth) geth=${2:?}; shift 2 ;;
    --vhosts) vhosts=${2:?}; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "argumen tidak dikenal: $1" ;;
  esac
done

case $role in
  node) APP=cointmu-node; datadir_name=node-data; http_addr=127.0.0.1; authrpc_port=8551
        : "${rpc_port:=8545}" "${p2p_port:=30303}"
        $mine && die "--role node tidak menambang; buat proses terpisah dengan --role miner" ;;
  miner) APP=cointmu-miner; datadir_name=miner-data; http_addr=127.0.0.1; authrpc_port=8552
         : "${rpc_port:=8546}" "${p2p_port:=30304}"
         $mine || die "--role miner butuh --mine --etherbase 0x..." ;;
  *) die "--role harus node atau miner" ;;
esac
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "--name wajib, hanya [A-Za-z0-9._-]"
[[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--ip wajib (IPv4 node ini, untuk --nat extip)"
[[ $rpc_port =~ ^[0-9]+$ && $p2p_port =~ ^[0-9]+$ ]] || die "port harus angka"
[[ $vhosts =~ ^[A-Za-z0-9.,*:-]+$ ]] || die "--vhosts tidak valid"
dir=${dir%/}; datadir=$dir/$datadir_name
[ -f "$BOOTNODES_FILE" ] || die "tidak ada: $BOOTNODES_FILE (salin bootnodes.example.txt, isi enode node asli)"
if [ "$role" = node ]; then
  # Nilai dari environment menang atas kit.env.
  # shellcheck source=../kit.env.example
  [ -n "${CMU_RPC_ALLOW_CIDR:-}" ] || [ ! -f "$KIT_ENV_FILE" ] \
    || CMU_RPC_ALLOW_CIDR=$(. "$KIT_ENV_FILE"; printf '%s' "${CMU_RPC_ALLOW_CIDR:-}")
  [[ ${CMU_RPC_ALLOW_CIDR:-} =~ $IPV4_CIDR_RE ]] \
    || die "CMU_RPC_ALLOW_CIDR wajib untuk role node (a.b.c.d/n), di env atau $KIT_ENV_FILE (lihat kit.env.example)"
fi

# node (nvm) dan pm2 (npm lokal, symlink di ~/.local/bin) tidak ada di PATH pada ssh non-interaktif.
if ! command -v node >/dev/null && [ -d "$HOME/.nvm/versions/node" ]; then
  PATH=$HOME/.nvm/versions/node/$(ls "$HOME/.nvm/versions/node" | sort -V | tail -1)/bin:$PATH
fi
[ -x "$HOME/.local/bin/pm2" ] && PATH=$HOME/.local/bin:$PATH
if [ -z "$geth" ]; then
  if [ -x "$dir/bin/geth" ]; then geth=$dir/bin/geth; else geth=$(command -v geth || true); fi
fi
[ -n "$geth" ] && geth=$(readlink -f "$geth")

check_mining_args() {
  $mine || { [ -z "$etherbase" ] || die "--etherbase tanpa --mine"; return 0; }
  [[ $etherbase =~ ^0x[0-9a-fA-F]{40}$ ]] || die "--mine butuh --etherbase 0x + 40 hex"
  [[ $threads =~ ^[1-9][0-9]*$ ]] || die "--threads harus >= 1"
  # Etherbase sama di dua miner = blok kosong dengan state root identik -> fork "ghost-state".
  local dup; dup=$(grep -i "etherbase=$etherbase" "$BOOTNODES_FILE" | grep -v "^# $name " || true)
  [ -z "$dup" ] || die "etherbase sudah dipakai node lain di bootnodes.txt: $dup"
}

run() {  # jalankan, atau cetak saja di --dry-run
  if $dry_run; then echo "[dry-run] $*"; else "$@"; fi
}

write_file() {  # $1 path, $2 mode, isi dari stdin; backup bila berubah
  local content; content=$(cat)
  if $dry_run; then echo "[dry-run] tulis $1 ($2):"; echo "$content" | sed 's/^/    /'; return; fi
  if [ -f "$1" ] && ! diff -q <(echo "$content") "$1" >/dev/null; then
    cp -p "$1" "$1.bak-$(date +%Y%m%d-%H%M%S)"
  fi
  echo "$content" > "$1"; chmod "$2" "$1"; echo "ditulis: $1"
}

render() {  # $1 template; ganti @KEY@ dengan nilai variabel tpl_KEY
  local text key; text=$(<"$KIT_DIR/templates/$1")
  for key in NAME ROLE DATADIR HTTP_ADDR AUTHRPC_PORT GETH NICE P2P_PORT RPC_PORT IP BOOTNODES VHOSTS MINE_FLAGS DIR APP NODE_BIN PM2 USER RPC_ALLOW; do
    local var=tpl_$key; text=${text//@$key@/${!var-}}
  done
  printf '%s\n' "$text"
}

init_datadir() {
  if [ -d "$datadir/geth/chaindata" ]; then echo "datadir sudah ada, init dilewati: $datadir"; return; fi
  if $dry_run; then echo "[dry-run] $geth init --datadir $datadir $dir/genesis.json (cek hash=$GENESIS_HASH_SHORT)"; return; fi
  local out; out=$("$geth" init --datadir "$datadir" "$dir/genesis.json" 2>&1) || { echo "$out" >&2; die "geth init gagal"; }
  grep -q "database=chaindata hash=$GENESIS_HASH_SHORT" <<<"$out" || { echo "$out" >&2; die "hash genesis bukan $GENESIS_HASH_SHORT"; }
  echo "genesis OK: hash=$GENESIS_HASH_SHORT"
}

install_nodekey() {
  local target=$datadir/geth/nodekey
  if [ -z "$nodekey" ]; then
    [ -e "$target" ] && echo "nodekey ada: $target" || echo "tanpa --nodekey: geth membuat $target saat start pertama"
    return
  fi
  [ -f "$nodekey" ] || die "tidak ada: $nodekey"
  [[ $(head -c 65 "$nodekey" | tr -d '\n') =~ ^[0-9a-f]{64}$ ]] || die "nodekey bukan 64 hex: $nodekey"
  if [ -e "$target" ]; then
    cmp -s <(tr -d '\n' <"$nodekey") <(tr -d '\n' <"$target") && { echo "nodekey sudah terpasang"; return; }
    die "nodekey lain sudah ada di $target; tidak ditimpa"
  fi
  run mkdir -p "$(dirname "$target")"  # mkdir ikut umask 077; `install -D` membuat induk 0755
  $dry_run || { head -c 64 "$nodekey" > "$target"; chmod 600 "$target"; echo "nodekey dipasang: $target (0600)"; }
}

# shellcheck disable=SC2034 # the tpl_* values are read indirectly by render()
write_node_files() {
  local pm2_bin; pm2_bin=$(command -v pm2 || echo /path/to/pm2)
  tpl_RPC_ALLOW=${CMU_RPC_ALLOW_CIDR:-}
  tpl_NAME=$name tpl_GETH=$geth tpl_P2P_PORT=$p2p_port tpl_RPC_PORT=$rpc_port
  tpl_IP=$ip tpl_VHOSTS=$vhosts tpl_DIR=$dir tpl_APP=$APP tpl_USER=$USER tpl_ROLE=$role
  tpl_DATADIR=$datadir_name tpl_HTTP_ADDR=$http_addr tpl_AUTHRPC_PORT=$authrpc_port
  tpl_PM2=$(readlink -f "$pm2_bin" 2>/dev/null || echo "$pm2_bin")
  # PATH untuk soft-shutdown dan unit systemd: folder node + folder pm2 (bisa berbeda bila pm2 lokal).
  local node_dir; node_dir=$(dirname "$(command -v node || echo /path/to/node)")
  tpl_NODE_BIN=$node_dir; [ "$(dirname "$pm2_bin")" = "$node_dir" ] || tpl_NODE_BIN=$node_dir:$(dirname "$pm2_bin")
  tpl_BOOTNODES=$(grep -E '^enode://' "$BOOTNODES_FILE" | grep -v "@$ip:$p2p_port\$" | paste -sd, -)
  tpl_NICE='' tpl_MINE_FLAGS=''
  if $mine; then
    tpl_NICE=$MINER_NICE
    tpl_MINE_FLAGS=" \\"$'\n'"  --mine --miner.threads $threads --miner.etherbase $etherbase"
  fi
  render start.sh.tmpl | write_file "$dir/start-$role.sh" 700
  render ecosystem.config.js.tmpl | write_file "$dir/ecosystem-$role.config.js" 600
  render soft-shutdown.sh.tmpl | write_file "$dir/soft-shutdown.sh" 700
  render pm2-soft-shutdown.conf.tmpl | write_file "$dir/pm2-soft-shutdown.conf" 644
  if [ "$role" = node ]; then render nginx-rpc.conf.tmpl | write_file "$dir/nginx-cointmu-network.conf" 644; fi
}

print_nginx_block() {  # RPC publik node = nginx :8585 -> 127.0.0.1:8545
  [ "$role" = node ] || return 0
  cat <<EOF

=== RPC publik (sudo, sekali per host): nginx :8585 -> geth 127.0.0.1:$rpc_port ===
sudo apt-get install -y nginx && sudo install -m 644 $dir/nginx-cointmu-network.conf /etc/nginx/sites-available/cointmu-network && sudo ln -sfn /etc/nginx/sites-available/cointmu-network /etc/nginx/sites-enabled/cointmu-network && sudo rm -f /etc/nginx/sites-enabled/default && sudo nginx -t && sudo systemctl reload nginx
EOF
}

print_sudo_block() {
  cat <<EOF

=== Jalankan sebagai admin (sudo) di terminal sendiri, LALU ulangi perintah new-node.sh ini ===
sudo env PATH="\$PATH:$tpl_NODE_BIN" $tpl_PM2 startup systemd -u $USER --hp $HOME
sudo install -D -m 644 $dir/pm2-soft-shutdown.conf /etc/systemd/system/pm2-$USER.service.d/10-soft-shutdown.conf
sudo systemctl daemon-reload
sudo systemctl start pm2-$USER
systemctl is-active pm2-$USER   # harus: active
EOF
}

pm2_owned_by_systemd() {  # true bila daemon pm2 = MainPID pm2-$USER.service
  [ "$(systemctl is-active "pm2-$USER" 2>/dev/null)" = active ] || return 1
  local main; main=$(systemctl show -p MainPID --value "pm2-$USER")
  [ -f "$HOME/.pm2/pm2.pid" ] && [ "$(cat "$HOME/.pm2/pm2.pid")" = "$main" ]
}

start_node() {
  if ! pm2_owned_by_systemd; then
    echo "pm2-$USER.service belum aktif atau daemon pm2 tidak dimiliki systemd: geth TIDAK di-start."
    print_sudo_block; return 0
  fi
  if grep -q "\"name\":\"$APP\"" <<<"$(pm2 jlist)"; then  # no pipe: grep -q + pipefail races
    echo "$APP sudah terdaftar di pm2: tidak di-start ulang. Perubahan berlaku setelah soft restart:"
    echo "  $dir/soft-shutdown.sh $APP && pm2 delete $APP && pm2 start $dir/ecosystem-$role.config.js && pm2 save"; return 0
  fi
  run pm2 start "$dir/ecosystem-$role.config.js"
  run pm2 save
  $dry_run && return 0
  local ipc=$datadir/geth.ipc
  for _ in $(seq 1 "$IPC_WAIT_SECONDS"); do
    if "$geth" attach --exec 1 "$ipc" >/dev/null 2>&1; then
      echo "enode : $("$geth" attach --exec admin.nodeInfo.enode "$ipc")"
      echo "peers : $("$geth" attach --exec net.peerCount "$ipc")  mining: $("$geth" attach --exec eth.mining "$ipc")"
      return 0
    fi
    sleep 1
  done
  die "IPC belum siap setelah ${IPC_WAIT_SECONDS}s. Cek: pm2 logs $APP"
}

check_mining_args
"$KIT_DIR/scripts/preflight.sh" --geth "$geth" --dir "$dir" --rpc-port "$rpc_port" --p2p-port "$p2p_port" \
  || $dry_run || die "preflight gagal"
run mkdir -p "$dir"
[ -f "$dir/genesis.json" ] && cmp -s "$KIT_DIR/genesis.json" "$dir/genesis.json" || run install -m 644 "$KIT_DIR/genesis.json" "$dir/genesis.json"
install_nodekey  # sebelum init: geth init 1.10.26 membuat nodekey acak bila belum ada
init_datadir
dry_run_flag=(); $dry_run && dry_run_flag=(--dry-run)
"$KIT_DIR/scripts/sync-peers.sh" --datadir "$datadir" --self "$ip:$p2p_port" --geth "$geth" \
  --bootnodes "$BOOTNODES_FILE" "${dry_run_flag[@]}"
write_node_files
start_node
print_nginx_block
