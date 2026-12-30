# Option parsing, help output, and the error paths.
# Skipped from upstream 30-options: --bind/--ro-bind/--dev-bind/--env and
# --branch/--overlay (no such surface here; candidates, not promises).

requires none

test_help_flag_exists() {
    run_ai --help
    assert_status 0 "$status" "--help must exit 0"
    assert_contains "$output" "Options:" "--help must list options"
    run_ai -h
    assert_status 0 "$status" "-h must exit 0"
}

test_no_arguments_prints_usage_and_fails() {
    run_ai
    assert_status 1 "$status" "no args must exit 1"
    assert_contains "$output" "Usage" "no args must print usage"
}

test_help_lists_environment_surface() {
    run_ai --help
    assert_status 0 "$status"
    assert_contains "$output" "AGENT_SECRETS_FILE" "help must document the secrets override"
    assert_contains "$output" "SSH_AUTH_SOCK" "help must document agent forwarding"
}

test_refuses_home_and_root_as_workspace() {
    HOME="$PWD" dry_run bash
    assert_status 1 "$status" "cwd == HOME must be refused"
    assert_contains "$output" "Refusing"
    assert_contains "$output" 'above $HOME' "refusal must name the real rule"
    cd /
    dry_run bash
    assert_status 1 "$status" "workspace / must be refused"
    assert_contains "$output" "Refusing"
}

test_refuses_home_nested_inside_workspace() {
    # [ours] project bind is mounted after HOME tmpfs/state/protect mounts;
    # a HOME inside the project would be overmounted and lose protections.
    local proj="$PWD/proj" home="$PWD/proj/home"
    mkdir -p "$home"
    cd "$proj"
    HOME="$home" dry_run bash
    assert_status 1 "$status" "HOME inside project must be refused"
    assert_contains "$output" "Refusing"
}

test_documented_flags_are_accepted() {
    run_ai --dry-run bash
    assert_status 0 "$status" "--dry-run is documented but not accepted"
    run_ai --dry-run --no-agent-state bash
    assert_status 0 "$status" "--no-agent-state is documented but not accepted"
    run_ai --dry-run --git-rw bash
    assert_status 0 "$status" "--git-rw is documented but not accepted"
    run_ai --dry-run --no-git bash
    assert_status 0 "$status" "--no-git is documented but not accepted"
    run_ai --dry-run --pin-tooling bash
    assert_status 0 "$status" "--pin-tooling is documented but not accepted"
}

test_unrecognised_flags_are_passed_to_the_agent() {
    # Documented behaviour: anything the wrapper does not know is the agent's.
    dry_run bash --not-a-wrapper-flag
    assert_contains "$output" "--not-a-wrapper-flag" "unknown flags must pass through"
}

test_args_after_double_dash_reach_the_agent_verbatim() {
    dry_run bash -- --some-agent-flag
    assert_contains "$output" "-- --some-agent-flag" "tail must pass through verbatim"
}

test_double_dash_terminates_leading_parse() {
    # After --, even a real wrapper flag is just an agent argument: state
    # binds stay (the flag was not consumed) and usage must not trigger.
    dry_run -- --no-agent-state
    assert_status 0 "$status"
    assert_contains "$output" "_ --no-agent-state" "-- must stop wrapper parsing"
}
