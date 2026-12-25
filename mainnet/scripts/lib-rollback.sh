#!/usr/bin/env bash
# What rollback.sh does to the old kit (migration plan 4.10): the frozen datadirs and the start
# scripts. Source it after lib.sh, lib-freeze.sh and lib-prod.sh; do not run it.
# shellcheck disable=SC2154 # backup (the archive's directory) comes from rollback.sh

# The line of a start script that runs geth, up to its first argument.
readonly GETH_LINE='^[[:space:]]*(exec[[:space:]]+)?(nice -n [0-9]+[[:space:]]+)?([^[:space:]"#]*/)?geth[[:space:]]+'
# host/pos-alert.sh
readonly ALERT_DIR=/var/lib/cointmu-mainnet-alert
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
# that has another block at that number. The pin of an earlier rollback stays: the flag takes a list.
# The first version of the script stays in the state directory.
pin_script() {
  local file flag="--eth.requiredblocks $2" text
  file="$(start_script "$1")" || exit 1
  if grep -qF -- "$flag" "$file"; then log "$file has the pin already"; return; fi
  cp -p "$file" "$DONE_DIR/$(basename "$file").before-pin"
  if grep -qF -- --eth.requiredblocks "$file"; then text="$(sed "s,--eth\.requiredblocks ,&$2\,," "$file")"
  else text="$(sed -E "s,($GETH_LINE),\1$flag ," "$file")"; fi
  grep -qF -- "$flag" <<< "$text" || die "$file: the pin could not be added; add it by hand"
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

# set_pos_stack_aside : the PoS stack of this attempt, its slashing DBs and their copies included, moves to
# POS_DIR.rolled-back-<time>. A second attempt then starts with new ones; lib-pos-host.sh
# require_new_fork_versions makes that safe. Nothing is deleted but containers, whose logs are kept, and
# the alert's flags, which would keep the next attempt's alert silent.
set_pos_stack_aside() {
  local name left aside
  [[ -d "$POS_DIR" ]] || return 0
  left="$(docker ps --format '{{.Names}}' --filter 'name=^cmu-pos-')" || die "docker does not answer"
  [[ -z "$left" ]] || die "still running: $left"
  install -d -m 700 "$POS_DIR/logs"
  # The last container of the validator client would hold the next first start (lib-vc.sh).
  while read -r name; do
    [[ -n "$name" ]] || continue
    docker logs "$name" > "$POS_DIR/logs/$name.log" 2>&1 || die "cannot save the log of $name"
    docker rm "$name" > /dev/null
  done <<< "$(docker ps -a --format '{{.Names}}' --filter 'name=^cmu-pos-')"
  [[ ! -e "$MAINNET_SECRETS_DIR/slashing-backup" ]] || mv "$MAINNET_SECRETS_DIR/slashing-backup" "$POS_DIR/slashing-backup"
  rm -f "$ALERT_DIR"/active.* "$ALERT_DIR/head"
  aside="$POS_DIR.rolled-back-$(date -u +%Y%m%dT%H%M%SZ)"
  mv -T "$POS_DIR" "$aside"
  log "the PoS stack of this attempt is in $aside: never start anything from it, and never delete its vc directory"
}
