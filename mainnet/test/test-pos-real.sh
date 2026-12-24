#!/usr/bin/env bash
# The PoS scripts with the real geth 1.17.11 and Lighthouse v8.3.3 (paths in GETH117 and LIGHTHOUSE), as the
# rehearsal's two pairs on 127.0.0.1: trusted peers after a restart of either side (Rehearsal 1 found that a pair
# did not reconnect), the validator client's start conditions, and its exit codes. `docker` is a shim that runs the
# programs directly. The chain is the devnet's genesis on throwaway datadirs: no block, no key, no transaction.
#   CI: sudo env GETH117=... LIGHTHOUSE=... unshare -n mainnet/test/test-pos-real.sh
# shellcheck disable=SC2154 # the pos_* variables come from pos_load in the patched copy
set -euo pipefail
: "${GETH117:?path to geth 1.17.11}" "${LIGHTHOUSE:?path to lighthouse v8.3.3}"
export GETH117 LIGHTHOUSE
[[ $EUID != 0 ]] || ip link set lo up
# shellcheck source=lib-test.sh
source "$(dirname "$0")/lib-test.sh"
readonly RECONNECT_SECONDS=120

cp -R "$mainnet" "$work/mainnet"
patched="$work/mainnet"
sed -i 's/^require_root() {$/&\n  return 0/' "$patched/scripts/lib.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$patched/host/rehearsal-fw.sh" # its rules need a real host; test-g12.sh covers them
sed -i "s#/run/lock/#$work/#" "$patched/host/pos-run.sh"
r="$work/rehearsal"
cp "$mainnet/config/rehearsal.env" "$work/config/rehearsal.env"
sed -i -e "s#^REHEARSAL_DIR=.*#REHEARSAL_DIR=$r#" -e "s#^REHEARSAL_SECRETS_DIR=.*#REHEARSAL_SECRETS_DIR=$work/secrets#" \
  -e "s#^REHEARSAL_USER=.*#REHEARSAL_USER=$(id -un)#" "$work/config/rehearsal.env"
mkdir -p "$r/state/pos-a" "$r/state/pos-b" "$r/state/peers-a" "$r/state/peers-b" "$r/chain-config" "$r/bn" "$r/bn-b" "$r/vc-a" "$work/secrets"
openssl rand -hex 32 > "$work/secrets/jwt.hex"
echo 0x1111111111111111111111111111111111111111 > "$r/state/pos-a/fee-recipient"
cp "$mainnet/../devnet/chain-config/"{config.yaml,genesis.json,genesis.ssz} "$r/chain-config/"
echo 0 | tee "$r/chain-config/deploy_block.txt" > "$r/chain-config/deposit_contract_block.txt"
for name in el117 el117-b; do
  "$GETH117" init --datadir "$r/$name" "$r/chain-config/genesis.json" 2> /dev/null
  echo "$r/$name" > "$r/state/$name-datadir"
done

