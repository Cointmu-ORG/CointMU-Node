#!/usr/bin/env bash
# verify.sh --after-e: Cancun, Prague and Osaka, each at its own epoch (E, E+1, E+2), on geth and on
# Lighthouse. Source it after lib.sh. The caller sets el_url, bn_url and freeze, and defines ok and
# fail. Read-only.
# shellcheck disable=SC2154 # el_url, bn_url and freeze come from the caller

epoch_time() { echo $((genesis_time + $1 * SLOT_DURATION_MS / 1000 * SLOTS_PER_EPOCH)); }

block_json() { rpc "$el_url" eth_getBlockByNumber "[\"$(to_block_tag "$1")\",false]"; }
block_time() { hex_to_dec "$(block_json "$1" | json_get timestamp)"; }

# first_block_from <unix time> : the first PoS block at or after that time (slots can be empty).
first_block_from() {
  local lo hi mid
  lo=$(($(json_get block < "$freeze") + 1)) hi="$(hex_to_dec "$(rpc "$el_url" eth_blockNumber)")"
  while ((lo < hi)); do
    mid=$(((lo + hi) / 2))
    if (($(block_time "$mid") >= $1)); then hi=$mid; else lo=$((mid + 1)); fi
  done
  echo "$lo"
}

# check_el_fork <name> <epoch> <header field>... : the fork starts exactly at its epoch.
check_el_fork() {
  local name="$1" epoch="$2" number first parent field
  shift 2
  number="$(first_block_from "$(epoch_time "$epoch")")"
  first="$(block_json "$number")" parent="$(block_json $((number - 1)))"
  for field in "$@"; do
    if json_get "$field" <<< "$first" > /dev/null 2>&1 && ! json_get "$field" <<< "$parent" > /dev/null 2>&1; then
      ok "$name at epoch $epoch: $field starts with block $number"
    else
      fail "$name at epoch $epoch: $field does not start with block $number"
    fi
  done
}

# fork_version <name> : the rehearsal's (prefix R_) or, with FORK_VERSION_PREFIX empty, the real one.
fork_version() { local var="${FORK_VERSION_PREFIX-R_}$1_FORK_VERSION"; echo "${!var}"; }

check_cl_forks() {
  local schedule fork
  schedule="$(bn_get "$bn_url" /eth/v1/config/fork_schedule)" fork="$(bn_get "$bn_url" /eth/v1/beacon/states/head/fork)"
  python3 -I -c '
import json, sys
have = {f["current_version"]: f["epoch"] for f in json.loads(sys.argv[1])["data"]}
sys.exit(any(have.get(v) != e for v, e in zip(sys.argv[2::2], sys.argv[3::2])))' "$schedule" \
    "$(fork_version DENEB)" "$cancun" "$(fork_version ELECTRA)" "$prague" "$(fork_version FULU)" "$osaka" &&
    ok "beacon fork schedule: Deneb $cancun, Electra $prague, Fulu $osaka" ||
    fail "beacon fork schedule is not Deneb $cancun, Electra $prague, Fulu $osaka"
  [[ "$(json_get data.current_version <<< "$fork") $(json_get data.epoch <<< "$fork")" == "$(fork_version FULU) $osaka" ]] &&
    ok "head state is Fulu since epoch $osaka" || fail "head state is not Fulu since epoch $osaka"
}

check_osaka() {
  local config since max
  config="$(rpc "$el_url" eth_config)" || { fail "geth does not answer eth_config"; return; }
  since="$(json_get current.activationTime <<< "$config")" max="$(json_get current.blobSchedule.max <<< "$config")"
  [[ "$since" == "$(epoch_time "$osaka")" && "$max" == "$BPO_2_MAX_BLOBS" ]] &&
    json_get current.precompiles.P256VERIFY <<< "$config" > /dev/null 2>&1 &&
    ok "Osaka at epoch $osaka: active in geth, P256VERIFY present, blob limit $max" ||
    fail "Osaka at epoch $osaka: geth is on a config of time $since, blob limit $max"
}

check_forks() {
  local genesis_time cancun prague osaka head
  genesis_time="$(pin genesis_time)"
  cancun="$(pin e_epoch)"
  prague="$(pin prague_epoch)"
  osaka="$(pin osaka_epoch)"
  head="$(head_epoch "$bn_url")"
  ((head >= osaka)) || { fail "head epoch $head is before Osaka (epoch $osaka): wait, then re-run"; return; }
  check_cl_forks
  check_el_fork Cancun "$cancun" blobGasUsed parentBeaconBlockRoot
  check_el_fork Prague "$prague" requestsHash
  check_osaka
}
