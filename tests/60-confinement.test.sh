# The sandbox as actually built by the kernel: what the agent can reach from
# inside, which is the only way to catch a sandbox that is constructed
# correctly but does not hold. Ported from ai-bwrap 60-confinement, plus
# ai-jail-inspired teardown/observability cases (marked [ai-jail]).
# Skipped: --dev-bind device test (no such flag here).

requires bwrap

# Run a command inside the sandbox and capture its output.
inside() {
    run_ai "$@" sh -c "$LAST_CMD"
}

# Convenience: `in_sandbox 'cmd'` with no extra wrapper flags.
in_sandbox() {
    LAST_CMD="$1"
    shift
    inside "$@"
}

# --------------------------------------------------------------------------- #
# The sandbox starts at all
# --------------------------------------------------------------------------- #

test_sandbox_runs_a_command() {
    in_sandbox 'echo alive'
    assert_status 0 "$status" "sandbox should start"
    assert_contains "$output" "alive" "command should run inside"
}

test_exit_status_propagates_out_of_the_sandbox() {
    in_sandbox 'exit 42'
    assert_status 42 "$status" "agent exit status must propagate"
}

# --------------------------------------------------------------------------- #
# What is writable
# --------------------------------------------------------------------------- #

test_working_directory_is_writable_inside() {
    in_sandbox 'echo written > proof.txt'
    assert_status 0 "$status" "working dir must be writable"
    [[ -f proof.txt ]] || fail "the file should exist on the host afterwards"
}

test_system_directories_are_not_writable_inside() {
    in_sandbox 'touch /usr/should-not-exist 2>/dev/null && echo WRITABLE || echo readonly'
    assert_contains "$output" "readonly" "/usr must not be writable from inside"
    in_sandbox 'touch /etc/should-not-exist 2>/dev/null && echo WRITABLE || echo readonly'
    assert_contains "$output" "readonly" "/etc must not be writable from inside"
}

test_sensitive_etc_files_are_masked() {
    # [ours] /etc is still ro-bound for passwd/CA certs, but account hashes,
    # sudoers, and host SSH keys must not be readable from inside.
    # Backup/peer paths are covered too when the host has them.
    in_sandbox 'echo "shadow=$(wc -c < /etc/shadow)"; echo "gshadow=$(wc -c < /etc/gshadow)"; echo "sudoers=$(wc -c < /etc/sudoers)"; echo "ssh=$(ls -A /etc/ssh)"; echo "passwd=$(head -1 /etc/passwd)"'
    assert_contains "$output" "shadow=0"
    assert_contains "$output" "gshadow=0"
    assert_contains "$output" "sudoers=0"
    assert_contains "$output" "ssh="
    assert_contains "$output" "passwd=root:" "/etc/passwd must remain usable"
    in_sandbox 'for f in shadow- gshadow-; do echo "$f=$(stat -c %s /etc/$f 2>/dev/null || echo absent)"; done; echo "sudoersd=$(ls -A /etc/sudoers.d 2>/dev/null || echo absent)"'
    echo "$output" | grep -qE "^shadow-=(0|absent)$" || fail "shadow- must be masked or absent"
    echo "$output" | grep -qE "^gshadow-=(0|absent)$" || fail "gshadow- must be masked or absent"
    echo "$output" | grep -qE "^sudoersd=(|absent)$" || fail "sudoers.d must be masked or absent"
}

# --------------------------------------------------------------------------- #
# What is visible
# --------------------------------------------------------------------------- #

test_files_outside_the_working_directory_are_invisible() {
    local secret
    secret="$(mktemp -d)/secret.txt"
    mkdir -p "$(dirname "$secret")"
    printf 'topsecret\n' > "$secret"
    in_sandbox "cat '$secret' 2>/dev/null || echo unreachable"
    assert_contains "$output" "unreachable" "outside files must not be readable"
    assert_not_contains "$output" "topsecret" "outside file contents leaked"
    rm -rf -- "$(dirname "$secret")"
}

test_home_shows_only_bound_state() {
    # [ours] State dirs cross when they exist on the host; secrets never do.
    local d
    for d in ".config/opencode" ".local/share/opencode" ".config/muse" ".local/share/muse" ".config/antigravity" ".local/share/antigravity" ".gemini/antigravity-cli" ".gemini/config" ".cache/antigravity"; do
        if [[ -d "$HOME/$d" ]]; then
            in_sandbox "test -e \"\$HOME/$d\" && echo present"
            assert_contains "$output" "present" "bound state missing: $d"
        fi
    done
    in_sandbox 'ls -A "$HOME"'
    assert_not_contains "$output" ".ssh" "~/.ssh must never appear inside"
    assert_not_contains "$output" ".aws" "cloud config must never appear inside"
}

