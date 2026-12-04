#!/usr/bin/env bash
# Runs INSIDE the pinned Foundry container (started by seed.sh). Creates UI test data:
# 8 funded test accounts, a ring of ETH transfers, one ERC-20 (CMUT) and one ERC-721 (CMUNFT).
# Env: RPC_URL. Mounts: /secrets (ro), /contracts (rw build dir), /out (result JSON).
set -euo pipefail

readonly TEST_MNEMONIC=/secrets/test-mnemonic.txt
readonly ACCOUNT_COUNT=8
readonly FUND_ETH=100
readonly TRANSFER_ROUNDS=20
readonly TOKEN_SUPPLY_CMUT=1000000
readonly NFT_COUNT=5
# Foundry's default tip is 1 wei, below geth's --miner.gasprice default (1 mwei): such txs never
# get included. Wallets using eth_gasPrice / eth_maxPriorityFeePerGas are not affected.
readonly TIP=(--priority-gas-price 10000000) # 0.01 gwei, in wei

say() { printf '[seed] %s\n' "$*" >&2; }

# send_as_faucet <cast send args...> / send_as <test account index> <cast send args...>
send_as_faucet() { cast send "${TIP[@]}" --rpc-url "$RPC_URL" --mnemonic /secrets/mnemonic.txt --mnemonic-index 0 "$@" > /dev/null; }
send_as() { local i="$1"; shift; cast send "${TIP[@]}" --rpc-url "$RPC_URL" --mnemonic "$TEST_MNEMONIC" --mnemonic-index "$i" "$@" > /dev/null; }

addresses=()
for ((i = 0; i < ACCOUNT_COUNT; i++)); do
  addresses+=("$(cast wallet address --mnemonic "$TEST_MNEMONIC" --mnemonic-index "$i")")
done

say "funding $ACCOUNT_COUNT accounts with $FUND_ETH ETH each (skips any already holding that)"
for addr in "${addresses[@]}"; do
  whole_eth="$(cast balance --ether --rpc-url "$RPC_URL" "$addr")"
  ((${whole_eth%%.*} >= FUND_ETH)) && continue
  send_as_faucet --value "${FUND_ETH}ether" "$addr"
done

say "sending $TRANSFER_ROUNDS transfers between test accounts"
for ((n = 0; n < TRANSFER_ROUNDS; n++)); do
  from=$((n % ACCOUNT_COUNT))
  to=$(((n * 3 + 1) % ACCOUNT_COUNT))
  ((from != to)) || to=$(((to + 1) % ACCOUNT_COUNT))
  send_as "$from" --value "0.$((n + 1))ether" "${addresses[$to]}"
done

deploy() {
  forge create "${TIP[@]}" --root /contracts --rpc-url "$RPC_URL" --mnemonic "$TEST_MNEMONIC" --mnemonic-index 0 \
    --broadcast --json "$1" | sed -n 's/.*"deployedTo": *"\(0x[0-9a-fA-F]*\)".*/\1/p'
}

say "deploying DevToken and DevNft from test account 0"
token="$(deploy src/DevToken.sol:DevToken)"
nft="$(deploy src/DevNft.sol:DevNft)"
[[ -n "$token" && -n "$nft" ]] || { say "deploy failed"; exit 1; }

say "minting and moving CMUT"
send_as 0 "$token" 'mint(address,uint256)' "${addresses[0]}" "$(cast to-wei "$TOKEN_SUPPLY_CMUT")"
for ((i = 1; i <= 4; i++)); do
  send_as 0 "$token" 'transfer(address,uint256)' "${addresses[$i]}" "$(cast to-wei $((i * 1000)))"
done

say "minting $NFT_COUNT CMUNFT and moving two"
for ((i = 0; i < NFT_COUNT; i++)); do
  send_as 0 "$nft" 'mint(address)' "${addresses[$((i % 3))]}"
done
# Round-robin mint above: token 1 -> account 0, token 2 -> account 1.
send_as 0 "$nft" 'transferFrom(address,address,uint256)' "${addresses[0]}" "${addresses[5]}" 1
send_as 1 "$nft" 'transferFrom(address,address,uint256)' "${addresses[1]}" "${addresses[6]}" 2

{
  printf '{\n  "erc20": "%s",\n  "erc721": "%s",\n  "test_accounts": [' "$token" "$nft"
  printf '"%s",' "${addresses[@]}" | sed 's/,$//'
  printf ']\n}\n'
} > /out/seed.json
say "done: $(tr -d '\n ' < /out/seed.json)"
