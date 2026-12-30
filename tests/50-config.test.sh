# Configuration surface: environment variables only. There are no config
# files, drop-in directories, or agent registries to layer or precedence-test.
# Skipped from upstream 50-config: everything file-based (user/global layers,
# drop-in ordering, registry overrides, agent-function contracts).

requires none

test_clean_env_uses_defaults() {
    # The runner scrubs AGENT_* itself; the dry header must show the defaults.
    dry_run bash
    assert_contains "$output" "AGENT_NET=1"
    assert_contains "$output" "ALLOW_HOSTS=github.com,registry.npmjs.org,opencode.ai,googleapis.com,api.meta.ai,raw.githubusercontent.com"
}

test_git_and_runtime_injection_vars_are_scrubbed() {
    dry_run bash
    for v in GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_SSH_COMMAND GIT_ASKPASS SSH_ASKPASS GIT_PROXY_COMMAND GIT_EXTERNAL_DIFF GIT_EDITOR GIT_PAGER NODE_OPTIONS NODE_PATH PYTHONSTARTUP PYTHONPATH PYTHONHOME PERL5OPT RUBYOPT BROWSER; do
        assert_contains "$output" "--unsetenv $v" "must scrub $v"
    done
    for v in HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY http_proxy https_proxy no_proxy all_proxy FTP_PROXY ftp_proxy; do
        assert_contains "$output" "--unsetenv $v" "must scrub proxy var $v"
    done
}

test_dynamic_git_config_env_vars_are_scrubbed() {
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/tmp/evil dry_run bash
    assert_contains "$output" "--unsetenv GIT_CONFIG_COUNT"
    assert_contains "$output" "--unsetenv GIT_CONFIG_KEY_0"
    assert_contains "$output" "--unsetenv GIT_CONFIG_VALUE_0"
}

test_allowlisted_env_passes_through() {
    OPENAI_API_KEY=sk-test FROB_UNLISTED_XYZ=1 dry_run bash
    assert_not_contains "$output" "--unsetenv OPENAI_API_KEY" "curated keys must pass"
    assert_contains "$output" "--unsetenv FROB_UNLISTED_XYZ" "unknown vars must drop"
}

test_extra_env_passes_through() {
    AGENT_EXTRA_ENV="FROB_EXTRA_XYZ" FROB_EXTRA_XYZ=1 FROB_UNLISTED_XYZ=1 dry_run bash
    assert_not_contains "$output" "--unsetenv FROB_EXTRA_XYZ" "EXTRA names must pass"
    assert_contains "$output" "--unsetenv FROB_UNLISTED_XYZ" "others still drop"
}

test_invalid_extra_env_name_warns() {
    AGENT_EXTRA_ENV="HAS-DASH" dry_run bash
    assert_contains "$output" "ignoring invalid AGENT_EXTRA_ENV name: HAS-DASH"
}

test_dropped_env_names_are_logged() {
    FROB_UNLISTED_XYZ=1 dry_run bash
    assert_contains "$output" "env dropped" "drops must be visible"
    assert_contains "$output" "FROB_UNLISTED_XYZ" "dropped name must be named"
    assert_contains "$output" "AGENT_EXTRA_ENV" "log must name the fix"
}

test_password_vars_never_pass_even_via_extra() {
    AGENT_EXTRA_ENV="OPENCODE_PASSWORD" OPENCODE_PASSWORD=hunter2 dry_run bash
    assert_contains "$output" "--unsetenv OPENCODE_PASSWORD" "passwords never pass"
}

test_dangerous_extra_env_names_are_refused() {
    local _n
    AGENT_EXTRA_ENV="LD_PRELOAD,HOSTALIASES,GLIBC_TUNABLES,MALLOC_CHECK_,MALLOC_TRACE,NLSPATH,TZDIR,RES_OPTIONS" \
        LD_PRELOAD=/tmp/evil.so HOSTALIASES=/tmp/evil GLIBC_TUNABLES=x MALLOC_CHECK_=3 \
        MALLOC_TRACE=/tmp/trace NLSPATH=/tmp/nls TZDIR=/tmp/tz RES_OPTIONS=debug \
        dry_run bash
    for _n in LD_PRELOAD HOSTALIASES GLIBC_TUNABLES MALLOC_CHECK_ MALLOC_TRACE NLSPATH TZDIR RES_OPTIONS; do
        assert_contains "$output" "ignoring dangerous AGENT_EXTRA_ENV name: $_n"
        assert_contains "$output" "--unsetenv $_n" "refused names must not cross"
    done
}
