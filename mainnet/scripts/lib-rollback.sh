#!/usr/bin/env bash
# What rollback.sh does to the old kit (migration plan 4.10): the frozen datadirs and the start
# scripts. Source it after lib.sh, lib-freeze.sh and lib-prod.sh; do not run it.
# shellcheck disable=SC2154 # backup (the archive's directory) comes from rollback.sh

# The line of a start script that runs geth, up to its first argument.
readonly GETH_LINE='^[[:space:]]*(exec[[:space:]]+)?(nice -n [0-9]+[[:space:]]+)?([^[:space:]"#]*/)?geth[[:space:]]+'
readonly RESTORE_DIR="$PROD_DIR/.rollback-restore"

# start_script <app> : the script PM2 runs for it, only if a flag can be added to it safely.
start_script() {
  local file lines
  file="$(prod_app_field "$1" pm_exec_path)" || die "PM2 of $PROD_USER does not tell the script of $1"
  [[ -f "$file" ]] || die "$1 has no start script $file"
  lines="$(grep -cE "$GETH_LINE" "$file" || true)"
  [[ "$lines" == 1 ]] || die "$file has $lines lines that start geth, not 1: the pin (step 'pin') must be added by hand"
  printf '%s\n' "$file"
}

# pin_script <app> <block>=<hash> : adds the flag to its start script. geth 1.10.26 then drops every peer
# that has another block at that number. The first version of the script stays in the state directory.
pin_script() {
  local file flag="--eth.requiredblocks $2" text
  file="$(start_script "$1")" || exit 1
  if grep -qF -- "$flag" "$file"; then log "$file has the pin already"; return; fi
  ! grep -qF -- --eth.requiredblocks "$file" || die "$file pins another block: check it by hand"
  cp -p "$file" "$DONE_DIR/$(basename "$file").before-pin"
  text="$(sed -E "s,($GETH_LINE),\1$flag ," "$file")"
  printf '%s\n' "$text" > "$file" # in place: owner and mode stay
}

# check_at_n <datadir> <geth> : N, its hash and the balances, in an empty network namespace.
check_at_n() {
  unshare -n -- "$MAINNET_DIR/scripts/backup.sh" inside-namespace "$backup" --sample "$backup/balances-N.json" --geth "$2" --out "$1"
}

unpack_kit() {
  rm -rf --one-file-system -- "${RESTORE_DIR:?}"
  install -d -m 755 "$RESTORE_DIR"
  tar --zstd -xf "$backup/kit.tar.zst" -C "$RESTORE_DIR" ./bin/geth
}

# restore_chaindata <datadir> : replaces only geth/chaindata, so the node key and the peer list stay.
# The archive is unpacked and checked before the old chaindata is moved aside; nothing is deleted.
restore_chaindata() {
  local datadir="$1" live="$PROD_DIR/$1/geth" aside
  install -d "$RESTORE_DIR/$datadir"
  tar --zstd -xf "$backup/$datadir.tar.zst" -C "$RESTORE_DIR/$datadir" geth/chaindata
  chown -R "$(stat -c %u:%g "$PROD_DIR/$datadir")" "$RESTORE_DIR/$datadir"
  check_at_n "$RESTORE_DIR/$datadir" "$RESTORE_DIR/bin/geth" || die "the archive of $datadir is not at N: the old data are unchanged"
  aside="$live/chaindata.before-rollback-$(date -u +%Y%m%dT%H%M%SZ)"
  [[ ! -e "$live/chaindata" ]] || mv "$live/chaindata" "$aside"
  mv "$RESTORE_DIR/$datadir/geth/chaindata" "$live/chaindata"
  log "$datadir: chain data from the archive; the old ones are in $aside"
}
