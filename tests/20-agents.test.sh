# Per-agent filesystem surface. Unlike upstream there is no agent registry:
# every agent shares one mount set and unknown commands pass straight through
# to exec. Skipped from upstream 20-agents: --list/aliases/unknown-agent
# (no registry by design) and claude/grok specifics (unsupported agents).

requires none

test_shared_state_mounts_follow_existing_dirs() {
    # [ours] Binds are emitted only for state dirs that exist on the host, so
    # assert each side of the conditional instead of a fixed list.
    dry_run bash
    local d
    for d in ".config/opencode" ".local/share/opencode" ".config/muse" ".local/share/muse" ".config/antigravity" ".local/share/antigravity" ".gemini/antigravity-cli" ".gemini/config" ".cache/antigravity"; do
        if [[ -d "$HOME/$d" ]]; then
            assert_contains "$output" "--bind $HOME/$d $HOME/$d" "missing state bind: $d"
        else
            assert_not_contains "$output" "$HOME/$d" "must not bind missing dir: $d"
        fi
    done
}

test_opencode_state_is_minimal() {
    # [ours] Deliberate minimalism where upstream binds four dirs: only config
    # and data cross; cache and (v1) service registration stay behind.
    dry_run bash
    assert_not_contains "$output" ".cache/opencode" "cache must stay behind"
    assert_not_contains "$output" ".local/state/opencode" "service registration must stay behind"
}

test_agy_tightened_subdirs() {
    # Only the agy state crosses, never all of ~/.gemini (which also holds
    # binaries, history, and Google account state).
    dry_run bash
    local d
    for d in ".gemini/antigravity-cli" ".gemini/config" ".cache/antigravity"; do
        if [[ -d "$HOME/$d" ]]; then
            assert_contains "$output" "--bind $HOME/$d $HOME/$d" "missing agy bind: $d"
        else
            assert_not_contains "$output" "$HOME/$d" "must not bind missing dir: $d"
        fi
    done
    assert_contains "$output" "--setenv AGY_CLI_FORCE_FILE_TOKEN_STORAGE 1" \
        "token storage must not depend on the host keyring"
    assert_not_contains "$output" "--bind $HOME/.gemini " "must not bind all of ~/.gemini"
}

test_agents_do_not_bind_the_whole_home() {
    dry_run bash
    assert_not_contains "$output" "--bind $HOME $HOME" "must not bind all of HOME"
    assert_not_contains "$output" "--bind-try $HOME $HOME" "must not bind all of HOME"
}

test_default_hides_ssh_and_gnupg() {
    dry_run bash
    assert_not_contains "$output" "$HOME/.ssh" "must not see ~/.ssh by default"
    assert_not_contains "$output" "$HOME/.gnupg" "must not see ~/.gnupg"
}

test_ssh_opt_in_binds_read_only() {
    # [ours] The documented escape hatch for SSH, off unless requested.
    [[ -d "$HOME/.ssh" ]] || skip_test "no ~/.ssh on this host"
    AGENT_SSH=1 dry_run bash
    assert_contains "$output" "--ro-bind $HOME/.ssh $HOME/.ssh" "opt-in must be read-only"
}

test_every_agent_sets_a_command_to_run() {
    dry_run bash
    assert_contains "$output" " -- " "must produce a command"
}