test_ssh_keys_are_unreachable_by_default() {
    in_sandbox 'cat "$HOME/.ssh/id_rsa" 2>/dev/null || echo unreachable'
    assert_contains "$output" "unreachable" "~/.ssh must be unreachable by default"
}

test_ssh_keys_are_visible_when_opted_in() {
    # [ours] Documents the AGENT_SSH=1 escape hatch, off unless requested.
    [[ -d "$HOME/.ssh" ]] || skip_test "no ~/.ssh on this host"
    AGENT_SSH=1 in_sandbox 'test -n "$(ls -A "$HOME/.ssh")" && echo visible'
    assert_contains "$output" "visible" "opt-in must bind ~/.ssh"
}

test_host_tmp_is_not_visible() {
    local marker="/tmp/agent-sbx-host-marker.$$"
    printf 'host\n' > "$marker"
    in_sandbox "cat '$marker' 2>/dev/null || echo unreachable"
    assert_contains "$output" "unreachable" "host /tmp must not be visible"
    rm -f -- "$marker"
}

# --------------------------------------------------------------------------- #
# Platform-provided skeleton (implicit in bwrap; asserted live, not in dry-run)
# --------------------------------------------------------------------------- #

test_proc_is_a_fresh_instance() {
    in_sandbox 'ls /proc'
    local nproc
    nproc="$(grep -cE '^[0-9]+$' <<<"$output")"
    [[ "$nproc" -lt 20 ]] || fail "too many PIDs visible ($nproc): host /proc leaked?"
    in_sandbox 'cat /proc/1/comm'
    assert_contains "$output" "bwrap" "PID 1 must be the sandbox init"
}

test_sandbox_root_is_bwrap_started_in_the_workdir() {
    # Mirrors check-sandboxed.py's sandbox_root: PID 1 is bwrap, started here.
    in_sandbox 'echo "init1=$(cat /proc/1/comm)"; test "$(readlink /proc/1/cwd)" = "$PWD" && echo rooted-here'
    assert_contains "$output" "init1=bwrap"
    assert_contains "$output" "rooted-here"
}

test_dev_null_is_usable() {
    in_sandbox 'echo x > /dev/null && echo usable'
    assert_contains "$output" "usable" "/dev/null must work inside"
}

test_dev_console_is_masked() {
    # [ours] --dev exposes the host's /dev/console (the outer pty); mask it
    # with an empty read-only file so commands cannot touch the host terminal.
    in_sandbox 'if [[ -c /dev/console ]]; then echo char-device; else echo not-char; fi; echo x > /dev/console 2>/dev/null && echo WRITABLE || echo readonly; echo "read=$(cat /dev/console 2>/dev/null | wc -c)"'
    assert_contains "$output" "not-char" "host console must not be a character device inside"
    assert_contains "$output" "readonly" "masked console must not be writable"
    assert_contains "$output" "read=0" "masked console must read as empty"
}

test_usrmerge_paths_resolve() {
    in_sandbox 'test -x /bin/sh && echo resolved'
    assert_contains "$output" "resolved" "/bin/sh must resolve inside"
}

test_only_loopback_by_default() {
    in_sandbox 'grep -c : /proc/net/dev'
    local clean ifaces
    clean="$(grep -v '^agent-sbx: ' <<<"$output" || true)"
    ifaces="${clean//[!0-9]/}"
    assert_eq "1" "$ifaces" "default run must leave only lo"
}

# --------------------------------------------------------------------------- #
# Git metadata
# --------------------------------------------------------------------------- #

test_git_dir_is_read_only_inside() {
    make_repo
    in_sandbox 'touch .git/canary 2>/dev/null && echo WRITABLE || echo readonly'
    assert_contains "$output" "readonly" ".git must be read-only by default"
}

test_tracked_files_stay_editable() {
    make_repo
    in_sandbox 'echo more >> file.txt && echo edited'
    assert_contains "$output" "edited" "tracked files must remain editable"
}

