#!/usr/bin/env bash
# Copies the devnet chain config (N12) from the genesis volume into <out dir>, with the file names
# the CointMU App pins, and prints each file's sha256 and the app's chainParams. The devnet is
# isolated, so the boot ENR and bootnode lists are empty files. Read-only on the chain.
# Usage: export-chain-config.sh <out dir>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_root

readonly APP_FILES=(config.yaml genesis.ssz genesis.json boot_enr.yaml bootnodes.txt)

out="${1:-}"
[[ -n "$out" ]] || die "usage: $0 <out dir>"
genesis_exists || die "no genesis in volume $GENESIS_VOLUME"
install -d -m 755 "$out"

docker run --rm --network none -v "$GENESIS_VOLUME:/g:ro" -v "$(realpath "$out"):/out" \
  --entrypoint sh "$NGINX_IMAGE" -c \
  'cp /g/metadata/config.yaml /g/metadata/genesis.ssz /g/metadata/genesis.json /out/ &&
   : > /out/boot_enr.yaml && : > /out/bootnodes.txt'

meta() {
  docker run --rm --network none -v "$GENESIS_VOLUME:/g:ro" --entrypoint cat "$NGINX_IMAGE" \
    "/g/metadata/$1"
}

(cd "$out" && sha256sum "${APP_FILES[@]}")
python3 - "$out/config.yaml" "$(meta genesis_validators_root.txt)" \
  "$(meta deposit_contract.txt)" "$(meta deposit_contract_block.txt)" <<'PY'
import json, re, sys
config = open(sys.argv[1]).read()
def value(key):
    found = re.search(rf"^{key}:\s*'?([^'\s#]+)", config, re.M)
    if not found:
        sys.exit(f"{key} missing from config.yaml")
    return found.group(1)
min_genesis = int(value("MIN_GENESIS_TIME"))
params = {
    "genesisValidatorsRoot": sys.argv[2].strip(),
    "beaconGenesisTime": min_genesis + int(value("GENESIS_DELAY")),
    "slotDurationMs": int(value("SLOT_DURATION_MS")),
    "depositContract": {"address": sys.argv[3].strip(), "block": int(sys.argv[4].strip())},
}
assert params["depositContract"]["address"].lower() == value("DEPOSIT_CONTRACT_ADDRESS").lower()
print(json.dumps(params, indent=2))
PY
