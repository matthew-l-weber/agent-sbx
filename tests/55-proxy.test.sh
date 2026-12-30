# The embedded egress proxy, exercised directly without bwrap or internet:
# fail-closed allowlist, audit JSONL, secrets header injection, and malformed
# request handling. Skips when python3 is unavailable. [ours]

requires none

# Print the embedded proxy source between the PROXY-BEGIN/END markers.
extract_proxy() {
    awk '/PROXY-BEGIN/{flag=1;next}/PROXY-END/{flag=0}flag' "$AGENT_SBX"
}

# Track background proxy/echo servers so EXIT always reaps them.
BG_PIDS=()
cleanup_bg() {
    local p
    for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do
        kill "$p" 2>/dev/null || true
    done
}

start_proxy() {
    # start_proxy ALLOW_HOSTS SECRETS_FILE LOG_FILE [PORTS]
    # PORTS defaults to 80,443 like the wrapper; "*" allows all (the echo
    # tests need it: the echo server's port is random).
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    trap cleanup_bg EXIT
    local allow="$1" secrets="$2" log="$3" ports="${4:-80,443}" dir i
    dir="$(mktemp -d "$PWD/proxy.XXXXXX")"
    PROXY_DIR="$dir"
    extract_proxy >"$PROXY_DIR/proxy.py"
    ALLOW_HOSTS="$allow" ALLOW_PORTS="$ports" SECRETS_FILE="$secrets" LOG_FILE="$log" \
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

# Start a localhost echo server (path+headers as JSON); sets ECHO_PORT/ECHO_DIR.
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
    assert_contains "$out" "malformed CONNECT target" "denial must say what was wrong"
    assert_contains "$(cat audit.log)" '"reason"' "denials must carry a reason"
    out="$(proxy_request $'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "proxy must still answer after bad requests"
}

test_malformed_request_line_is_audited() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(proxy_request $'GET /\r\n\r\n')"
    assert_contains "$out" "400 Bad Request" "malformed request line must be rejected"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "malformed request line"'
}

test_allowed_http_request_is_forwarded_and_audited() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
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
    start_proxy "127.0.0.1" "$PWD/secrets.env" "$PWD/audit.log" "*"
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

test_wildcard_denies_non_global_ip() {
    # [ours] `*` is for public egress: loopback, LAN, and metadata IPs stay
    # out unless listed explicitly.
    start_echo
    : >audit.log
    start_proxy "*" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "403 Forbidden" "wildcard must not reach loopback"
    assert_contains "$out" "list the IP explicitly" "denial must name the fix"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
}

test_explicit_name_never_resolves_to_loopback() {
    : >audit.log
    start_proxy "localhost" "" "$PWD/audit.log"
    local out
    out="$(proxy_request $'CONNECT localhost:443 HTTP/1.1\r\nHost: localhost:443\r\n\r\n')"
    assert_contains "$out" "403 Forbidden" "explicit names must not reach loopback"
    assert_contains "$out" "non-global" "denial must name the reason"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
}

test_explicit_ip_dials_directly() {
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local out
    out="$(proxy_request $'CONNECT 127.0.0.1:9 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n')"
    assert_contains "$out" "502" "explicit IP must dial (refused here), not policy-deny"
    # Only a successful dial is ALLOW; a failed upstream connect is audited
    # as DENY with an upstream reason (distinct from a policy denial).
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "upstream connection failed"'
    assert_not_contains "$(cat audit.log)" "host not allowlisted" "explicit IP must pass policy"
}

test_high_port_denied_by_default_connect() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log"
    local req out
    printf -v req 'CONNECT 127.0.0.1:%s HTTP/1.1\r\nHost: 127.0.0.1:%s\r\n\r\n' "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "403 Forbidden"
    assert_contains "$out" "AGENT_ALLOW_PORTS" "denial must name the fix"
}

test_high_port_denied_by_default_forward() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\n\r\n' "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "403 Forbidden" "forward path must enforce ports too"
}