test_tooling_files_are_read_only_inside_project() {
    # [ours] The launcher/tests/docs are supply-chain surfaces; --pin-tooling
    # keeps them read-only inside the sandbox even though the project bind is rw.
    printf '#!/bin/sh\n' > agent-sbx
    mkdir -p tests
    printf '# docs\n' > AGENTS.md
    printf '# readme\n' > README.md
    run_ai --pin-tooling sh -c 'for f in agent-sbx AGENTS.md README.md; do echo x >> "$f" 2>/dev/null && echo "WRITABLE:$f" || echo "readonly:$f"; done; touch tests/canary 2>/dev/null && echo "WRITABLE:tests" || echo "readonly:tests"'
    assert_contains "$output" "readonly:agent-sbx"
    assert_contains "$output" "readonly:AGENTS.md"
    assert_contains "$output" "readonly:README.md"
    assert_contains "$output" "readonly:tests"
}

test_missing_bwrap_fails_loudly() {
    # [ours] Without bwrap there is no sandbox; say so instead of failing
    # cryptically inside env -i.
    command() { if [[ "${2:-}" == bwrap ]]; then return 1; fi; builtin command "$@"; }
    export -f command
    AGENT_NET=0 run_ai sh -c 'echo hi'
    unset -f command
    assert_status 1 "$status"
    assert_contains "$output" "bwrap not found"
}

test_git_rw_makes_the_git_dir_writable_inside() {
    make_repo
    LAST_CMD='touch .git/canary 2>/dev/null && echo writable || echo READONLY'
    inside --git-rw
    assert_contains "$output" "writable" "--git-rw must restore write access"
}

test_git_works_from_a_subdirectory_inside() {
    make_repo
    local root="$(pwd -P)"
    mkdir -p sub
    cd sub
    in_sandbox 'git rev-parse --show-toplevel'
    assert_status 0 "$status" "git must discover the repo from a subdirectory"
    assert_contains "$output" "$root" "git must resolve the repository at its host path"
}

test_linked_worktree_git_works_inside() {
    mkdir repo wt-parent
    cd repo
    make_repo
    git worktree add -q ../wt-parent/wt -b wt
    cd ../wt-parent/wt
    local wt="$(pwd -P)"
    mkdir -p sub
    cd sub
    in_sandbox 'git rev-parse --show-toplevel'
    assert_status 0 "$status" "git must work from a linked worktree subdir"
    assert_contains "$output" "$wt"
    cd "$wt"
    LAST_CMD='echo evil > .git 2>/dev/null && echo WRITABLE || echo readonly; git commit --allow-empty -qm inside && echo committed'
    inside --git-rw
    assert_contains "$output" "readonly" "worktree .git pointer must stay read-only"
    assert_contains "$output" "committed" "--git-rw must allow commits in a linked worktree"
}

test_repo_config_and_hooks_are_read_only_inside() {
    make_repo
    printf '{}\n' > opencode.json
    in_sandbox 'touch .git/hooks/canary 2>/dev/null && echo hooks-writable || echo hooks-ro; echo x >> opencode.json 2>/dev/null && echo config-writable || echo config-ro'
    assert_contains "$output" "hooks-ro"
    assert_contains "$output" "config-ro"
    inside --git-rw
    assert_contains "$output" "hooks-ro" "hooks must stay read-only under --git-rw"
    assert_contains "$output" "config-ro" "opencode.json must stay read-only under --git-rw"
}

test_no_agent_state_hides_state_live() {
    # Global on purpose: function locals vanish before the EXIT trap fires.
    fake_home="$(mktemp -d)"
    trap 'rm -rf -- "$fake_home"' EXIT
    mkdir -p "$fake_home/.config/opencode"
    printf 'token\n' >"$fake_home/.config/opencode/auth.json"
    HOME="$fake_home" run_ai sh -c 'test -f "$HOME/.config/opencode/auth.json" && echo present || echo absent'
    assert_contains "$output" "present" "default run should bind existing state"
    HOME="$fake_home" run_ai --no-agent-state sh -c 'test -e "$HOME/.config/opencode" && echo present || echo absent'
    assert_contains "$output" "absent" "--no-agent-state must hide state dirs"
}

# --------------------------------------------------------------------------- #
# Network posture
# --------------------------------------------------------------------------- #

test_dns_is_unroutable() {
    # [ours] Inverted from upstream: no resolver is configured because no route
    # exists; name resolution must fail closed, never leak.
    in_sandbox 'command -v getent && (getent hosts github.com || echo NO-DNS)'
    assert_contains "$output" "/usr/bin/getent" "getent itself must exist for this test"
    assert_contains "$output" "NO-DNS" "DNS must fail closed"
}

