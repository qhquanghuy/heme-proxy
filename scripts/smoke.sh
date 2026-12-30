#!/usr/bin/env bash
# Local end-to-end smoke test: builds nothing, uses ./heme_proxy and Nix-provided tools.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
proxy="$repo_root/heme_proxy"
[[ -x "$proxy" ]] || { echo "smoke: build first (blood build)" >&2; exit 2; }
command -v curl >/dev/null || { echo "smoke: curl not found" >&2; exit 2; }
command -v openssl >/dev/null || { echo "smoke: openssl not found" >&2; exit 2; }

if command -v python3 >/dev/null 2>&1; then
  py=(python3)
else
  py=(nix shell nixpkgs#python3 --command python3)
fi

d=$(mktemp -d "${TMPDIR:-/tmp}/heme-proxy-smoke.XXXXXX")
echo_pid=""
proxy_pid=""
enforce_pid=""
wildcard_pid=""
cleanup() {
  [[ -n "$proxy_pid" ]] && kill -TERM "$proxy_pid" 2>/dev/null || true
  [[ -n "$enforce_pid" ]] && kill -TERM "$enforce_pid" 2>/dev/null || true
  [[ -n "$wildcard_pid" ]] && kill -TERM "$wildcard_pid" 2>/dev/null || true
  [[ -n "$echo_pid" ]] && kill "$echo_pid" 2>/dev/null || true
  wait "$proxy_pid" 2>/dev/null || true
  wait "$enforce_pid" 2>/dev/null || true
  wait "$wildcard_pid" 2>/dev/null || true
  wait "$echo_pid" 2>/dev/null || true
  rm -rf "$d"
}
trap cleanup EXIT

target_port=18443
https_port=19443
http_port=19080
metrics_port=19090
dummy='smoke-dummy-openrouter-key'
real='smoke-real-openrouter-key'

"$proxy" generate-ca --outdir "$d/ca" >/dev/null
[[ $(stat -c '%a' "$d/ca/ca.key") == "600" ]]
echo "ok   CA key is written with mode 0600"

openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$d/server.key" -out "$d/server.csr" -subj "/CN=localhost" >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost\n' >"$d/ext.cnf"
openssl x509 -req -in "$d/server.csr" -CA "$d/ca/ca.crt" -CAkey "$d/ca/ca.key" \
  -CAcreateserial -out "$d/server.crt" -days 1 -extfile "$d/ext.cnf" >/dev/null 2>&1

printf '%s' "$real" >"$d/real-openrouter"
printf '%s' 'smoke-injected-key' >"$d/real-inject"
printf '%s' '{"type":"authorized_user","client_id":"cid","client_secret":"sec","refresh_token":"ref"}' >"$d/adc.json"

cat >"$d/echo.py" <<'PY'
import json, socket, ssl, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def _handle(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0") or 0))
        if self.path.startswith("/oidc/token"):
            out = json.dumps({"accessToken": "smoke-sso-access-token", "expiresIn": 3600}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        if self.path.startswith("/sso/portal"):
            out = json.dumps({"roleCredentials": {
                "accessKeyId": "ASIASMOKEAWSKEY",
                "secretAccessKey": "smoke-aws-secret-key-123",
                "sessionToken": "smoke-aws-session-token-456",
                "expiration": 4102444800000,
            }}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        if self.path.startswith("/api/v1/sse"):
            payload = b"data: one\n\ndata: two\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload[:10])
            self.wfile.flush()
            time.sleep(1.5)
            self.wfile.write(payload[10:])
            self.wfile.flush()
            return
        out = json.dumps({"method": self.command, "path": self.path,
                          "authorization": self.headers.get("Authorization"),
                          "x-injected": self.headers.get("X-Injected"),
                          "x-amz-security-token": self.headers.get("X-Amz-Security-Token"),
                          "body": body.decode("utf-8", "replace")}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    do_GET = do_POST = do_PATCH = do_DELETE = _handle
    def log_message(self, fmt, *args):
        pass

port, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY

cat >"$d/config.toml" <<EOF
[proxy]
http_listen = "127.0.0.1:${http_port}"
https_listen = "127.0.0.1:${https_port}"
max_request_body_bytes = 1048576
upstream_response_header_timeout_ms = 60000
upstream_deny_cidrs = ["10.0.0.0/8", "169.254.169.254/32", "fd00:ec2::254/128"]

[tls]
ca_cert = "$d/ca/ca.crt"
ca_key = "$d/ca/ca.key"
leaf_expiry_hours = 72
upstream_ca = "$d/ca/ca.crt"

[metrics]
listen = "127.0.0.1:${metrics_port}"

[log]
level = "info"

[gate]
warn = true
default = "deny"
[[gate.rule]]
host = "oauth2.googleapis.com"
methods = ["POST"]
paths = ["/token"]
action = "stub"
stub = { status = 200, content_type = "application/json", body = "{\"access_token\":\"iron-proxy-stub-token\",\"expires_in\":3600,\"token_type\":\"Bearer\"}" }
[[gate.rule]]
host = "localhost"
paths = ["/api/v1/*"]
action = "allow"
[[gate.rule]]
host = "localhost"
paths = ["/tls-only/*"]
require_tls = true
action = "allow"
[[gate.rule]]
host = "localhost"
paths = ["/aws/*"]
action = "allow"
[[gate.rule]]
host = "localhost"
paths = ["/inject/*"]
action = "allow"
[[gate.rule]]
host = "localhost"
paths = ["/missing/*"]
action = "allow"

[[auth]]
name = "swap-openrouter"
match = { host = "localhost", paths = ["/api/v1/*"], require_tls = true }
[auth.put]
target = { header = "authorization" }
pattern = { literal = "${dummy}" }
on_missing = "fail"
source = { type = "file", path = "$d/real-openrouter", ttl = "1m" }

[[auth]]
name = "missing-secret"
match = { host = "localhost", paths = ["/missing/*"], require_tls = true }
[auth.put]
target = { header = "authorization" }
source = { type = "file", path = "$d/missing-secret", ttl = "1m" }

[[auth]]
name = "inject-header"
match = { host = "localhost", paths = ["/inject/header"], require_tls = true }
[auth.put]
target = { header = "x-injected" }
format = "Bearer {value}"
source = { type = "file", path = "$d/real-inject", ttl = "1m" }

[[auth]]
name = "inject-query"
match = { host = "localhost", paths = ["/inject/query"], require_tls = true }
[auth.put]
target = { query = "key" }
source = { type = "literal", text = "a b+c" }

[[auth]]
name = "aws-smoke"
match = { host = "localhost", paths = ["/aws/*"], require_tls = true, access_key_ids = ["proxy-dummy"] }
[auth.aws_sigv4.source]
type = "sso"
start_url = "https://example.awsapps.com/start"
region = "ap-southeast-1"
account_id = "123456789012"
role_name = "DeveloperAccess"
session_name = "heme-proxy"
cache_dir = "$d/sso"
oidc_url = "https://localhost:${target_port}/oidc/token"
portal_url = "https://localhost:${target_port}/sso/portal"
EOF

mkdir -p "$d/sso"
sso_start_sha=$(printf '%s' "https://example.awsapps.com/start" | sha1sum | cut -d' ' -f1)
sso_session_sha=$(printf '%s' "heme-proxy" | sha1sum | cut -d' ' -f1)
printf '%s' '{"startUrl":"https://example.awsapps.com/start","region":"ap-southeast-1","accessToken":"smoke-expired-access-token","expiresAt":"2020-01-01T00:00:00Z","refreshToken":"smoke-refresh-token"}' >"$d/sso/${sso_start_sha}.json"
printf '%s' '{"clientId":"smoke-client","clientSecret":"smoke-client-secret","expiresAt":"2099-01-01T00:00:00Z"}' >"$d/sso/${sso_session_sha}.json"

"${py[@]}" "$d/echo.py" "$target_port" "$d/server.crt" "$d/server.key" >"$d/echo.log" 2>&1 &
echo_pid=$!

"$proxy" --config "$d/config.toml" >"$d/proxy.log" 2>&1 &
proxy_pid=$!

for _ in $(seq 1 80); do
  if curl -fsS --max-time 0.3 "http://127.0.0.1:${metrics_port}/metrics" >/dev/null 2>&1 &&
    curl -fsS --max-time 0.3 --cacert "$d/ca/ca.crt" --connect-to "localhost:${target_port}:127.0.0.1:${https_port}" \
      "https://localhost:${target_port}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

local_curl=(curl -sS --max-time 5 --cacert "$d/ca/ca.crt" --connect-to "localhost:${target_port}:127.0.0.1:${https_port}")

out=$("${local_curl[@]}" -H "Authorization: Bearer ${dummy}" "https://localhost:${target_port}/api/v1/chat/completions")
grep -Fq '"path": "/api/v1/chat/completions"' <<<"$out"
grep -Fq '"authorization": "Bearer '"${real}"'"' <<<"$out"
echo "ok   secret swap replaces dummy header through TLS MITM"

missing_code=$("${local_curl[@]}" -o "$d/required.body" -w '%{http_code}' "https://localhost:${target_port}/api/v1/chat/completions")
[[ "$missing_code" == "403" ]]
grep -Fq 'secret_required' "$d/required.body"
echo "ok   on_missing fail rejects missing dummy with 403"

unavail_code=$("${local_curl[@]}" -H "Authorization: Bearer any" -o "$d/unavail.body" -w '%{http_code}' \
  "https://localhost:${target_port}/missing/x")
[[ "$unavail_code" == "500" ]]
grep -Fq 'secret_unavailable' "$d/unavail.body"
echo "ok   missing secret file fails closed with 500"

out=$("${local_curl[@]}" "https://localhost:${target_port}/inject/header")
grep -Fq '"x-injected": "Bearer smoke-injected-key"' <<<"$out"
echo "ok   Whole header inject adds absent header with format"

out=$("${local_curl[@]}" -H "X-Injected: old" "https://localhost:${target_port}/inject/header")
grep -Fq '"x-injected": "Bearer smoke-injected-key"' <<<"$out"
if grep -Fq '"x-injected": "old"' <<<"$out"; then
  echo "FAIL Whole header overwrite left old value" >&2
  exit 1
fi
echo "ok   Whole header inject overwrites existing header"

out=$("${local_curl[@]}" "https://localhost:${target_port}/inject/query?x=1")
grep -Fq '"path": "/inject/query?x=1&key=a%20b%2Bc"' <<<"$out"
echo "ok   Whole query inject appends encoded value"

out=$("${local_curl[@]}" "https://localhost:${target_port}/inject/query?key=old&x=1")
grep -Fq '"path": "/inject/query?key=a%20b%2Bc&x=1"' <<<"$out"
echo "ok   Whole query inject replaces existing encoded value"

"${local_curl[@]}" -N -H "Authorization: Bearer ${dummy}" "https://localhost:${target_port}/api/v1/sse" >"$d/sse.out" &
sse_pid=$!
saw_first=0
for _ in $(seq 1 10); do
  if grep -Fq 'data: one' "$d/sse.out"; then
    saw_first=1
    break
  fi
  sleep 0.05
done
wait "$sse_pid"
if [[ $saw_first -ne 1 ]]; then
  echo "FAIL streaming response was buffered until completion" >&2
  exit 1
fi
grep -Fq 'data: two' "$d/sse.out"
echo "ok   streaming response delivers chunks before completion"

stub=$("${local_curl[@]}" --connect-to "oauth2.googleapis.com:443:127.0.0.1:${https_port}" \
  -X POST --data 'grant_type=refresh_token' "https://oauth2.googleapis.com/token")
[[ "$stub" == '{"access_token":"iron-proxy-stub-token","expires_in":3600,"token_type":"Bearer"}' ]]
echo "ok   gcp token endpoint stub is byte-exact"

aws_date="20261225T120000Z"
aws_dummy_auth="AWS4-HMAC-SHA256 Credential=proxy-dummy/20261225/ap-southeast-1/execute-api/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=0000000000000000000000000000000000000000000000000000000000000000"
out=$("${local_curl[@]}" -H "X-Amz-Date: ${aws_date}" -H "Content-Type: application/json" -H "Authorization: ${aws_dummy_auth}" \
  --data '{"hello":"world"}' "https://localhost:${target_port}/aws/v1/test")
grep -Fq "Credential=ASIASMOKEAWSKEY/20261225/ap-southeast-1/execute-api/aws4_request" <<<"$out"
if grep -Fq "proxy-dummy" <<<"$out"; then
  echo "FAIL aws sigv4 dummy key id survived re-signing" >&2
  exit 1
fi
grep -Fq "SignedHeaders=content-type;host;x-amz-date;x-amz-security-token" <<<"$out"
grep -Fq "smoke-aws-session-token-456" <<<"$out"
grep -Fq "hello" <<<"$out"
sleep 0.1
grep -Fq '"name":"aws_auth"' "$d/proxy.log"
echo "ok   aws sso refresh and sigv4 re-sign through TLS MITM"

aws_other_auth="AWS4-HMAC-SHA256 Credential=proxy-other/20261225/ap-southeast-1/execute-api/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=0000000000000000000000000000000000000000000000000000000000000000"
out=$("${local_curl[@]}" -H "X-Amz-Date: ${aws_date}" -H "Content-Type: application/json" -H "Authorization: ${aws_other_auth}" \
  --data '{}' "https://localhost:${target_port}/aws/v1/test")
grep -Fq "Credential=proxy-other/" <<<"$out"
if grep -Fq "ASIASMOKEAWSKEY" <<<"$out"; then
  echo "FAIL aws key-id mismatch still re-signed" >&2
  exit 1
fi
echo "ok   aws sigv4 ignores unmatched key id"

out=$("${local_curl[@]}" "https://localhost:${target_port}/other")
grep -Fq '"path": "/other"' <<<"$out"
sleep 0.1
grep -Fq '"action":"warn"' "$d/proxy.log"
echo "ok   unmatched path allowed in warn mode with warn audit"

out=$(curl -sS --max-time 5 --cacert "$d/ca/ca.crt" \
  --connect-to "unlisted.test:${target_port}:127.0.0.1:${https_port}" \
  -H "Host: localhost:${target_port}" \
  "https://unlisted.test:${target_port}/unlisted-sni")
grep -Fq '"path": "/unlisted-sni"' <<<"$out"
echo "ok   non-allowlisted SNI is intercepted in warn mode"

curl -fsS --max-time 5 "http://127.0.0.1:${metrics_port}/metrics" | grep -Fq 'heme_requests_total'
echo "ok   metrics endpoint responds"

if grep -Fq "$real" "$d/proxy.log" || grep -Fq "$real" "$d/config.toml"; then
  echo "FAIL secret leaked into log or config" >&2
  exit 1
fi
if grep -Fq "smoke-injected-key" "$d/proxy.log" || grep -Fq "smoke-injected-key" "$d/config.toml"; then
  echo "FAIL injected secret leaked into log or config" >&2
  exit 1
fi
if grep -Fq "a b+c" "$d/proxy.log"; then
  echo "FAIL query inject value leaked into log" >&2
  exit 1
fi
if grep -Fq "smoke-aws-secret-key-123" "$d/proxy.log" || grep -Fq "smoke-aws-session-token-456" "$d/proxy.log" || grep -Fq "smoke-sso-access-token" "$d/proxy.log"; then
  echo "FAIL aws credential leaked into proxy log" >&2
  exit 1
fi
echo "ok   proxy log and config do not contain real secret"

enforce_http_port=19081
enforce_https_port=19444
enforce_metrics_port=19091
sed "s/^warn = true/warn = false/; s/${http_port}/${enforce_http_port}/g; s/${https_port}/${enforce_https_port}/g; s/${metrics_port}/${enforce_metrics_port}/g" \
  "$d/config.toml" >"$d/enforce.toml"
"$proxy" --config "$d/enforce.toml" >"$d/enforce.log" 2>&1 &
enforce_pid=$!
for _ in $(seq 1 80); do
  if curl -fsS --max-time 0.3 "http://127.0.0.1:${enforce_metrics_port}/metrics" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
set +e
curl -sS --max-time 5 --cacert "$d/ca/ca.crt" --connect-to "evil.test:443:127.0.0.1:${enforce_https_port}" "https://evil.test/" >/dev/null 2>&1
evil_rc=$?
set -e
[[ $evil_rc -ne 0 ]]
echo "ok   unknown SNI fails handshake in enforce mode"
reject_code=$(curl -sS --max-time 5 --cacert "$d/ca/ca.crt" \
  --connect-to "localhost:${target_port}:127.0.0.1:${enforce_https_port}" \
  -o "$d/reject.body" -w '%{http_code}' "https://localhost:${target_port}/other")
[[ "$reject_code" == "403" ]]
grep -Fq 'gate' "$d/reject.body"
echo "ok   enforce mode rejects unmatched path with 403"

plain_code=$(curl -sS --max-time 5 --connect-to "localhost:${target_port}:127.0.0.1:${enforce_http_port}" \
  -o "$d/plain.body" -w '%{http_code}' "http://localhost:${target_port}/tls-only/x")
[[ "$plain_code" == "403" ]]
grep -Fq 'gate' "$d/plain.body"
echo "ok   plain HTTP is rejected by a require_tls gate rule"

fail_http=19082
fail_metrics=19092
sed "s/${http_port}/${fail_http}/g; s/${metrics_port}/${fail_metrics}/g" "$d/config.toml" >"$d/fail.toml"
"$proxy" --config "$d/fail.toml" >"$d/fail.log" 2>&1 &
fail_pid=$!
fail_exited=0
for _ in $(seq 1 50); do
  if ! kill -0 "$fail_pid" 2>/dev/null; then
    fail_exited=1
    break
  fi
  sleep 0.1
done
if [[ $fail_exited -ne 1 ]]; then
  kill -TERM "$fail_pid" 2>/dev/null || true
  echo "FAIL listener bind failure left a degraded proxy running" >&2
  exit 1
fi
set +e
wait "$fail_pid"
fail_rc=$?
set -e
[[ $fail_rc -ne 0 ]]
echo "ok   listener bind failure exits non-zero"

kill -TERM "$enforce_pid" 2>/dev/null || true
wait "$enforce_pid" 2>/dev/null || true
enforce_pid=""

kill -TERM "$proxy_pid" 2>/dev/null || true
for _ in $(seq 1 30); do
  if ! kill -0 "$proxy_pid" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$proxy_pid" 2>/dev/null; then
  echo "FAIL proxy did not exit on SIGTERM" >&2
  exit 1
fi
wait "$proxy_pid" 2>/dev/null || true
proxy_pid=""

if curl -sS --max-time 2 --cacert "$d/ca/ca.crt" --connect-to "localhost:${target_port}:127.0.0.1:${https_port}" \
  "https://localhost:${target_port}/api/v1/chat/completions" >/dev/null 2>&1; then
  echo "FAIL redirected curl succeeded after proxy stopped" >&2
  exit 1
fi
echo "ok   stopped proxy blocks redirected curl"

# Wildcard-only gate: no concrete host is prewarmed, so the first HTTPS request must wait for the
# async DNS cache before the MITM handshake instead of racing into 503 dns_unavailable.
wild_https=19446
wild_http=19083
wild_metrics=19093
cat >"$d/wildcard.toml" <<EOF
[proxy]
http_listen = "127.0.0.1:${wild_http}"
https_listen = "127.0.0.1:${wild_https}"
max_request_body_bytes = 1048576
upstream_response_header_timeout_ms = 60000
upstream_deny_cidrs = ["10.0.0.0/8", "169.254.169.254/32", "fd00:ec2::254/128"]

[tls]
ca_cert = "$d/ca/ca.crt"
ca_key = "$d/ca/ca.key"
leaf_expiry_hours = 72
upstream_ca = "$d/ca/ca.crt"

[metrics]
listen = "127.0.0.1:${wild_metrics}"

[log]
level = "info"

[gate]
warn = false
default = "deny"
[[gate.rule]]
host = "*"
action = "allow"
EOF
"$proxy" --config "$d/wildcard.toml" >"$d/wildcard.log" 2>&1 &
wildcard_pid=$!
for _ in $(seq 1 80); do
  if curl -fsS --max-time 0.2 "http://127.0.0.1:${wild_metrics}/metrics" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
wild_out=$(curl -sS --max-time 5 --cacert "$d/ca/ca.crt" \
  --connect-to "localhost:${target_port}:127.0.0.1:${wild_https}" \
  "https://localhost:${target_port}/health" || true)
grep -Fq '"path": "/health"' <<<"$wild_out"
echo "ok   wildcard-only first HTTPS request waits for async DNS"
kill -TERM "$wildcard_pid" 2>/dev/null || true
wait "$wildcard_pid" 2>/dev/null || true
wildcard_pid=""
echo "summary: ok"