test_star_ports_tunnel_connect() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'CONNECT 127.0.0.1:%s HTTP/1.1\r\nHost: 127.0.0.1:%s\r\n\r\n' "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200" "star ports must tunnel high ports"
}

test_malformed_ports_refuses_to_start() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    local bad dir rc
    for bad in "abc" "80,*" "0" "99999"; do
        dir="$PWD/badports.$bad"
        mkdir -p "$dir"
        extract_proxy >"$dir/proxy.py"
        ALLOW_HOSTS="" ALLOW_PORTS="$bad" SECRETS_FILE="" LOG_FILE="" \
            PROXY_HOST=127.0.0.1 PROXY_PORT=0 \
            python3 "$dir/proxy.py" "$dir/port" >"$dir/out" 2>&1 &
        local pid=$!
        rc=0
        wait "$pid" || rc=$?
        assert_status 1 "$rc" "ALLOW_PORTS=$bad must refuse to start"
        assert_contains "$(cat "$dir/out")" "invalid port" "refusal must say why"
        [[ ! -s "$dir/port" ]] || fail "no port file must appear for ALLOW_PORTS=$bad"
    done
}

start_proxy_small_limit() {
    # start_proxy_small_limit ALLOW_HOSTS SECRETS_FILE LOG_FILE PORTS LIMIT
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    trap cleanup_bg EXIT
    local allow="$1" secrets="$2" log="$3" ports="$4" limit="$5" dir i
    dir="$(mktemp -d "$PWD/proxy.XXXXXX")"
    PROXY_DIR="$dir"
    extract_proxy | sed "s/MAX_BODY_SIZE = 10 \* 1024 \* 1024/MAX_BODY_SIZE = $limit/" >"$PROXY_DIR/proxy.py"
    ALLOW_HOSTS="$allow" ALLOW_PORTS="$ports" SECRETS_FILE="$secrets" LOG_FILE="$log" \
        PROXY_HOST=127.0.0.1 PROXY_PORT=0 \
        python3 "$PROXY_DIR/proxy.py" "$PROXY_DIR/port" \
        >"$PROXY_DIR/proxy.out" 2>&1 &
    BG_PIDS+=($!)
    for i in $(seq 1 100); do
        [[ -s "$PROXY_DIR/port" ]] && break
        sleep 0.05
    done
    [[ -s "$PROXY_DIR/port" ]] || { fail "proxy did not start: $(cat "$PROXY_DIR/proxy.out" 2>/dev/null)"; return 1; }
    PROXY_PORT="$(cat "$PROXY_DIR/port")"
}

start_big_echo() {
    # Echo server that returns a body of SIZE bytes.
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    trap cleanup_bg EXIT
    local size="$1" dir i
    dir="$(mktemp -d "$PWD/echo.XXXXXX")"
    ECHO_DIR="$dir"
    cat >"$ECHO_DIR/echo.py" <<PY
import http.server, socketserver, sys
SIZE = $size
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"x" * SIZE
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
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
    [[ -s "$ECHO_DIR/port" ]] || { fail "echo server did not start: $(cat "$ECHO_DIR/echo.out" 2>/dev/null)"; return 1; }
    ECHO_PORT="$(cat "$ECHO_DIR/port")"
}

test_request_body_too_large_returns_413() {
    start_echo
    : >audit.log
    start_proxy_small_limit "127.0.0.1" "" "$PWD/audit.log" "*" 32
    local out
    out="$(proxy_request $'POST http://127.0.0.1:'"$ECHO_PORT"$'/ HTTP/1.1\r\nHost: 127.0.0.1:'"$ECHO_PORT"$'\r\nContent-Length: 64\r\nConnection: close\r\n\r\nABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKL')"
    assert_contains "$out" "413" "oversized body must be rejected"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" 'request body exceeds limit'
}