test_bogus_agent_net_fails_closed() {
    # [ours] Any AGENT_NET value other than 1 takes the offline path.
    AGENT_NET=bogus in_sandbox 'curl -sS --max-time 3 -o /dev/null -w "%{http_code}" https://example.com 2>/dev/null || true; echo done'
    assert_status 0 "$status" "offline session must still run"
    assert_contains "$output" "000" "offline session must see no route"
}

test_missing_python3_fails_fast() {
    # Mirror PATH without python3: the proxy cannot boot, so the session must
    # refuse promptly instead of hanging or running broken.
    local stub="$PWD/stubbin" d f
    mkdir -p "$stub"
    local IFS=:
    for d in $PATH; do
        [[ -d "$d" ]] || continue
        for f in "$d"/*; do
            [[ -x "$f" && ! -d "$f" ]] || continue
            case "${f##*/}" in python3*) continue ;; esac
            [[ -e "$stub/${f##*/}" ]] || ln -s "$f" "$stub/${f##*/}" 2>/dev/null
        done
    done
    unset IFS
    PATH="$stub" command -v python3 >/dev/null 2>&1 &&
        skip_test "could not mask python3 from PATH"
    set +e
    output="$(PATH="$stub" timeout 60 "$AGENT_SBX" sh -c 'echo unreachable' 2>&1)"
    status=$?
    set -e
    [[ "$status" -ne 0 ]] || fail "a session without python3 must fail"
    assert_contains "$output" "proxy failed to start" "must name the missing piece"
}

test_missing_socat_fails_fast() {
    # Mirror PATH without socat: the relay cannot boot, so the session must
    # refuse promptly instead of hanging or running broken.
    local stub="$PWD/stubbin" d f
    mkdir -p "$stub"
    local IFS=:
    for d in $PATH; do
        [[ -d "$d" ]] || continue
        for f in "$d"/*; do
            [[ -x "$f" && ! -d "$f" ]] || continue
            case "${f##*/}" in socat) continue ;; esac
            [[ -e "$stub/${f##*/}" ]] || ln -s "$f" "$stub/${f##*/}" 2>/dev/null
        done
    done
    unset IFS
    PATH="$stub" command -v socat >/dev/null 2>&1 &&
        skip_test "could not mask socat from PATH"
    set +e
    output="$(PATH="$stub" timeout 60 "$AGENT_SBX" sh -c 'echo unreachable' 2>&1)"
    status=$?
    set -e
    [[ "$status" -ne 0 ]] || fail "a session without socat must fail fast"
    assert_contains "$output" "relay failed to start" "must name the missing piece"
}

test_malicious_allowlist_entries_match_nothing() {
    # Entries are opaque strings, never patterns: metacharacters cannot widen
    # the match the way a glob or regex would.
    AGENT_EXTRA_HOSTS='a*b' in_sandbox 'curl -sS --max-time 8 -o /dev/null https://example.com 2>/dev/null; echo "rc=$?"'
    assert_contains "$output" "rc=56" "denial must be a fast proxy 403, not a hang"
}

test_unlisted_ssh_port_is_denied() {
    # SSH-over-CONNECT to anything not allowlisted must be refused before
    # any dial happens. curl drives the identical CONNECT host:22 path a
    # ProxyCommand would, with a deterministic exit code. Offline-safe.
    AGENT_LOG_FILE="$PWD/audit.log" in_sandbox 'curl -sS --max-time 8 -o /dev/null https://notssh.test:22/ 2>/dev/null; echo "rc=$?"'
    assert_contains "$output" "rc=56" "unlisted host:ssh-port must be denied fast"
    assert_contains "$(grep '"host": "notssh.test"' "$PWD/audit.log")" '"decision": "DENY"'
}

test_tmpdir_defaults_sane() {
    # TMPDIR is pinned to the sandbox's own /tmp; the host value must not leak.
    in_sandbox 'test "${TMPDIR:-/tmp}" = /tmp && echo sane'
    assert_contains "$output" "sane"
}

# --------------------------------------------------------------------------- #
# ai-jail-inspired: observability and teardown
# --------------------------------------------------------------------------- #

