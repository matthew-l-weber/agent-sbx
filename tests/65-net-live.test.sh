# Live network behavior: what the agent can and cannot connect to.
# Listener pattern after ai-bwrap 65-net-live (MIT); matching semantics after
# ai-jail filtered_egress (behavioral parity only -- no GPL code is used).
# Skipped: host-port forwarding (no such feature; tracked gap).

requires net

# Listen on ADDR:PORT on the host in the background; sets LISTENER_PID.
listen_on_host() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    python3 - "$1" "$2" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_INET6 if ":" in sys.argv[1] else socket.AF_INET)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((sys.argv[1], int(sys.argv[2])))
s.listen()
s.settimeout(30)
try:
    while True:
        s.accept()[0].close()
except Exception:
    pass
PY
    LISTENER_PID=$!
    sleep 0.5
}

# This host's LAN source address, or empty without a default route.
host_lan_address() {
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}

test_host_localhost_is_unreachable() {
    listen_on_host 127.0.0.1 38471
    run_ai sh -c "timeout 5 bash -c 'echo > /dev/tcp/127.0.0.1/38471' 2>/dev/null && echo open || echo closed"
    kill "$LISTENER_PID" 2>/dev/null || true
    assert_status 0 "$status"
    assert_contains "$output" "closed" "the host's localhost must not be reachable"
}

test_host_lan_address_is_unreachable() {
    local addr
    addr="$(host_lan_address)"
    [[ -n "$addr" ]] || skip_test "host has no IPv4 default route"
    listen_on_host 0.0.0.0 38472
    run_ai sh -c "timeout 5 bash -c 'echo > /dev/tcp/$addr/38472' 2>/dev/null && echo open || echo closed"
    kill "$LISTENER_PID" 2>/dev/null || true
    assert_contains "$output" "closed" "the host's LAN address must not be reachable"
}

test_sandbox_loopback_still_works() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    run_ai sh -c '
        python3 -m http.server 38473 --bind 127.0.0.1 >/dev/null 2>&1 & sleep 1
        timeout 5 bash -c "echo > /dev/tcp/127.0.0.1/38473" && echo open || echo closed
        kill %1'
    assert_contains "$output" "open"
}

test_proxy_cannot_be_tampered_with() {
    # The enforcement point lives outside: unreachable path, intact record.
    AGENT_LOG_FILE="$PWD/audit.log" run_ai sh -c 'cat "$HOME/agent-stack/logs/egress.jsonl" 2>/dev/null || echo UNREACHABLE'
    assert_contains "$output" "UNREACHABLE" "audit log must not be visible inside"
    grep -q '"decision": "DENY"' "$PWD/audit.log" || fail "preflight DENY must be logged"
}

test_denied_connect_fails_fast_not_timeout() {
    run_ai sh -c 'curl -sS --max-time 8 -o /dev/null https://example.com 2>/dev/null; echo "rc=$?"'
    assert_contains "$output" "rc=56" "denial must be a fast proxy 403, not a hang"
}

test_egress_matching_subdomain_suffix_case() {
    # Policy is asserted via the audit log, not origin behavior: robust
    # against whatever the far end serves.
    AGENT_LOG_FILE="$PWD/audit.log" run_ai sh -c '
        curl -sS --max-time 10 -o /dev/null https://gist.github.com 2>/dev/null
        curl -sS --max-time 10 -o /dev/null https://api.github.com 2>/dev/null
        curl -sS --max-time 8 -o /dev/null https://github.com.evil.com 2>/dev/null
        curl -sS --max-time 8 -o /dev/null https://notgithub.com 2>/dev/null
        curl -sS --max-time 10 -o /dev/null https://GiTHuB.com 2>/dev/null
        echo fetched' >/dev/null
    assert_contains "$(grep '"host": "gist.github.com"' "$PWD/audit.log")" '"decision": "ALLOW"' "subdomains must match"
    assert_contains "$(grep '"host": "api.github.com"' "$PWD/audit.log")" '"decision": "ALLOW"' "subdomains must match"
    assert_contains "$(grep 'github.com.evil.com' "$PWD/audit.log")" '"decision": "DENY"' "suffix trick must fail"
    assert_contains "$(grep '"host": "notgithub.com"' "$PWD/audit.log")" '"decision": "DENY"' "unlisted hosts must fail"
    assert_contains "$(grep '"host": "github.com"' "$PWD/audit.log")" '"decision": "ALLOW"' "matching must be case-insensitive"
}