test_response_too_large_returns_502() {
    start_big_echo 128
    : >audit.log
    start_proxy_small_limit "127.0.0.1" "" "$PWD/audit.log" "*" 32
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "502" "oversized response must be rejected"
    assert_contains "$(cat audit.log)" 'response exceeds limit'
}

test_request_line_too_large_returns_400() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(python3 - "$PROXY_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(b"GET /" + b"a" * 9000 + b" HTTP/1.1\r\nHost: x\r\n\r\n")
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "oversized request line must be rejected"
    assert_contains "$out" "request line too large"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "request line too large"'
}

test_header_line_too_large_returns_400() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(python3 - "$PROXY_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\nX-Big: " + b"a" * 9000 + b"\r\n\r\n")
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "oversized header line must be rejected"
    assert_contains "$out" "request header line too large"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "request header line too large"'
}

test_too_many_headers_returns_400() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(python3 - "$PROXY_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
hdrs = b"".join(f"X-H{i}: v\r\n".encode() for i in range(120))
s.sendall(b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n" + hdrs + b"\r\n")
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "too many headers must be rejected"
    assert_contains "$out" "too many request headers"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "too many request headers"'
}

test_total_headers_too_large_returns_400() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(python3 - "$PROXY_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
# many medium headers to exceed MAX_HEADER_BYTES (64k) without any single line > 8k
hdrs = b"".join((f"X-H{i}: " + ("a" * 1000) + "\r\n").encode() for i in range(80))
s.sendall(b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n" + hdrs + b"\r\n")
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "oversized header block must be rejected"
    assert_contains "$out" "request headers too large"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_contains "$(cat audit.log)" '"reason": "request headers too large"'
}

test_chunk_header_line_too_large_returns_400() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local out
    out="$(python3 - "$PROXY_PORT" "$ECHO_PORT" <<'PY'
import socket, sys
port, echo_port = int(sys.argv[1]), int(sys.argv[2])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
req = (
    b"POST http://127.0.0.1:" + str(echo_port).encode() + b"/ HTTP/1.1\r\n"
    b"Host: 127.0.0.1:" + str(echo_port).encode() + b"\r\n"
    b"Transfer-Encoding: chunked\r\n"
    b"Connection: close\r\n\r\n" +
    b"a" * 9000 + b"\r\n"
)
s.sendall(req)
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "oversized chunk header line must be rejected"
    assert_contains "$out" "chunk header line too large"
}

test_negative_chunk_size_returns_400() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local out
    out="$(python3 - "$PROXY_PORT" "$ECHO_PORT" <<'PY'
import socket, sys
port, echo_port = int(sys.argv[1]), int(sys.argv[2])
s = socket.create_connection(("127.0.0.1", port), timeout=5)
req = (
    b"POST http://127.0.0.1:" + str(echo_port).encode() + b"/ HTTP/1.1\r\n"
    b"Host: 127.0.0.1:" + str(echo_port).encode() + b"\r\n"
    b"Transfer-Encoding: chunked\r\n"
    b"Connection: close\r\n\r\n"
    b"-1\r\nA\r\n0\r\n\r\n"
)
s.sendall(req)
s.shutdown(socket.SHUT_WR)
chunks = []
while True:
    d = s.recv(4096)
    if not d: break
    chunks.append(d)
sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
PY
)"
    assert_contains "$out" "400" "negative chunk size must be rejected"
    assert_contains "$out" "invalid chunk size" "denial must name the bad chunk"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
}

test_negative_content_length_returns_400() {
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local out
    printf -v out 'POST http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Length: -1\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$out")"
    assert_contains "$out" "400" "negative Content-Length must be rejected"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
}

