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

test_host_proxy_vars_are_scrubbed() {
    dry_run bash
    for v in HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY http_proxy https_proxy no_proxy all_proxy; do
        assert_contains "$output" "--unsetenv $v" "host proxy $v must be scrubbed at bwrap level"
    done
}

test_sandbox_sets_proxy_vars_including_lowercase() {
    dry_run bash
    assert_contains "$output" 'export NO_PROXY="localhost,127.0.0.1,::1"'
    assert_contains "$output" 'export http_proxy="$HTTP_PROXY"'
    assert_contains "$output" 'export https_proxy="$HTTPS_PROXY"'
    assert_contains "$output" 'export no_proxy="$NO_PROXY"'
    assert_contains "$output" 'export ALL_PROXY="$HTTP_PROXY"'
    assert_contains "$output" 'export all_proxy="$HTTP_PROXY"'
}

test_default_ports_are_web_only() {
    dry_run bash
    assert_contains "$output" "ALLOW_PORTS=80,443"
    AGENT_ALLOW_PORTS="22,443" dry_run bash
    assert_contains "$output" "ALLOW_PORTS=22,443"
    AGENT_ALLOW_PORTS="080" dry_run bash
    assert_contains "$output" "ALLOW_PORTS=080" "leading zeros are decimal, like the proxy"
    AGENT_ALLOW_PORTS="80, 443" dry_run bash
    assert_contains "$output" "ALLOW_PORTS=80, 443" "surrounding spaces are tolerated, like the proxy"
}

test_invalid_allow_ports_fails_fast() {
    local bad
    for bad in abc 0 99999 80,* ' '; do
        AGENT_ALLOW_PORTS="$bad" dry_run bash
        assert_status 1 "$status" "ALLOW_PORTS=$bad must be refused"
        assert_contains "$output" "invalid AGENT_ALLOW_PORTS value" "must name the bad value"
    done
}