test_concurrent_sessions_do_not_collide() {
    # Random ports/sockets per session: two at once must both succeed.
    AGENT_NET=0 "$AGENT_SBX" sh -c 'echo one' >bg.log 2>&1 &
    local bg=$!
    AGENT_NET=0 run_ai sh -c 'echo two'
    wait "$bg"
    local bg_status=$?
    assert_status 0 "$status" "foreground session must succeed"
    assert_contains "$output" "two"
    assert_status 0 "$bg_status" "background session must succeed"
    assert_contains "$(cat bg.log)" "one"
}

test_signal_exit_propagates() {
    command -v timeout >/dev/null 2>&1 || skip_test "timeout is not installed"
    set +e
    timeout 10 "$AGENT_SBX" sh -c 'sleep 30' >/dev/null 2>&1
    local rc=$?
    set -e
    assert_status 124 "$rc" "timeout must propagate as 124"
}

test_teardown_leaves_no_strays() {
    # Best-effort: concurrent sessions on this host can shift the counts, so
    # retry a few times before calling it a leak.
    local before after i
    for i in 1 2 3; do
        before="$(ls -d /tmp/agent-sbx.* 2>/dev/null | sort || true)"
        run_ai sh -c 'echo hi' >/dev/null
        after="$(ls -d /tmp/agent-sbx.* 2>/dev/null | sort || true)"
        [[ "$before" == "$after" ]] && return 0
        sleep 2
    done
    local leaked
    leaked="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"
    fail "stale RUN_DIRs after session: ${leaked:-none visible}"
}

test_relative_command_resolves() {
    printf '#!/bin/sh\necho REL-OK\n' > local.sh
    chmod +x local.sh
    run_ai ./local.sh
    assert_status 0 "$status"
    assert_contains "$output" "REL-OK"
}

test_audit_log_is_valid_jsonl() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    AGENT_LOG_FILE="$PWD/audit.log" run_ai sh -c 'curl -sS --max-time 5 -o /dev/null https://example.com 2>/dev/null; echo done' >/dev/null
    cat >check_jsonl.py <<'PY'
import json, sys
n = 0
for line in open(sys.argv[1]):
    e = json.loads(line)
    assert set(e) >= {"ts", "decision", "method", "host", "port", "path"}, e
    n += 1
assert n >= 1, "no audit entries"
print("jsonl-ok")
PY
    set +e
    output="$(python3 check_jsonl.py "$PWD/audit.log" 2>&1)"
    status=$?
    set -e
    assert_status 0 "$status" "$output"
    assert_contains "$output" "jsonl-ok"
    grep -q '"decision": "DENY"' "$PWD/audit.log" || fail "preflight DENY must be logged"
}

test_secret_header_injection_uses_agent_secrets_file_override() {
    command -v python3 >/dev/null 2>&1 || skip_test "python3 is not installed"
    local dir pid port i cleanup
    dir="$(mktemp -d)"
    cat >"$dir/echo.py" <<'PY'
import http.server, json, socketserver, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps(dict(self.headers.items())).encode()
        self.send_response(200)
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
    python3 "$dir/echo.py" "$dir/port" >"$dir/echo.out" 2>&1 &
    pid=$!
    printf -v cleanup 'kill %q 2>/dev/null || true; rm -rf -- %q' "$pid" "$dir"
    trap "$cleanup" EXIT
    for i in $(seq 1 100); do
        [[ -s "$dir/port" ]] && break
        sleep 0.05
    done
    [[ -s "$dir/port" ]] || { fail "echo server did not start: $(cat "$dir/echo.out" 2>/dev/null)"; return 1; }
    port="$(cat "$dir/port")"
    printf '127.0.0.1|X-Api-Key|topsecret123\n' >"$dir/secrets.env"
    AGENT_ALLOW_HOSTS=127.0.0.1 AGENT_ALLOW_PORTS="*" AGENT_SECRETS_FILE="$dir/secrets.env" AGENT_LOG_FILE="$dir/audit.log" \
        run_ai sh -c "NO_PROXY= no_proxy= curl -x http://127.0.0.1:8888 -sS --max-time 5 http://127.0.0.1:$port/ && echo"
    assert_status 0 "$status"
    assert_contains "$output" '"X-Api-Key": "topsecret123"' \
        "AGENT_SECRETS_FILE header must be injected inside the sandbox"
    assert_contains "$(cat "$dir/audit.log")" '"decision": "ALLOW"'
    assert_not_contains "$(cat "$dir/audit.log")" "topsecret123" \
        "secret values must never reach the audit log"
}

