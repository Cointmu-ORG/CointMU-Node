#!/usr/bin/env bash
# Shared by the offline test suites: expect(), a throwaway config dir, two fake RPC servers on
# 127.0.0.1 and stubs for docker and pgrep. Source it; do not run it.
# shellcheck disable=SC2034 # the variables below are read by the suites that source this file

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mainnet="$here/.."
work="$(mktemp -d)"
fake_pid=""
fake2_pid=""
trap 'kill "$fake_pid" "$fake2_pid" 2> /dev/null || true; rm -rf "$work"' EXIT
failures=0

readonly FUNDER=0xAAaA000000000000000000000000000000000001
readonly WITHDRAWAL=0x0f51bb10119727a7e5eA3538074fb341F56B09Ad
readonly DEPOSIT_CONTRACT=0x4242424242424242424242424242424242424242

# expect <name> <exit code> <output pattern or ""> <command...>
expect() {
  local name="$1" want="$2" pattern="$3" got=0
  shift 3
  # Not `cmd || got=$?`: that context would switch errexit off inside the scripts' steps.
  set +e
  "$@" > "$work/out" 2>&1
  got=$?
  set -e
  if [[ "$got" == "$want" ]] && { [[ -z "$pattern" ]] || grep -qE -- "$pattern" "$work/out"; }; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got (want $want), pattern '$pattern'"; sed 's/^/     /' "$work/out"
    failures=$((failures + 1))
  fi
}

# ---- fake environment ----------------------------------------------------------------------------
mkdir -p "$work/bin" "$work/docker" "$work/config" "$work/rehearsal"
echo '{}' > "$work/scenario.json"
echo '{}' > "$work/scenario2.json"
# A second fake stands for the second beacon node (bn-b).
python3 -I "$here/fake-rpc.py" "$work/scenario.json" "$work/port" &
fake_pid=$!
python3 -I "$here/fake-rpc.py" "$work/scenario2.json" "$work/port2" &
fake2_pid=$!
for _ in $(seq 50); do [[ -s "$work/port" && -s "$work/port2" ]] && break; sleep 0.1; done
port="$(cat "$work/port")" port2="$(cat "$work/port2")"
url="http://127.0.0.1:$port"

cp "$mainnet/config/images.env" "$mainnet/config/requirements-bls.txt" "$mainnet/config/docker.env" "$work/config/"
sed 's/^MIN_GENESIS_ACTIVE_VALIDATOR_COUNT=.*/MIN_GENESIS_ACTIVE_VALIDATOR_COUNT=2/' \
  "$mainnet/config/fork-schedule.env" > "$work/config/fork-schedule.env"
sed -e "s#^REHEARSAL_DIR=.*#REHEARSAL_DIR=$work/rehearsal#" -e "s#^REHEARSAL_LOG_DIR=.*#REHEARSAL_LOG_DIR=$work/rehearsal/logs#" \
  -e "s#^R_EL110_HTTP_PORT=.*#R_EL110_HTTP_PORT=$port#" -e "s#^R_RO_HTTP_PORT=.*#R_RO_HTTP_PORT=$port#" \
  -e "s#^R_BN_HTTP_PORT=.*#R_BN_HTTP_PORT=$port#" -e "s#^R_BN2_HTTP_PORT=.*#R_BN2_HTTP_PORT=$port2#" \
  "$mainnet/config/rehearsal.env" > "$work/config/rehearsal.env"
host_env() {
  cat > "$work/config/host.env" << EOF
SERVER_LABEL=${1:-srv-c}
HOST_NAME=${2:-$(hostname -s)}
HOST_MACHINE_ID=test-machine
DEPLOYER_ADDRESS=0x000000000000000000000000000000000000dEaD
PROD_P2P_PORTS="30303 30304"
EOF
}
host_env
printf 'WITHDRAWAL_ADDRESS=%s\nDEPOSIT_FUNDERS="%s"\n' "$WITHDRAWAL" "$FUNDER" > "$work/config/deposits.env"
echo test-machine > "$work/machine-id"

# docker stub: running containers in docker/running, their args in docker/args.<name>.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
d="$STUB_DIR"
case "$1" in
  ps) cat "$d/running" 2> /dev/null; exit 0 ;;
  inspect)
    name="${*: -1}"
    if [[ "$3" == *Running* ]]; then grep -qx -- "$name" "$d/running" 2> /dev/null && echo true || echo false
    else cat "$d/args.$name" 2> /dev/null; fi ;;
  exec)
    # geth attach makes a directory under HOME, which the rehearsal uid cannot do in / (Rehearsal 1).
    [[ " $* " == *" -e HOME=/tmp "* ]] || { echo "mkdir /.ethereum: permission denied" >&2; exit 1; }
    cat "$d/peers" 2> /dev/null || echo 0 ;;
  run)
    # cast 1.10 prints --json errors to stdout as an envelope.
    if [[ " $* " == *" send "* && -s "$d/send-hash" ]]; then cat "$d/send-hash"
    elif [[ " $* " == *" send "* ]]; then
      echo '{"schema_version":1,"success":false,"data":null,"errors":[{"level":"error","code":"cast.error","message":"max fee too low"}],"warnings":[]}'
      exit 1
    elif [[ " $* " == *" wallet new "* ]]; then echo '{"schema_version":1,"success":true,"data":[{"address":"0x1111111111111111111111111111111111111111","private_key":"0x01"}],"errors":[],"warnings":[]}'
    elif [[ " $* " == *" mktx "* ]]; then echo 0xf86b80843b9aca0082520894000000000000000000000000000000000000dead8080
    fi ;;
esac
echo "$*" >> "$d/calls"
EOF
printf '#!/usr/bin/env bash\n[[ -e "%s/bootnode" ]]\n' "$work" > "$work/bin/pgrep"
chmod +x "$work/bin/docker" "$work/bin/pgrep"
export PATH="$work/bin:$PATH" CMU_CONFIG_DIR="$work/config" MACHINE_ID_FILE="$work/machine-id" STUB_DIR="$work/docker"

in_lib() { (source "$mainnet/scripts/lib.sh" && "$@"); }
scenario() { printf '%s\n' "$1" > "$work/scenario.json"; }
