# The embedded egress proxy, exercised directly without bwrap or internet:
# fail-closed allowlist, audit JSONL, secrets header injection, and malformed
# request handling. Skips when python3 is unavailable. [ours]

requires none

extract_proxy() {
    awk '/PROXY-BEGIN/{flag=1;next}/PROXY-END/{flag=0}flag' "$AGENT_SBX"
}

BG_PIDS=()
cleanup_bg() {
    local p
    for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do
        kill "$p" 2>/dev/null || true
    done
}

start_proxy() {
    # start_proxy ALLOW_HOSTS SECRETS_FILE LOG_FILE
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    trap cleanup_bg EXIT
    local allow="$1" secrets="$2" log="$3" dir i
    dir="$(mktemp -d "$PWD/proxy.XXXXXX")"
    PROXY_DIR="$dir"
    extract_proxy >"$PROXY_DIR/proxy.py"
    ALLOW_HOSTS="$allow" SECRETS_FILE="$secrets" LOG_FILE="$log" \
        PROXY_HOST=127.0.0.1 PROXY_PORT=0 \
        python3 "$PROXY_DIR/proxy.py" "$PROXY_DIR/port" \
        >"$PROXY_DIR/proxy.out" 2>&1 &
    BG_PIDS+=($!)
    for i in $(seq 1 100); do
        [[ -s "$PROXY_DIR/port" ]] && break
        sleep 0.05
    done
    if [[ ! -s "$PROXY_DIR/port" ]]; then
        fail "proxy did not start: $(cat "$PROXY_DIR/proxy.out" 2>/dev/null)"
        return 1
    fi
    PROXY_PORT="$(cat "$PROXY_DIR/port")"
}

start_echo() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    trap cleanup_bg EXIT
    local dir i
    dir="$(mktemp -d "$PWD/echo.XXXXXX")"
    ECHO_DIR="$dir"
    cat >"$ECHO_DIR/echo.py" <<'PY'
import http.server, json, socketserver, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"path": self.path, "headers": dict(self.headers.items())}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY
    python3 "$ECHO_DIR/echo.py" "$ECHO_DIR/port" >"$ECHO_DIR/echo.out" 2>&1 &
    BG_PIDS+=($!)
    for i in $(seq 1 100); do
        [[ -s "$ECHO_DIR/port" ]] && break
        sleep 0.05
    done
    if [[ ! -s "$ECHO_DIR/port" ]]; then
        fail "echo server did not start: $(cat "$ECHO_DIR/echo.out" 2>/dev/null)"
        return 1
    fi
    ECHO_PORT="$(cat "$ECHO_DIR/port")"
}

proxy_request() {
    # proxy_request RAW_HTTP_REQUEST
    python3 - "$PROXY_PORT" "$1" <<'PY' || true
import socket, sys
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(sys.argv[2].encode("latin1"))
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    chunk = s.recv(65536)
    if not chunk:
        break
    chunks.append(chunk)
sys.stdout.write(b"".join(chunks).decode("latin1"))
PY
}

test_fail_closed_without_allowlist() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(proxy_request $'GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "empty allowlist must deny"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"host": "example.com"'
}

test_denied_connect_is_audited_including_ipv6() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(proxy_request $'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "denied CONNECT must return 403"
    assert_contains "$(cat audit.log)" '"host": "example.com"'
    assert_contains "$(cat audit.log)" '"port": 443'
    out="$(proxy_request $'CONNECT [::1]:443 HTTP/1.1\r\nHost: [::1]:443\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "bracketed IPv6 target must be parsed"
    assert_contains "$(cat audit.log)" '"host": "::1"' "audit must log the IPv6 host"
}

test_malformed_connect_returns_400_and_proxy_stays_up() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local target req out
    for target in "127.0.0.1:notaport" "127.0.0.1:99999" "[::1"; do
        printf -v req 'CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n' "$target" "$target"
        out="$(proxy_request "$req")"
        assert_contains "$out" "400 Bad Request" "malformed target '$target'"
    done
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    out="$(proxy_request $'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "proxy must still answer after bad requests"
}

test_allowed_http_request_is_forwarded_and_audited() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/hello?q=1 HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200 OK"
    assert_contains "$out" '"/hello?q=1"' "path and query must reach upstream"
    assert_contains "$(cat audit.log)" '"decision": "ALLOW"'
    assert_contains "$(cat audit.log)" '"path": "/hello"' "audit records path without query"
    assert_contains "$(cat audit.log)" "\"port\": $ECHO_PORT"
}

test_secret_header_injected_and_never_audited() {
    start_echo
    : >audit.log
    printf '# comment\n\n127.0.0.1|X-Api-Key|topsecret123\n' >secrets.env
    start_proxy "127.0.0.1" "$PWD/secrets.env" "$PWD/audit.log"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nX-Api-Key: attacker\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200 OK"
    assert_contains "$out" "topsecret123" "configured header must be injected"
    assert_not_contains "$out" "attacker" "existing header must be replaced"
    assert_contains "$(cat audit.log)" '"decision": "ALLOW"'
    assert_not_contains "$(cat audit.log)" "topsecret123" "secret value must not be logged"
}

test_suffix_trick_is_denied() {
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log"
    local out
    out="$(proxy_request $'GET http://127.0.0.1.evil.test/ HTTP/1.1\r\nHost: 127.0.0.1.evil.test\r\nConnection: close\r\n\r\n')"
    assert_contains "$out" "403 Forbidden"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
}

test_wildcard_allows_and_logs() {
    start_echo
    : >audit.log
    start_proxy "*" "" "$PWD/audit.log"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200 OK"
    assert_contains "$(cat audit.log)" '"decision": "ALLOW"'
}
