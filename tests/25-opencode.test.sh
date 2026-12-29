# OpenCode wiring: server-password hygiene and service-registration hiding.
# The version matrix itself lives in 22-opencode-gate (unit level, no bwrap).
# Needs bwrap + an installed opencode only for the live version check.
# Skipped from upstream 25-opencode: the refuse-model tests (we adapt per
# version instead of refusing), throwaway-sandbox checks (version runs
# in-session by design), and OPENCODE2_BIN/oc2 (no such names here).

requires none

test_password_vars_unset_before_the_separator() {
    # Placement matters, not just presence: appended after `--` these would
    # become the agent's own arguments instead of bwrap options.
    dry_run opencode
    assert_contains "$output" "--unsetenv OPENCODE_PASSWORD -- /bin/bash" \
        "server-password unsets must precede the command separator"
}

test_password_vars_are_never_set() {
    OPENCODE_PASSWORD=host-secret OPENCODE_SERVER_PASSWORD=host-secret dry_run opencode
    assert_contains "$output" "--unsetenv OPENCODE_SERVER_PASSWORD"
    assert_not_contains "$output" "--setenv OPENCODE_PASSWORD"
}

test_unsetenv_only_for_opencode() {
    dry_run bash
    assert_not_contains "$output" "OPENCODE_SERVER_PASSWORD"
}

test_service_registration_hidden_by_construction() {
    # No bind, no mask needed: $HOME is tmpfs and .local/state never crosses.
    dry_run opencode
    assert_not_contains "$output" ".local/state/opencode"
}

test_version_works_live() {
    bwrap_works || skip_test "needs a working bwrap"
    needs_agent opencode
    run_ai opencode --version
    assert_status 0 "$status"
    assert_contains "$output" "opencode"
}
