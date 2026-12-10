#!/usr/bin/env bash
# One-screen health view: containers, chain progress, validators, finality, clock, disk, memory.
# Prints WARN lines for problems and still exits 0, so it is safe to run in a loop.
set -uo pipefail
source "$(dirname "$0")/lib.sh"

readonly MIN_FREE_DISK_GB=5
readonly BYTES_PER_GB=$((1024 * 1024 * 1024))

beacon() { curl -sf -m 5 "$(beacon_url)$1"; }

section() { printf '\n== %s\n' "$1"; }

show_containers() {
  section containers
  dc ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}'
  local svc
  for svc in geth beacon vc vc-offline beacon-proxy geth-nimbus nimbus; do
    [[ "$(dc ps -q --status running "$svc")" ]] || warn "$svc is not running"
  done
}

show_execution() {
  section execution
  local chain block
  chain="$(rpc eth_chainId)" || { warn "RPC $(rpc_url) not answering"; return; }
  block="$(rpc eth_blockNumber)"
  printf 'chainId %d  block %d\n' "$chain" "$block"
}

show_beacon() {
  section beacon
  local syncing finality
  syncing="$(beacon /eth/v1/node/syncing)" || { warn "beacon API $(beacon_url) not answering"; return; }
  printf 'head_slot %s  is_syncing %s  el_offline %s\n' \
    "$(json_get data.head_slot <<<"$syncing")" "$(json_get data.is_syncing <<<"$syncing")" \
    "$(json_get data.el_offline <<<"$syncing")"
  finality="$(beacon /eth/v1/beacon/states/head/finality_checkpoints)"
  printf 'justified epoch %s  finalized epoch %s\n' \
    "$(json_get data.current_justified.epoch <<<"$finality")" \
    "$(json_get data.finalized.epoch <<<"$finality")"
  beacon /eth/v1/beacon/states/head/validators | python3 -c '
import collections, json, sys
data = json.load(sys.stdin)["data"]
counts = collections.Counter(v["status"] for v in data)
print("validators", len(data), dict(counts))'
}

show_clock() {
  section clock
  local synced
  synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
  echo "NTPSynchronized=$synced"
  [[ "$synced" == "yes" ]] || warn "clock not NTP-synchronized: slots and attestations will drift"
}

show_disk() {
  section disk
  # Volume rows of `docker system df -v`: NAME LINKS SIZE.
  docker system df -v | awk -v p="^${COMPOSE_PROJECT_NAME}_" '$1 ~ p {print $1 "\t" $3}'
  local free_bytes
  free_bytes="$(df --output=avail -B1 /var/lib/docker | tail -1)"
  printf 'free disk %d GB\n' "$((free_bytes / BYTES_PER_GB))"
  ((free_bytes >= MIN_FREE_DISK_GB * BYTES_PER_GB)) || warn "free disk below ${MIN_FREE_DISK_GB} GB"
}

show_memory() {
  section memory
  local ids
  ids="$(dc ps -q)"
  [[ -n "$ids" ]] || return
  # shellcheck disable=SC2086 # one argument per container id
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $ids
  free -h | head -2
}

show_containers
show_execution
show_beacon
show_clock
show_disk
show_memory
exit 0
