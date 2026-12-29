# Allowlist composition: defaults, overrides, and extras as the dry-run
# header reports them. Live enforcement is covered in 60-confinement and
# 65-net-live. Skipped from upstream 35-net: the whole pasta/nft/host-port
# model, DNS forwarding, catch-all ordering, and entry validation (a
# different mechanism; weird entries here can only fail closed as opaque
# strings, never become injected rules).

requires none

test_host_is_never_the_default() {
    dry_run bash
    assert_not_contains "$output" "--share-net" "network must never be shared"
}

test_default_allowlist_is_exact() {
    # Locks the default; changing it means updating this test on purpose.
    dry_run bash
    assert_contains "$output" "ALLOW_HOSTS=github.com,registry.npmjs.org,opencode.ai,googleapis.com,api.meta.ai,raw.githubusercontent.com"
}

test_extra_hosts_append() {
    AGENT_EXTRA_HOSTS="10.9.0.1" dry_run bash
    assert_contains "$output" "ALLOW_HOSTS=github.com,registry.npmjs.org,opencode.ai,googleapis.com,api.meta.ai,raw.githubusercontent.com,10.9.0.1"
}

test_empty_extra_adds_no_comma() {
    AGENT_EXTRA_HOSTS="" dry_run bash
    assert_contains "$output" "ALLOW_HOSTS=github.com,registry.npmjs.org,opencode.ai,googleapis.com,api.meta.ai,raw.githubusercontent.com"
}

test_override_replaces_and_ignores_extras() {
    AGENT_ALLOW_HOSTS="a.test" AGENT_EXTRA_HOSTS="b.test" dry_run bash
    assert_contains "$output" "ALLOW_HOSTS=a.test"
}

test_star_via_extra() {
    AGENT_EXTRA_HOSTS="*" dry_run bash
    assert_contains "$output" "raw.githubusercontent.com,*"
}
