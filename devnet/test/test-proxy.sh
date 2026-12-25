#!/usr/bin/env bash
# Tests the beacon allowlist of both gateways (devnet/nginx) against fake-beacon.py on localhost:
# runs scripts/check-proxy.sh on every front, then checks which writes got through.
# Needs bash, curl, openssl, python3 and docker (the pinned nginx image). With NGINX_BIN=<path> it
# runs that nginx instead of docker. Run: devnet/test/test-proxy.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
devnet="$here/.."
work="$(mktemp -d)"
nginx_pid="" fake_pid="" early_pid=""
trap 'kill $nginx_pid $fake_pid $early_pid 2> /dev/null || true; wait; rm -rf "$work"' EXIT

readonly EXIT_PATH=/eth/v1/beacon/pool/voluntary_exits
readonly HTTP_FRONT=http://127.0.0.1:18080
readonly LIGHTHOUSE_FRONT=https://127.0.0.1:18443
readonly NIMBUS_FRONT=https://127.0.0.1:18446
readonly WAIT_TRIES=100
failures=0

# wait_for <what> <command...>: until the command succeeds, 10 s at most.
wait_for() {
  local what="$1"; shift
  for ((i = 0; i < WAIT_TRIES; i++)); do
    if "$@" > /dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  echo "$what did not start"
  cat "$work/nginx.log" 2> /dev/null || true
  exit 1
}

result() {
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$2"; failures=$((failures + 1)); fi
}

python3 -I "$here/fake-beacon.py" "$work/port" "$work/requests" &
fake_pid=$!
wait_for "fake beacon" test -s "$work/port"

# Right after genesis there is no epoch - 2. Without nginx: only the path that it asks for counts.
for slot in 0 63 64; do
  rm -f "$work/early-port" "$work/early"
  python3 -I "$here/fake-beacon.py" "$work/early-port" "$work/early" "$slot" &
  early_pid=$!
  wait_for "fake beacon at slot $slot" test -s "$work/early-port"
  "$devnet/scripts/check-proxy.sh" "http://127.0.0.1:$(< "$work/early-port")" > /dev/null || true
  result "at slot $slot the rewards of epoch 0 are asked for" \
    "$(grep -o 'rewards/attestations/[^ ]*' "$work/early" | sort -u)" "rewards/attestations/0"
  kill "$early_pid"
done

mkdir -p "$work/conf.d" "$work/tls" "$work/tmp"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj /CN=localhost -keyout "$work/tls/key.pem" -out "$work/tls/cert.pem" 2> /dev/null
pin="$(openssl x509 -in "$work/tls/cert.pem" -pubkey -noout | openssl pkey -pubin -outform der |
  openssl dgst -sha256 -binary | openssl base64)"

# The real config; only addresses, ports and paths point at this test.
for file in "$devnet"/nginx/*; do
  sed -E -e "s#http://(beacon|172\.30\.19\.253):5052#http://127.0.0.1:$(< "$work/port")#" \
    -e 's#listen 8([0-9]{3})#listen 127.0.0.1:18\1#' \
    -e "s#/etc/nginx/conf.d/#$work/conf.d/#; s# /tls/# $work/tls/#" \
    "$file" > "$work/conf.d/$(basename "$file")"
done
cat > "$work/nginx.conf" << EOF
pid $work/nginx.pid;
events {}
http {
    access_log off;
    client_body_temp_path $work/tmp/body;
    proxy_temp_path $work/tmp/proxy;
    fastcgi_temp_path $work/tmp/fastcgi;
    uwsgi_temp_path $work/tmp/uwsgi;
    scgi_temp_path $work/tmp/scgi;
    include $work/conf.d/*.conf;
}
EOF

if [[ -n "${NGINX_BIN:-}" ]]; then
  nginx=("$NGINX_BIN")
else
  # shellcheck source=../config/devnet.env
  source "$devnet/config/devnet.env"
  nginx=(docker run --rm --network host --user "$(id -u):$(id -g)" -v "$work:$work"
    --entrypoint nginx "$NGINX_IMAGE")
  docker pull --quiet "$NGINX_IMAGE" > /dev/null
fi
"${nginx[@]}" -p "$work" -e stderr -c "$work/nginx.conf" -g 'daemon off;' > "$work/nginx.log" 2>&1 &
nginx_pid=$!
wait_for nginx curl -sf "$HTTP_FRONT/eth/v1/node/version"

for front in "$HTTP_FRONT" "$LIGHTHOUSE_FRONT" "$NIMBUS_FRONT"; do
  echo "== $front"
  args=("$front")
  [[ "$front" == https* ]] && args+=("$pin")
  : > "$work/requests"
  "$devnet/scripts/check-proxy.sh" "${args[@]}" > "$work/out" || failures=$((failures + 1))
  grep -E '^(FAIL|failures)' "$work/out" || true
  # Independent of the status codes above: what the beacon node really got.
  result "the exit is the only write that got through" \
    "$(grep -vE '^GET |/(states|rewards|duties|liveness)/' "$work/requests" | cut -d' ' -f1,2 | sort -u)" \
    "POST $EXIT_PATH"

  : > "$work/requests"
  code="$(head -c 2000 /dev/zero | tr '\0' 1 | curl -s --insecure -m 8 -o /dev/null -w '%{http_code}' \
    -X POST -H 'Transfer-Encoding: chunked' --data-binary @- "$front$EXIT_PATH")"
  result "a chunked body over the limit is refused" "$code $(wc -l < "$work/requests")" "413 0"
done

echo "failures: $failures"
((failures == 0))