test_connection_cap_returns_503() {
    : >audit.log
    start_proxy "" "" "$PWD/audit.log"
    local out
    out="$(timeout 10 python3 - "$PROXY_PORT" <<'PY'
import select, socket, sys
port = int(sys.argv[1])
socks = []
try:
    for _ in range(70):
        s = socket.create_connection(("127.0.0.1", port), timeout=5)
        socks.append(s)
    ready, _, _ = select.select(socks, [], [], 3)
    got = b""
    for s in ready:
        data = s.recv(4096)
        if b"503" in data:
            got = data
            break
    sys.stdout.write(got.decode("latin1", "replace"))
finally:
    for s in socks:
        s.close()
PY
)"
    assert_contains "$out" "503" "connection cap must reject excess connections"
    assert_contains "$(cat audit.log)" '"reason": "connection limit"'
}

test_explicit_name_denies_non_global_resolved_ips() {
    # [ours] SSRF guard: an allowlisted hostname must not resolve to
    # loopback/private/ULA/CGNAT or IPv4-mapped loopback.
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    extract_proxy >"$PWD/proxy.py"
    cat >"$PWD/check.py" <<'PY'
import os, socket, ipaddress, sys
# load proxy functions without starting the server
src = open(sys.argv[1]).read()
src = src.split('# Bind address is env-driven')[0]
os.environ['ALLOW_HOSTS'] = 'googleapis.com,github.com'
os.environ['ALLOW_PORTS'] = '80,443'
ns = {}
exec(compile(src, sys.argv[1], 'exec'), ns)
decide = ns['decide']
RouteDenied = ns['RouteDenied']

real_gai = socket.getaddrinfo
cases = [
    ('mapped-loopback.googleapis.com', ('::ffff:127.0.0.1', 0, 0, 0), socket.AF_INET6),
    ('private.googleapis.com', ('10.0.0.5', 0), socket.AF_INET),
    ('ula.googleapis.com', ('fd00::1', 0, 0, 0), socket.AF_INET6),
    ('cgnat.googleapis.com', ('100.64.0.1', 0), socket.AF_INET),
    ('linklocal.googleapis.com', ('169.254.169.254', 0), socket.AF_INET),
]
for host, sockaddr, fam in cases:
    def fake(hostname, port, *a, family=0, type=0, proto=0, flags=0, _sa=sockaddr, _fam=fam, _host=host):
        if hostname == _host:
            return [(_fam, socket.SOCK_STREAM, 6, '', _sa)]
        return real_gai(hostname, port, family, type, proto, flags)
    socket.getaddrinfo = fake
    try:
        kind, ips = decide(host)
        print(f'BAD {host} allowed -> {ips}')
    except RouteDenied as e:
        print(f'DENY {host} {e.reason}')
    except Exception as e:
        print(f'ERR {host} {e}')
socket.getaddrinfo = real_gai
PY
    set +e
    output="$(timeout 30 python3 "$PWD/check.py" "$PWD/proxy.py" 2>&1)"
    status=$?
    set -e
    assert_status 0 "$status" "$output"
    assert_contains "$output" "DENY mapped-loopback.googleapis.com"
    assert_contains "$output" "DENY private.googleapis.com"
    assert_contains "$output" "DENY ula.googleapis.com"
    assert_contains "$output" "DENY cgnat.googleapis.com"
    assert_contains "$output" "DENY linklocal.googleapis.com"
    assert_not_contains "$output" "BAD " "non-global resolved IP must not be allowed"
}

test_nul_in_hostname_is_rejected() {
    # [ours] Embedded NUL would suffix-match the allowlist while getaddrinfo
    # truncates at the NUL (red-team bypass); reject control characters.
    : >audit.log
    start_proxy "github.com" "" "$PWD/audit.log"
    local out
    out="$(python3 - "$PROXY_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
for target in (b"CONNECT 1.1.1.1\x00.github.com:443 HTTP/1.1\r\nHost: x\r\n\r\n",
               b"GET http://1.1.1.1\x00.github.com/ HTTP/1.1\r\nHost: x\r\n\r\n"):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall(target)
    s.shutdown(socket.SHUT_WR)
    chunks = []
    while True:
        d = s.recv(4096)
        if not d: break
        chunks.append(d)
    sys.stdout.write(b"".join(chunks).decode("latin1", "replace"))
    sys.stdout.write("\n---\n")
PY
)"
    local connect_out="${out%%---*}"
    local forward_out="${out#*---}"
    assert_contains "$connect_out" "403" "NUL CONNECT must be denied"
    assert_contains "$connect_out" "invalid host" "denial must name the reason"
    assert_contains "$forward_out" "403" "NUL forward must be denied"
    assert_contains "$forward_out" "invalid host" "denial must name the reason"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_not_contains "$(cat audit.log)" '"decision": "ALLOW"' "NUL hostname must never allow"
}

