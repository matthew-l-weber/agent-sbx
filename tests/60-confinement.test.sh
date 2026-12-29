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

test_usrmerge_paths_resolve() {
    in_sandbox 'test -x /bin/sh && echo resolved'
    assert_contains "$output" "resolved" "/bin/sh must resolve inside"
}

test_only_loopback_by_default() {
    in_sandbox 'grep -c : /proc/net/dev'
    local ifaces="${output//[!0-9]/}"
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

test_git_rw_makes_the_git_dir_writable_inside() {
    make_repo
    LAST_CMD='touch .git/canary 2>/dev/null && echo writable || echo READONLY'
    inside --git-rw
    assert_contains "$output" "writable" "--git-rw must restore write access"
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