test_ip_literal_denied_unless_listed() {
    AGENT_LOG_FILE="$PWD/audit.log" run_ai sh -c 'curl -sS --max-time 8 -o /dev/null https://1.1.1.1/ 2>/dev/null; echo done' >/dev/null
    assert_contains "$(grep '"host": "1.1.1.1"' "$PWD/audit.log")" '"decision": "DENY"'
}

test_ip_literal_allowed_when_listed() {
    AGENT_LOG_FILE="$PWD/audit.log" AGENT_EXTRA_HOSTS="1.1.1.1" run_ai sh -c 'curl -sS --max-time 10 -o /dev/null https://1.1.1.1/ 2>/dev/null; echo done' >/dev/null
    assert_contains "$(grep '"host": "1.1.1.1"' "$PWD/audit.log")" '"decision": "ALLOW"'
}

test_any_port_tunnels_with_audit() {
    # Ports are allowlisted too (default 80,443): SSH-over-CONNECT needs an
    # explicit AGENT_ALLOW_PORTS=22. The port is always on the audit record.
    # stdin must stay open through the CONNECT; instant EOF aborts it.
    AGENT_LOG_FILE="$PWD/audit.log" AGENT_ALLOW_PORTS="22" run_ai sh -c '(sleep 6; echo) | timeout 8 socat - PROXY:127.0.0.1:github.com:22,proxyport=8888 2>/dev/null | head -1'
    assert_contains "$output" "SSH" "expected an SSH banner through the tunnel"
    assert_contains "$(grep '"host": "github.com"' "$PWD/audit.log" | grep 22)" '"decision": "ALLOW"'
}

test_lan_ssh_when_configured() {
    # TEST_LAN_SSH_HOST may carry a user (mlweber@host); only the host part
    # enters the allowlist and audit trail.
    [[ -n "${TEST_LAN_SSH_HOST:-}" ]] || skip_test "set TEST_LAN_SSH_HOST to exercise LAN SSH"
    local ssh_host="${TEST_LAN_SSH_HOST##*@}"
    AGENT_LOG_FILE="$PWD/audit.log" AGENT_ALLOW_PORTS="22" AGENT_EXTRA_HOSTS="$ssh_host" run_ai sh -c \
        "ssh -o BatchMode=yes -o PreferredAuthentications=none -o ConnectTimeout=8 -o ProxyCommand='socat - PROXY:127.0.0.1:%h:%p,proxyport=8888' $TEST_LAN_SSH_HOST 2>&1 | head -2"
    assert_contains "$(grep "\"host\": \"$ssh_host\"" "$PWD/audit.log")" '"decision": "ALLOW"' "tunnel must open"
    [[ "$output" == *"Permission denied"* || "$output" == *"Host key verification failed"* ]] ||
        fail "expected sshd to answer (auth outcome depends on host keys): $output"
}

test_wildcard_allows_global_egress() {
    # [ours] Lives here, not 55-proxy: a positive wildcard case needs a
    # globally-routable target, which only exists with real internet.
    AGENT_LOG_FILE="$PWD/audit.log" AGENT_ALLOW_HOSTS="*" run_ai sh -c 'curl -sS --max-time 10 -o /dev/null https://github.com 2>/dev/null; echo done' >/dev/null
    assert_contains "$(grep '"host": "github.com"' "$PWD/audit.log")" '"decision": "ALLOW"'
}