test_read_only_git_holds_through_a_symlinked_working_directory() {
    # [ours] The sandbox chdirs to the canonical path, so .git is read-only
    # at the path the agent uses.
    mkdir real
    (cd real && make_repo)
    ln -s real link
    cd link
    in_sandbox 'touch .git/canary 2>/dev/null && echo WRITABLE || echo readonly'
    assert_contains "$output" "readonly" ".git must be read-only at the path the agent uses"
}

test_ports_default_deny_is_actionable() {
    # [ours] A denied port must say so and name AGENT_ALLOW_PORTS. Plain
    # HTTP: curl prints GET-denial bodies but swallows CONNECT-denial ones.
    AGENT_LOG_FILE="$PWD/audit.log" run_ai sh -c 'curl -sS --max-time 8 http://github.com:22/ 2>&1'
    assert_contains "$output" "not allowed" "denial must state the policy"
    assert_contains "$output" "AGENT_ALLOW_PORTS" "denial must name the fix"
    assert_contains "$(grep '"host": "github.com"' "$PWD/audit.log")" '"decision": "DENY"'
}

test_env_allowlist_holds_live() {
    # [ours] Curated vars cross, unknown ones do not, live.
    OPENAI_API_KEY=sk-live-test FROB_UNLISTED_XYZ=1 run_ai sh -c 'echo "key=${OPENAI_API_KEY:-absent} frob=${FROB_UNLISTED_XYZ:-absent}"'
    assert_contains "$output" "key=sk-live-test" "curated vars must cross"
    assert_contains "$output" "frob=absent" "unknown vars must not cross"
}

test_dropped_env_is_not_in_bwrap_proc_environ() {
    # [ours] --unsetenv scrubs the child, but bwrap's own /proc/1/environ must
    # not retain dropped host secrets either (regression: bwrap inherited them).
    FROB_DROPPED_SECRET_XYZ=topsecret run_ai sh -c 'tr "\0" "\n" < /proc/1/environ | grep -F "FROB_DROPPED_SECRET_XYZ=" || echo absent'
    assert_contains "$output" "absent" "dropped host var must not leak via bwrap /proc/1/environ"
    assert_not_contains "$output" "topsecret" "dropped secret value leaked via bwrap /proc/1/environ"
}

test_state_changes_are_reported_at_exit() {
    # [ours] Bound-state writes must be visible, not silent. The fake home
    # lives beside the project, not inside it: the wrapper creates its own
    # config dir under $HOME, and the inner guard requires it absent inside.
    mkdir -p proj fakehome/.config/opencode
    echo v1 >fakehome/.config/opencode/history.jsonl
    local fake_home="$PWD/fakehome"
    cd proj
    HOME="$fake_home" run_ai sh -c 'echo v2 >>"$HOME/.config/opencode/history.jsonl"; echo wrote; touch "$HOME/.config/opencode/newfile"; echo touched'
    assert_contains "$output" "wrote"
    assert_contains "$output" "state modified: $fake_home/.config/opencode/history.jsonl"
    assert_contains "$output" "state added: $fake_home/.config/opencode/newfile"
}

test_state_config_pin_holds_live() {
    # [ours] The ro pin must hold for real writes, not just dry output.
    # Fake home beside the project (see the state-report test).
    mkdir -p proj fakehome/.config/opencode
    echo '{}' >fakehome/.config/opencode/opencode.json
    local fake_home="$PWD/fakehome"
    cd proj
    HOME="$fake_home" run_ai sh -c 'echo X >>"$HOME/.config/opencode/opencode.json" 2>/dev/null && echo WRITABLE || echo readonly'
    assert_contains "$output" "readonly" "pinned config must stay read-only live"
}

test_no_state_report_when_state_not_bound() {
    # [ours] No bind, no snapshot/report noise.
    mkdir -p proj fakehome/.config/opencode
    echo v1 >fakehome/.config/opencode/history.jsonl
    local fake_home="$PWD/fakehome"
    cd proj
    HOME="$fake_home" run_ai --no-agent-state sh -c 'echo v2 >>"$HOME/.config/opencode/history.jsonl"; echo wrote'
    assert_contains "$output" "wrote"
    assert_not_contains "$output" "state modified:" "no report when state not bound"
    assert_not_contains "$output" "state added:" "no report when state not bound"
}