# Serve one fixed byte string per connection (upstreams that stock
# http.server cannot impersonate); sets RAW_PORT.
start_raw_server() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    RAW_DIR="$PWD/raw"
    mkdir -p "$RAW_DIR"
    cp "$1" "$RAW_DIR/response.bin"
    python3 - "$RAW_DIR" <<'PY' &
import socket, sys
d = sys.argv[1]
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(5)
open(d + "/port", "w").write(str(srv.getsockname()[1]))
payload = open(d + "/response.bin", "rb").read()
while True:
    conn, _ = srv.accept()
    try:
        conn.recv(65536)
        conn.sendall(payload)
    finally:
        conn.close()
PY
    BG_PIDS+=("$!")
    trap cleanup_bg EXIT
    local i
    for i in $(seq 1 100); do
        [[ -s "$RAW_DIR/port" ]] && break
        sleep 0.05
    done
    [[ -s "$RAW_DIR/port" ]] || { fail "raw server did not start"; return 1; }
    RAW_PORT="$(cat "$RAW_DIR/port")"
}

test_forward_upstream_protocol_error_is_audited() {
    # [ours] Upstream garbage must be a 502 + DENY, not an EOF with no audit.
    printf 'THIS IS NOT HTTP\r\n\r\n' >garbage.bin
    start_raw_server garbage.bin
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' \
        "$RAW_PORT" "$RAW_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "502" "protocol error must be a 502"
    assert_contains "$out" "upstream protocol error" "denial must name the reason"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_not_contains "$(cat audit.log)" '"decision": "ALLOW"' "failed upstream must never allow"
}

test_forward_strips_proxy_authorization() {
    # [ours] Hop-by-hop credentials must not leak upstream.
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nProxy-Authorization: sekret\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200 OK"
    assert_not_contains "$out" "sekret" "proxy credentials must not leak upstream"
}

test_forward_strips_proxy_authenticate() {
    # [ours] Upstream proxy challenges must not leak downstream.
    printf 'HTTP/1.1 200 OK\r\nProxy-Authenticate: NTLM\r\nContent-Length: 7\r\nConnection: close\r\n\r\nOKBODY1' >auth.bin
    start_raw_server auth.bin
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n' \
        "$RAW_PORT" "$RAW_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "200 OK"
    assert_contains "$out" "OKBODY1" "body must still relay"
    assert_not_contains "$out" "NTLM" "proxy challenge must not leak downstream"
}

test_forward_client_disconnect_leaves_single_allow() {
    # [ours] Relay failures must not append a contradictory DENY after ALLOW.
    { printf 'HTTP/1.1 200 OK\r\nContent-Length: 2000000\r\nConnection: close\r\n\r\n'; head -c 2000000 /dev/zero; } >bigresp.bin
    start_raw_server bigresp.bin
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    PROXY_PORT="$PROXY_PORT" RAW_PORT="$RAW_PORT" python3 - <<'PY'
import os, socket
s = socket.create_connection(("127.0.0.1", int(os.environ["PROXY_PORT"])))
req = ("GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n"
       % (os.environ["RAW_PORT"], os.environ["RAW_PORT"]))
s.sendall(req.encode())
s.close()
PY
    # Poll for ALLOW (bounded), then settle: a trailing DENY would land
    # microseconds later on broken code, so check absence after a beat.
    local i
    for i in $(seq 1 100); do
        grep -q '"decision": "ALLOW"' audit.log 2>/dev/null && break
        sleep 0.05
    done
    sleep 0.2
    assert_contains "$(cat audit.log)" '"decision": "ALLOW"' "completed upstream must allow"
    assert_not_contains "$(cat audit.log)" '"decision": "DENY"' "dead client must not append a deny"
}

