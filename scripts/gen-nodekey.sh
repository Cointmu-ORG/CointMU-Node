#!/usr/bin/env bash
# Buat nodekey geth baru (32 byte acak, 64 hex tanpa newline, format file nodekey geth).
# Kunci privat TIDAK pernah dicetak; yang dicetak hanya kunci publik (128 hex) dan enode.
#
#   scripts/gen-nodekey.sh --name server113 [--count 1] [--ip 10.64.24.113] [--port 30303]
#
# Hasil: $CMU_SECRETS_DIR/<name>.nodekey (0600) + <name>.pub (publik), direktori 0700.
# count > 1 -> <name>-1.nodekey ... <name>-N.nodekey. Menolak menimpa file yang sudah ada.
# Alat: `bootnode` (geth alltools) bila ada, selain itu openssl. Kunci publik diverifikasi
# silang dengan alat kedua (openssl dan/atau ethers) dan harus identik.
set -euo pipefail
umask 077

SECRETS_DIR=${CMU_SECRETS_DIR:-$HOME/.cointmu-secrets/nodekeys}
ETHERS_DIR=${CMU_ETHERS_DIR:-$HOME/project/CointMU-CLI/node_modules/ethers}
# DER ECPrivateKey secp256k1 (RFC 5915): header sebelum 32 byte kunci, dan OID kurva sesudahnya.
DER_PREFIX=30740201010420
DER_PRIV_ONLY_PREFIX=302e0201010420
DER_CURVE_OID=a00706052b8104000a
KEY_HEX_LEN=64
PUB_HEX_LEN=128

die() { echo "gen-nodekey: $*" >&2; exit 1; }

name='' count=1 ip='' port=30303
while [ $# -gt 0 ]; do
  case $1 in
    --name) name=${2:?}; shift 2 ;;
    --count) count=${2:?}; shift 2 ;;
    --ip) ip=${2:?}; shift 2 ;;
    --port) port=${2:?}; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "argumen tidak dikenal: $1" ;;
  esac
done
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "--name wajib, hanya [A-Za-z0-9._-]"
[[ $count =~ ^[1-9][0-9]*$ ]] || die "--count harus bilangan >= 1"

# Kunci publik 128 hex dari file nodekey, via openssl (kunci lewat pipe, bukan argv).
pub_openssl() {
  { printf %s "$DER_PRIV_ONLY_PREFIX"; head -c "$KEY_HEX_LEN" "$1"; printf %s "$DER_CURVE_OID"; } \
    | xxd -r -p \
    | openssl ec -inform DER -pubout -outform DER -conv_form uncompressed 2>/dev/null \
    | xxd -p -c 256 | tail -c $((PUB_HEX_LEN + 1)) | head -c "$PUB_HEX_LEN"
}

# Kunci publik via ethers (SigningKey), bila ethers tersedia. Kunci dibaca dari file oleh node.
pub_ethers() {
  [ -f "$ETHERS_DIR/package.json" ] || return 1
  command -v node >/dev/null || return 1
  node -e '
    const { SigningKey } = require(process.argv[1]);
    const hex = require("fs").readFileSync(process.argv[2], "utf8").trim();
    process.stdout.write(new SigningKey("0x" + hex).publicKey.slice(4));' "$ETHERS_DIR" "$1"
}

# Tulis kunci baru ke $1 (sudah dipastikan belum ada). Kunci tidak pernah ke stdout/argv.
generate_key() {
  if command -v bootnode >/dev/null; then
    bootnode -genkey "$1"
    return
  fi
  local der
  der=$(openssl ecparam -name secp256k1 -genkey -noout -outform DER | xxd -p -c 256)
  [ "${der:0:${#DER_PREFIX}}" = "$DER_PREFIX" ] || die "format DER openssl tak terduga"
  printf %s "${der:${#DER_PREFIX}:$KEY_HEX_LEN}" > "$1"
}

# Cetak kunci publik setelah memastikan >= 2 alat (bila ada) memberi hasil sama.
verified_pub() {
  local key=$1 a b tool2
  a=$(pub_openssl "$key")
  if command -v bootnode >/dev/null; then
    b=$(bootnode -nodekey "$key" -writeaddress); tool2=bootnode
  elif b=$(pub_ethers "$key"); then
    tool2=ethers
  else
    echo "PERINGATAN: hanya openssl tersedia, verifikasi silang dilewati" >&2; b=$a; tool2=none
  fi
  [[ $a =~ ^[0-9a-f]{128}$ ]] || die "kunci publik openssl tidak valid untuk $key"
  [ "$a" = "$b" ] || die "kunci publik openssl != $tool2 untuk $key"
  echo "verifikasi: openssl == $tool2" >&2
  printf %s "$a"
}

mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
for i in $(seq 1 "$count"); do
  base=$name; [ "$count" -gt 1 ] && base=$name-$i
  key=$SECRETS_DIR/$base.nodekey
  [ -e "$key" ] && die "sudah ada, tidak ditimpa: $key"
  generate_key "$key"
  chmod 600 "$key"
  [[ $(cat "$key") =~ ^[0-9a-f]{64}$ ]] || { rm -f "$key"; die "kunci hasil tidak 64 hex"; }
  pub=$(verified_pub "$key")
  printf '%s\n' "$pub" > "$SECRETS_DIR/$base.pub"
  echo "$base: $key (0600)"
  echo "  pubkey     : $pub"
  echo "  fingerprint: ${pub:0:16}"
  [ -n "$ip" ] && echo "  bootnodes.txt:" && echo "    # $base" && echo "    enode://$pub@$ip:$port"
done
