#!/usr/bin/env bash
# Renders EL + CL genesis into the genesis volume with a fresh timestamp, then creates the
# validator keystores. Refuses to overwrite an existing genesis: use reset.sh for that.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

[[ -s "$SECRETS_DIR/mnemonic.txt" ]] || die "no secrets yet: run scripts/init-secrets.sh"
genesis_exists && die "genesis already exists in volume $GENESIS_VOLUME (use reset.sh)"

WITHDRAWAL_ADDRESS="$(cast_run wallet address --mnemonic /secrets/test-mnemonic.txt --mnemonic-index 0)"
GENESIS_TIMESTAMP="$(date +%s)"
export WITHDRAWAL_ADDRESS GENESIS_TIMESTAMP

# The generator runs with `set -x` and echoes the mnemonic, so its output goes to a root-only log.
gen_log="$SECRETS_DIR/genesis-gen.log"
log "generating genesis (timestamp $GENESIS_TIMESTAMP, withdrawal/fee address $WITHDRAWAL_ADDRESS)"
if ! EL_AND_CL_MNEMONIC="$(cat "$SECRETS_DIR/mnemonic.txt")" \
  dc run --rm -e EL_AND_CL_MNEMONIC genesis all > "$gen_log" 2>&1; then
  chmod 600 "$gen_log"
  die "genesis generator failed, see $gen_log"
fi
chmod 600 "$gen_log"

# Scrub the rendered mnemonic from the shared volume; record the public fee/withdrawal address.
# The mnemonic goes in on stdin, so it is checked for without landing in argv.
docker run --rm -i --network none -v "$GENESIS_VOLUME:/g" --entrypoint sh "$NGINX_IMAGE" -c \
  "rm -rf /g/metadata/mnemonics.yaml /g/jwt \
   && echo '$WITHDRAWAL_ADDRESS' > /g/metadata/withdrawal_address.txt \
   && read -r m && ! grep -rqF \"\$m\" /g" < "$SECRETS_DIR/mnemonic.txt" \
  || die "mnemonic still present in volume $GENESIS_VOLUME"

"$(dirname "$0")/init-keys.sh"
log "genesis ready"
