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
