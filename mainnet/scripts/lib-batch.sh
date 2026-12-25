#!/usr/bin/env bash
# Unsigned batches for the maintainers' offline signer (offline-sign/). Source it after lib.sh; do
# not run it. Nothing here holds a key or sends a transaction.
# shellcheck disable=SC2034 # the constants below are read by the scripts that source this file

# 1912's base fee is near zero and its miners take a tip of 1 gwei or more. The signer's cap is 10 gwei.
readonly BATCH_GAS_PRICE_WEI=3000000000
# The creation took 2,146,480 by eth_estimateGas (plan 4.5).
readonly DEPOSIT_CONTRACT_GAS_LIMIT=2500000

# So many blocks on top, and a block or a nonce on PoW counts as final (the servers mine alone then).
readonly CONFIRMATIONS=12

# require_chain_1912 <rpc url>
require_chain_1912() { [[ "$(rpc "$1" eth_chainId)" == "$CHAIN_ID_1912" ]] || die "$1 is not chain 1912"; }

# require_next_nonce <rpc url> <address> <nonce> : the nonce given by the maintainer is the account's
# next one on the chain, and nothing of that account is pending.
require_next_nonce() {
  local latest pending
  [[ "$3" =~ ^[0-9]+$ ]] || die "--nonce '$3' is not a whole number"
  latest="$(hex_to_dec "$(rpc "$1" eth_getTransactionCount "[\"$2\",\"latest\"]")")" || die "cannot read the nonce of $2"
  pending="$(hex_to_dec "$(rpc "$1" eth_getTransactionCount "[\"$2\",\"pending\"]")")" || die "cannot read the pending nonce of $2"
  [[ "$latest" == "$pending" ]] || die "$2 has pending transactions (nonce $latest mined, $pending pending): wait, then re-run"
  [[ "$latest" == "$3" ]] || die "the next nonce of $2 is $latest on the chain, not $3"
}

# require_new_file <path>
require_new_file() { [[ ! -e "$1" ]] || die "$1 exists already: it is not overwritten"; }
