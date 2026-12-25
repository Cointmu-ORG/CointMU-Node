#!/usr/bin/env bash
# What the PoS stack needs on a production server before anything starts. Source it after lib-pos.sh
# and pos_load mainnet.
# shellcheck disable=SC2154,SC2034 # pos_* come from lib-pos.sh; the constants are read by the callers

readonly RENDERED_CONFIG="$MAINNET_DIR/chain-config"
readonly FREEZE_JSON="$MAINNET_STATE_DIR/freeze.json"
readonly PASSED_FILE="$POS_DIR/geth/.passed"

# check_pins <dir> : genesis.json, config.yaml and genesis.ssz are the pinned ones.
check_pins() { (cd "$1" && grep -E '^[0-9a-f]{64} ' pins.txt | sha256sum --quiet -c) || die "$1 differs from its pins.txt"; }

require_frozen() {
  [[ -e "$MAINNET_STATE_DIR/freeze-steps/stop" ]] || die "this server is not frozen: freeze.sh --production stop first"
  [[ -s "$FREEZE_JSON" ]] || die "no $FREEZE_JSON"
  (cd "$MAINNET_STATE_DIR" && sha256sum --quiet -c freeze.json.sha256) || die "freeze.json does not match its sha256"
  ! pgrep -u "$PROD_USER" -x geth > /dev/null || die "the old geth runs: nothing may be mined on top of N"
}

create_users() {
  local user
  getent group "$POS_GROUP" > /dev/null || run groupadd --system "$POS_GROUP"
  for user in "$POS_GETH_USER" "$POS_BN_USER" "$POS_VC_USER"; do
    id "$user" > /dev/null 2>&1 || run useradd --system --no-create-home --shell /usr/sbin/nologin --gid "$POS_GROUP" "$user"
  done
  run install -d -m 755 "$POS_DIR" "$pos_state_dir" "$pos_peers_dir"
  run install -d -m 700 -o "$POS_GETH_USER" -g "$POS_GROUP" "$pos_geth_dir"
  run install -d -m 700 -o "$POS_BN_USER" -g "$POS_GROUP" "$pos_bn_dir"
  run install -d -m 700 -o "$POS_VC_USER" -g "$POS_GROUP" "$pos_vc_dir"
}

# require_new_fork_versions <config.yaml> : after a rollback the same 63 deposits give the same
# genesis_validators_root, and the epochs start at 0 again. Only other fork versions make the signatures of
# the first attempt worthless on this chain, and so its slashing DBs unnecessary. GENESIS_FORK_VERSION must
# stay: the deposits are signed with it (rule R19).
require_new_fork_versions() {
  local aside
  for aside in "$POS_DIR".rolled-back-*/; do
    [[ -e "$aside/vc/.started" ]] || continue # nothing was signed there
    python3 -I "$PY_DIR/chain_config.py" new-versions --old "$aside/chain-config/config.yaml" --new "$1" ||
      die "$aside signed with these fork versions: change ALTAIR to FULU in config/fork-schedule.env and render again (mainnet/README.md, second attempt)"
  done
}

# install_chain_config : the stack's own copy, which a git checkout cannot change. Once this server's
# validator client has started, only move-e.sh changes it.
install_chain_config() {
  [[ -s "$RENDERED_CONFIG/pins.txt" ]] || die "no $RENDERED_CONFIG/pins.txt: render-chain-config.sh first"
  check_pins "$RENDERED_CONFIG"
  require_new_fork_versions "$RENDERED_CONFIG/config.yaml"
  if [[ -s "$pos_cc_dir/genesis.json" ]] && cmp -s "$RENDERED_CONFIG/genesis.json" "$pos_cc_dir/genesis.json" &&
    cmp -s "$RENDERED_CONFIG/config.yaml" "$pos_cc_dir/config.yaml" && cmp -s "$RENDERED_CONFIG/genesis.ssz" "$pos_cc_dir/genesis.ssz"; then
    return
  fi
  [[ ! -e "$pos_vc_dir/.started" ]] || die "$pos_cc_dir differs from $RENDERED_CONFIG and the validators have started: only move-e.sh may change it"
  run rsync -a --delete --chmod=D755,F644 "$RENDERED_CONFIG/" "$pos_cc_dir/"
}
