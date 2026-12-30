# The opencode --standalone gate: version matrix. The gate is extracted from
# agent-sbx by its markers and run against stub commands, so versions we do
# not have installed (v1) are covered without a sandbox. Version formats
# mirror ai-bwrap's 25-opencode coverage.

requires none

# Run the gate against a stubbed opencode; prints "st=<status> out=[...]".
run_case() { # STUB_VERSION STUB_HAS_BIN ARGS...
    local stub_version="$1" stub_has_bin="$2"
    shift 2
    local gate
    gate="$(awk "/OPENCODE-GATE-BEGIN/{flag=1;next}/OPENCODE-GATE-END/{flag=0}flag" "$AGENT_SBX")"
    [[ -n "$gate" ]] || { printf 'st=99 out=[gate markers not found]'; return 0; }
    ( STUB_VERSION="$stub_version"
      STUB_HAS_BIN="$stub_has_bin"
      command() { if [[ "${2:-}" == opencode ]]; then return "$STUB_HAS_BIN"; fi; builtin command "$@"; }
      opencode() { printf '%s\n' "$STUB_VERSION"; }
      local case_out case_st
      case_out="$( (eval "$gate"; echo "GATE-ARGV:$@") 2>&1 )"
      case_st=$?
      printf 'st=%s out=[%s]\n' "$case_st" "$case_out" )
}

test_v2_injects_standalone() {
    local r
    r=$(run_case "opencode v2.5.1" 0 opencode --auto)
    assert_contains "$r" "GATE-ARGV:opencode --standalone --auto"
}

test_explicit_path_off_path_gets_standalone() {
    local bin="$PWD/fakebin/opencode"
    mkdir -p "$PWD/fakebin"
    printf '#!/bin/sh\necho "opencode v2.5.1"\n' > "$bin"
    chmod +x "$bin"
    local r
    r=$(run_case "ignored" 1 "$bin" --auto)
    assert_contains "$r" "GATE-ARGV:$bin --standalone --auto"
}

test_explicit_path_missing_is_refused() {
    local r
    r=$(run_case "ignored" 0 "/nonexistent-dir/opencode" --auto)
    assert_contains "$r" "st=1"
    assert_contains "$r" "is not executable"
    assert_not_contains "$r" "GATE-ARGV" "refused launch must not proceed"
}

test_v1_is_untouched() {
    local r
    r=$(run_case "opencode v1.9.0" 0 opencode)
    assert_contains "$r" "GATE-ARGV:opencode"
    assert_not_contains "$r" "--standalone" "v1 runs tools in-process; no flag needed"
}

test_unreadable_version_warns_and_assumes_v2() {
    local r
    r=$(run_case "something unexpected" 0 opencode run)
    assert_contains "$r" "assuming v2"
    assert_contains "$r" "GATE-ARGV:opencode --standalone run"
}

test_user_standalone_is_kept() {
    local r
    r=$(run_case "opencode v2.5.1" 0 opencode --standalone run)
    assert_contains "$r" "GATE-ARGV:opencode --standalone run"
}

test_server_warns_but_passes_through() {
    local r
    r=$(run_case "opencode v2.5.1" 0 opencode --server http://x run)
    assert_contains "$r" "wherever that server runs"
    assert_contains "$r" "GATE-ARGV:opencode --server http://x run"
}

test_server_equals_form_warns_and_passes_through() {
    local r
    r=$(run_case "opencode v2.5.1" 0 opencode --server=http://x run)
    assert_contains "$r" "wherever that server runs"
    assert_contains "$r" "GATE-ARGV:opencode --server=http://x run"
}

test_version_flag_skips_the_probe() {
    local r
    r=$(run_case "garbage-no-version-here" 0 opencode --version)
    assert_contains "$r" "GATE-ARGV:opencode --version"
    assert_not_contains "$r" "assuming" "a version query must not probe a version"
}

test_missing_binary_dies_loudly() {
    local r
    r=$(run_case "opencode v2.5.1" 1 opencode)
    assert_contains "$r" "st=1"
    assert_contains "$r" "not found"
}

test_other_agents_untouched() {
    local r
    r=$(run_case "opencode v2.5.1" 0 muse --help)
    assert_contains "$r" "GATE-ARGV:muse --help"
}

test_absolute_path_preserves_argv0() {
    local bin="$PWD/absbin/opencode"
    mkdir -p "$PWD/absbin"
    printf '#!/bin/sh\necho "opencode v2.5.1"\n' > "$bin"
    chmod +x "$bin"
    local r
    r=$(run_case "ignored" 0 "$bin" run)
    assert_contains "$r" "GATE-ARGV:$bin --standalone run"
}

test_version_formats() {
    local v r
    for v in "2.0.29" "v2.1.0" "opencode 2.2.6" "opencode-cli/2.0.30 linux-x64"; do
        r=$(run_case "$v" 0 opencode run)
        assert_contains "$r" "GATE-ARGV:opencode --standalone run" "version string '$v'"
    done
    for v in "1.18.29" "opencode 1.9.0"; do
        r=$(run_case "$v" 0 opencode run)
        assert_not_contains "$r" "--standalone" "version string '$v'"
    done
}

test_serve_forms_get_standalone() {
    # serve runs as our child inside the sandbox, so its tools stay
    # contained; --standalone keeps them in-process there too. (Mirrors the
    # server/service/client kinds check-sandboxed.py distinguishes.)
    local args r
    for args in "serve" "serve --stdio" "serve --service" "serve --port 8080"; do
        r=$(run_case "opencode v2.5.1" 0 opencode $args)
        assert_contains "$r" "GATE-ARGV:opencode --standalone $args" "serve form '$args'"
    done
}
