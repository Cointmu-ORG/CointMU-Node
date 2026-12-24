#!/usr/bin/env bash
# Checks of an upgraded geth 1.17 (upgrade-el.sh, both modes). Source it after lib.sh.

# check_at_n <rpc url> <state dir> <what> : head = N, hash and stateRoot = freeze.json, the balance
# sample at N (G1), and old blocks still served (G8).
check_at_n() {
  local url="$1" state="$2" what="$3" n block number
  n="$(json_get block < "$state/freeze.json")"
  [[ "$(hex_to_dec "$(rpc "$url" eth_blockNumber)")" == "$n" ]] || die "1.17 head is not N=$n (G1)"
  block="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$n")\",false]")"
  [[ "$(json_get hash <<< "$block")" == "$(json_get hash < "$state/freeze.json")" ]] || die "hash(N) differs (G1)"
  [[ "$(json_get stateRoot <<< "$block")" == "$(json_get state_root < "$state/freeze.json")" ]] || die "stateRoot(N) differs (G1)"
  python3 -I "$PY_DIR/balance_sample.py" compare --rpc "$url" --sample "$state/balances-N.json" ||
    die "balance sample differs at N (G1)"
  for number in 1 $((n / 2)) "$n"; do
    block="$(rpc "$url" eth_getBlockByNumber "[\"$(to_block_tag "$number")\",true]")"
    [[ "$block" != null && "$(json_get number <<< "$block")" == "$(to_block_tag "$number")" ]] ||
      die "block $number not served by 1.17 (G8)"
  done
  log "1.17.11 on the $what: head N=$n, hash and stateRoot equal, sample equal, blocks 1, $((n / 2)), $n served"
}