# docker: `run` starts the program with the container paths replaced, and keeps its exit code and log.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
d="${STUB_DIR:?}" name="${*: -1}"
alive() { [[ -e "$d/$1.pid" ]] && kill -0 "$(cat "$d/$1.pid")" 2> /dev/null; }
case "$1" in
  ps) for f in "$d"/*.pid; do n="$(basename "$f" .pid)"; [[ "$*" != *"^$n\$"* ]] || echo "$n"; done ;;
  inspect) [[ -e "$d/$name.pid" ]] || exit 1
    if [[ "$3" == *Running* ]]; then alive "$name" && echo true || echo false; else cat "$d/$name.code"; fi ;;
  logs) cat "$d/$name.log" ;;
  rm) ! alive "$name" || exit 1; for ext in pid code log data; do rm -f "${d:?}/${name:?}.$ext"; done ;;
  stop) kill -TERM "$(cat "$d/$name.pid")"; while alive "$name"; do sleep 0.2; done; while [[ ! -e "$d/$name.code" ]]; do sleep 0.1; done ;;
  exec) datadir="$(cat "$d/$4.data")"; exec "$GETH117" attach --exec "$8" "$datadir/geth.ipc" ;;
  run) shift; map=() name=""
    while [[ "$1" == -* ]]; do
      case "$1" in
        --name) name="$2" ;;
        -v) IFS=: read -r from to _ <<< "$2"; map+=("$to=$from"); [[ "$to" != /data ]] || echo "$from" > "$d/$name.data" ;;
      esac
      shift 2
    done
    image="$1" args=(); shift
    for arg in "$@"; do for m in "${map[@]}"; do arg="${arg//"${m%%=*}"/"${m#*=}"}"; done; args+=("$arg"); done
    # The devnet's genesis is weeks old, 1912's is new when the stack starts.
    if [[ "$image" == sigp/* ]]; then program="$LIGHTHOUSE"; args=("${args[@]:1}"); [[ "${args[0]}" != bn ]] || args+=(--allow-insecure-genesis-sync --ignore-ws-check); else program="$GETH117"; fi
    "$program" "${args[@]}" > "$d/$name.log" 2>&1 & echo $! > "$d/$name.pid"
    wait $!; code=$?; echo "$code" > "$d/$name.code"; exit "$code" ;;
esac
EOF
chmod +x "$work/bin/docker"
cleanup() {
  local pid_file
  for pid_file in "$work/docker/"*.pid; do kill -TERM "$(cat "$pid_file")" 2> /dev/null || true; done
  sleep 3
  kill "$fake_pid" "$fake2_pid" 2> /dev/null || true
  rm -rf "${work:?}"
}
trap cleanup EXIT

run() { "$patched/host/pos-run.sh" "$1" "$2" >> "$work/run.log" 2>&1 & }
stop() { "$patched/host/pos-run.sh" "$1" "$2" --stop; }
# in_pos <instance> <function> [args...] : a function of the libraries, for that instance.
in_pos() { (set -euo pipefail; source "$patched/scripts/lib.sh"; source "$patched/scripts/lib-pos.sh"; source "$patched/scripts/lib-vc.sh"; pos_load "$1"; shift; "$@"); }
bn_answers() { bn_get "$pos_bn_url" /eth/v1/node/identity > /dev/null && [[ "$(rpc "$pos_el_url" eth_blockNumber)" == 0x0 ]]; }
up() { in_pos "$1" wait_until 60 1 "$1" bn_answers; }
counts() { [[ "$(peers_on_chain)" == "$1" && "$(rpc "$pos_el_url" net_peerCount)" == "0x$1" ]]; }
peered() { local started=$SECONDS; in_pos "$1" wait_until "$RECONNECT_SECONDS" 1 "peers of $1" counts 1 && echo "both layers after $((SECONDS - started))s"; }
restart() { for role in bn geth; do stop "$1" "$role"; done; in_pos "$2" wait_until 60 1 "$2 alone" counts 0; run "$1" geth; run "$1" bn; up "$1"; }

for i in r-a r-b; do run "$i" geth; run "$i" bn; done
expect "pair a starts" 0 "" up r-a
expect "pair b starts" 0 "" up r-b
root="$(in_pos r-a eval 'bn_get "$pos_bn_url" /eth/v1/beacon/genesis | json_get data.genesis_validators_root')"
printf 'genesis_time=1000\ngenesis_validators_root=%s\n' "$root" > "$r/chain-config/pins.txt"
expect "a's identity for b" 0 "" in_pos r-a write_identity "$r/state/peers-b/a.json" a
expect "b's identity for a" 0 "" in_pos r-b write_identity "$r/state/peers-a/b.json" b
sleep 5
expect "without pos-peers.sh they do not know each other" 0 "" in_pos r-a counts 0
expect "a validator client would wait" 0 "0 of 1 trusted peer" in_pos r-a vc_missing
expect "pos-peers.sh" 0 "" "$patched/host/pos-peers.sh" r-a r-b
expect "both layers connect" 0 "both layers" peered r-a
expect "the start conditions are met with the real answers" 0 "^ready$" in_pos r-a eval 'm="$(vc_missing)"; echo "${m:-ready}"'

restart r-a r-b
expect "a restarts: b finds it again without help" 0 "both layers after" peered r-b; cat "$work/out"
# A node forgets its peers over its own restart; its timer adds them again within a minute.
expect "the timer's next run on a" 0 "" "$patched/host/pos-peers.sh" r-a
restart r-b r-a
expect "b restarts: a finds it again without help" 0 "both layers after" peered r-a; cat "$work/out"
expect "what the timer does on b is accepted again" 0 "" "$patched/host/pos-peers.sh" r-b
for i in r-a r-b; do for role in bn geth; do stop "$i" "$role"; done; done
for i in r-a r-b; do run "$i" geth; run "$i" bn; done; up r-a; up r-b
expect "both restart: the timer's next run connects them" 0 "" "$patched/host/pos-peers.sh" r-a r-b
expect "again on both layers" 0 "both layers after" peered r-a; cat "$work/out"

# ---- the real validator client's exit codes ------------------------------------------------------------------------
touch "$r/vc-a/.started"; mkdir -p "$r/vc-a/validators" "$r/vc-a/secrets"
vc_up() { pos_running vc && grep -qi "beacon node" "$STUB_DIR/$pos_vc_name.log"; }
run r-a vc; vc_pid=$!
expect "the validator client starts (no keys)" 0 "" in_pos r-a wait_until 60 1 "vc" vc_up
expect "a clean stop" 0 "" stop r-a vc
expect "ends with exit 0" 0 "" wait "$vc_pid"
expect "and is not a reason to hold" 0 "^not held$" "$patched/host/pos-vc.sh" r-a status
echo "not yaml: [" > "$r/vc-a/validators/validator_definitions.yml"
expect "a failure of the client itself is exit 1" 1 "" "$patched/host/pos-run.sh" r-a vc
expect "after which it stays down" 78 "HELD" "$patched/host/pos-run.sh" r-a vc

((failures == 0)) || { tail -20 "$work/run.log"; echo "$failures failed"; exit 1; }
echo "all passed"
