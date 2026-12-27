#!/usr/bin/env bash
# Trust a short-lived test CA only in the selected CI simulator.
set -euo pipefail
simulator="$1"
shift
temporary_root="$(printenv RUNNER_TEMP || echo /tmp)"
work="$(mktemp -d "$temporary_root/contextport-https.XXXXXX")"
server_pid=""
cleanup() {
  status=$?
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [[ $status -ne 0 && -f "$work/server.log" ]]; then
    echo "HTTPS fixture server log:"
    cat "$work/server.log"
  fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
cat > "$work/ca.cnf" <<'EOF'
[req]
distinguished_name = dn
[dn]
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF
cat > "$work/leaf.cnf" <<'EOF'
[server_ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1,DNS:localhost
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
EOF
openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
  -keyout "$work/ca.key" -out "$work/ca.pem" \
  -subj "/CN=ContextPort CI Simulator CA" -config "$work/ca.cnf" -extensions v3_ca
openssl req -new -newkey rsa:2048 -nodes -sha256 \
  -keyout "$work/server.key" -out "$work/server.csr" -subj "/CN=localhost"
openssl x509 -req -in "$work/server.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" \
  -CAcreateserial -days 1 -sha256 -extfile "$work/leaf.cnf" -extensions server_ext \
  -out "$work/server.pem"
openssl x509 -in "$work/ca.pem" -outform der -out "$work/ca.cer"
xcrun simctl bootstatus "$simulator" -b
xcrun simctl keychain "$simulator" add-root-cert "$work/ca.cer"
python3 Tests/serve_https_stream_fixture.py --cert "$work/server.pem" --key "$work/server.key" \
  > "$work/server.log" 2>&1 &
server_pid=$!
ready=false
for attempt in {1..30}; do
  if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
  if [[ "$(curl --silent --fail --cacert "$work/ca.pem" https://127.0.0.1:18765/health || true)" == "ready" ]]; then
    ready=true
    break
  fi
  sleep 1
done
if [[ "$ready" != true ]]; then
  echo "error: HTTPS fixture did not start on 127.0.0.1:18765" >&2
  exit 1
fi
# A parked connection must not prevent WebKit's replacement page from loading.
python3 - "$work/ca.pem" <<'PY'
import http.client, socket, ssl, sys
address = ("127.0.0.1", 18765)
with socket.create_connection(address, timeout=3) as pending:
    client = http.client.HTTPSConnection(*address, context=ssl.create_default_context(cafile=sys.argv[1]), timeout=3)
    client.request("GET", "/health")
    result = client.getresponse()
    if result.status != 200 or result.read() != b"ready":
        raise RuntimeError("HTTPS fixture failed to serve a second connection during TLS setup")
    client.close()
PY
"$@"