test_forward_rejects_illegal_client_header() {
    # [ours] Client headers that http.client refuses must be a 400 + DENY,
    # not an EOF with no audit (the ValueError hole).
    start_echo
    : >audit.log
    start_proxy "127.0.0.1" "" "$PWD/audit.log" "*"
    local req out
    printf -v req 'GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nX-Bad: a\rb\r\nConnection: close\r\n\r\n' \
        "$ECHO_PORT" "$ECHO_PORT"
    out="$(proxy_request "$req")"
    assert_contains "$out" "400" "illegal header must be a 400"
    assert_contains "$out" "invalid request header" "denial must name the reason"
    assert_contains "$(cat audit.log)" '"decision": "DENY"'
    assert_not_contains "$(cat audit.log)" '"decision": "ALLOW"' "rejected request must never allow"
}

test_invalid_ports_fail_cleanly() {
    # [ours] Non-numeric ports must be a clean refusal, not a traceback.
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    extract_proxy >proxy.py
    local out st=0
    out="$(ALLOW_PORTS="²" ALLOW_HOSTS="example.com" LOG_FILE="$PWD/audit.log" timeout 20 python3 proxy.py 2>&1)" || st=$?
    assert_status 1 "$st" "bad ports must refuse to start"
    assert_contains "$out" "invalid port" "refusal must name the problem"
    assert_not_contains "$out" "Traceback" "refusal must not traceback"
}

test_bad_secrets_header_name_refuses_startup() {
    # [ours] An illegal injection header name must fail fast at load.
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    extract_proxy >proxy.py
    printf 'example.com|Bad Header|x\n' >secrets.env
    local out st=0
    out="$(SECRETS_FILE="$PWD/secrets.env" ALLOW_HOSTS="example.com" LOG_FILE="$PWD/audit.log" timeout 20 python3 proxy.py 2>&1)" || st=$?
    assert_status 1 "$st" "bad header name must refuse to start"
    assert_contains "$out" "invalid header name" "refusal must name the problem"
    assert_not_contains "$out" "Traceback" "refusal must not traceback"
}

test_bad_secrets_header_value_refuses_startup() {
    # [ours] An illegal injection header value must fail fast at load.
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    extract_proxy >proxy.py
    # \x01, not \r: universal newlines would split a CR into two lines.
    printf 'example.com|X-Key|a\x01b\n' >secrets.env
    local out st=0
    out="$(SECRETS_FILE="$PWD/secrets.env" ALLOW_HOSTS="example.com" LOG_FILE="$PWD/audit.log" timeout 20 python3 proxy.py 2>&1)" || st=$?
    assert_status 1 "$st" "bad header value must refuse to start"
    assert_contains "$out" "invalid header value" "refusal must name the problem"
    assert_not_contains "$out" "Traceback" "refusal must not traceback"
}

test_audit_log_mode_is_tightened() {
    # [ours] A pre-existing loose audit log must be tightened to 0600.
    : >audit.log
    chmod 644 audit.log
    start_proxy "example.com" "" "$PWD/audit.log"
    local req out mode
    printf -v req 'GET http://denied.invalid/ HTTP/1.1\r\nHost: denied.invalid\r\nConnection: close\r\n\r\n'
    out="$(proxy_request "$req")"
    assert_contains "$out" "403" "request must be denied and logged"
    mode="$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' audit.log)"
    assert_contains "$mode" "0o600" "audit log must be owner-only"
}
