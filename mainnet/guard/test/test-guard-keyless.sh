#!/usr/bin/env bash
# Tests guard-keyless.sh against fake-rpc.py on localhost: levels, exit codes and when the
# every-5-minute mode posts. Needs bash, curl and python3. Run: mainnet/guard/test/test-guard-keyless.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
guard="$here/../guard-keyless.sh"
work="$(mktemp -d)"
trap 'kill "$fake_pid" 2> /dev/null || true; rm -rf "$work"' EXIT

readonly S7002=0x8646861a7cf453ddd086874d622b0696de5b9674
readonly T7002=0x00000961ef480eb55e80d19ad83579a64c007002
failures=0

scenario() { printf '%s\n' "$1" > "$work/scenario.json"; }
# account <json for the EIP-7002 sender> [code at the EIP-7002 target]
account() {
  local code=""
  [[ -n "${2:-}" ]] && code=", \"code\": {\"$T7002\": \"$2\"}"
  scenario "{\"accounts\": {\"$S7002\": $1}$code}"
}
posts() { [[ -s "$work/webhook.log" ]] && wc -l < "$work/webhook.log" || echo 0; }

# expect <name> <exit code> [guard args...]
expect() {
  local name="$1" want="$2" got=0
  shift 2
  GUARD_ENV="$work/guard.env" "$guard" "$@" > "$work/out" 2>&1 || got=$?
  if [[ "$got" == "$want" ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got, want $want"; sed 's/^/     /' "$work/out"; failures=$((failures + 1))
  fi
}

# expect_posts <name> <count>
expect_posts() {
  if [[ "$(posts)" == "$2" ]]; then echo "ok   $1"; else
    echo "FAIL $1: $(posts) posts, want $2"; failures=$((failures + 1)); fi
}

scenario '{}'
python3 -I "$here/fake-rpc.py" "$work/scenario.json" "$work/webhook.log" "$work/port" &
fake_pid=$!
for _ in $(seq 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
url="http://127.0.0.1:$(cat "$work/port")"
echo "$url/webhook" > "$work/webhook-url"
cat > "$work/guard.env" << EOF
RPC_URLS="http://127.0.0.1:9 $url"
WEBHOOK_FILE=$work/webhook-url
STATE_DIR=$work/state
EOF

# Levels (--no-post: no webhook, no state).
scenario '{}'; expect "all zero is OK" 0 --no-post
account '{"balance": "0x1"}'; expect "1 wei is WARN" 1 --no-post
account '{"balance": "0x3782dace9d8ffff"}'; expect "just below 0.25 CMU is WARN" 1 --no-post
account '{"balance": "0x3782dace9d90000"}'; expect "exactly 0.25 CMU is CRITICAL" 2 --no-post
account '{"balance": "0x10000000000000000000"}'; expect "above 64 bits is CRITICAL" 2 --no-post
account '{"pending": "0x1"}'; expect "pending deploy is CRITICAL" 2 --no-post
account '{"nonce": "0x1"}'; expect "spent nonce without code is LOST" 3 --no-post
account '{"nonce": "0x1"}' "0x5f"; expect "spent nonce with code is OK (deployed)" 0 --no-post
scenario '{"chain_id": "0x4ab9"}'; expect "wrong chain is ERROR" 4 --no-post
expect_posts "--no-post never posts" 0

# Every-5-minute mode.
account '{"balance": "0x3782dace9d90000"}'
expect "CRITICAL posts" 2; expect_posts "CRITICAL posted once" 1
expect "same CRITICAL again" 2; expect_posts "same CRITICAL not repeated within the hour" 1
touch -d '2 hours ago' "$work/state/last"
expect "CRITICAL after an hour" 2; expect_posts "CRITICAL repeated after the hour" 2
scenario '{}'; expect "back to OK" 0; expect_posts "resolved posted" 3
expect "OK again" 0; expect_posts "OK not posted" 3
account '{"balance": "0x1"}'; expect "WARN appears" 1; expect_posts "new WARN posted" 4
expect "same WARN" 1; expect_posts "same WARN not repeated" 4
scenario '{"chain_id": "0x4ab9"}'; expect "ERROR starts" 4; expect_posts "fresh ERROR not posted" 4
echo $(($(date +%s) - 4000)) > "$work/state/error-since"
expect "ERROR for over an hour" 4; expect_posts "lasting ERROR posted" 5
scenario '{}'; expect "daily report" 0 --daily; expect_posts "daily posts at OK" 6

python3 -I -c 'import json, sys; [json.loads(l)["content"] for l in open(sys.argv[1])]' \
  "$work/webhook.log" && echo "ok   every post is valid JSON" || failures=$((failures + 1))

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo "all passed"
