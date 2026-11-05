#!/usr/bin/env bash
# Pemeriksaan host sebelum membuat node. Hanya membaca; exit 1 bila ada FAIL (WARN tidak).
#   scripts/preflight.sh --geth PATH --dir DIR [--rpc-port 8585] [--p2p-port 30303]
set -uo pipefail

GETH_VERSION='1.10.26-stable'
MIN_FREE_DISK_GB=20
MIN_FREE_LVM_GB=1

geth='' dir='' rpc_port=8585 p2p_port=30303 fails=0
while [ $# -gt 0 ]; do
  case $1 in
    --geth) geth=${2:?}; shift 2 ;;
    --dir) dir=${2:?}; shift 2 ;;
    --rpc-port) rpc_port=${2:?}; shift 2 ;;
    --p2p-port) p2p_port=${2:?}; shift 2 ;;
    *) echo "preflight: argumen tidak dikenal: $1" >&2; exit 2 ;;
  esac
done

ok() { echo "  OK   $*"; }
warn() { echo "  WARN $*"; }
fail() { echo "  FAIL $*"; fails=$((fails + 1)); }

check_geth() {
  if [ -z "$geth" ] || [ ! -x "$geth" ]; then fail "geth tidak ditemukan (--geth atau PATH)"; return; fi
  local v; v=$("$geth" version 2>/dev/null | sed -n 's/^Version: //p')
  [ "$v" = "$GETH_VERSION" ] && ok "geth $v ($geth, sha256 $(sha256sum "$geth" | cut -c1-16)..)" \
    || fail "geth versi '$v', harus $GETH_VERSION"
}

check_clock() {
  [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] \
    && ok "jam tersinkron (NTP)" || warn "jam belum tersinkron NTP (timedatectl)"
}

check_virt() {
  local virt; virt=$(systemd-detect-virt 2>/dev/null || echo none)
  case $virt in
    kvm|qemu)
      [ "$(systemctl is-active qemu-guest-agent 2>/dev/null)" = active ] && ok "VM $virt, qemu-guest-agent aktif" \
        || warn "VM $virt tanpa qemu-guest-agent aktif (shutdown dari Proxmox kurang bersih)" ;;
    *) ok "virtualisasi: $virt" ;;
  esac
}

check_disk() {
  local probe=$dir; [ -d "$probe" ] || probe=$(dirname "$dir")
  local free; free=$(df -BG --output=avail "$probe" | tail -1 | tr -dc 0-9)
  [ "$free" -ge "$MIN_FREE_DISK_GB" ] && ok "disk bebas ${free}G di $probe" \
    || warn "disk bebas hanya ${free}G di $probe (< ${MIN_FREE_DISK_GB}G)"
  if ! command -v vgs >/dev/null; then return; fi
  local vg; vg=$(sudo -n vgs --noheadings --units g --nosuffix -o vg_name,vg_free 2>/dev/null)
  if [ -z "$vg" ]; then warn "LVM: cek manual 'sudo vgs' (ruang VG belum dialokasikan?)"; return; fi
  echo "$vg" | while read -r name vfree; do
    [ "${vfree%.*}" -ge "$MIN_FREE_LVM_GB" ] \
      && warn "LVM VG $name punya ${vfree}G belum dialokasikan (sudo lvextend -r -l +100%FREE ...)" \
      || ok "LVM VG $name terpakai penuh"
  done
}

check_port() {
  local users; users=$(ss -Htlnp "sport = :$1" | awk '{print $NF}')
  if [ -z "$(ss -Htln "sport = :$1")" ]; then ok "port TCP $1 bebas"
  elif [[ $users == *'"geth"'* ]]; then warn "port TCP $1 dipakai geth milik user ini (node ini sendiri bila diulang)"
  else fail "port TCP $1 sudah dipakai: ${users:-proses user lain}"; fi
}

check_pm2() {
  if ! command -v pm2 >/dev/null; then fail "pm2 tidak ada di PATH"; return; fi
  # Versi dibaca dari package.json: perintah pm2 apa pun bisa memulai daemon di luar systemd.
  local pkg; pkg=$(dirname "$(readlink -f "$(command -v pm2)")")/../package.json
  ok "pm2 $(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$pkg" | head -1)"
  [ "${PM2_KILL_SIGNAL:-SIGINT}" = SIGINT ] && ok "pm2 stop kirim SIGINT" || fail "PM2_KILL_SIGNAL=$PM2_KILL_SIGNAL, harus SIGINT"
  [ "$(systemctl is-active "pm2-$USER" 2>/dev/null)" = active ] && ok "pm2-$USER.service aktif" \
    || warn "pm2-$USER.service belum aktif: new-node.sh mencetak blok sudo (pm2 startup + drop-in)"
}

echo "preflight ($(hostname)):"
check_geth; check_clock; check_virt; check_disk
check_port "$rpc_port"; check_port "$p2p_port"; check_pm2
[ "$fails" -eq 0 ] || { echo "preflight: $fails FAIL" >&2; exit 1; }
