# The sandbox itself: the mount and namespace invariants every invocation must
# produce, regardless of agent or options. Ported from ai-bwrap 10-core; tests
# marked [ours] assert this wrapper's contract where it deliberately differs.
#
# Skipped from upstream: the resolver-dir tests (no shared-network mode
# exists to need them). The live halves of the skeleton assertions are in
# 60-confinement.

requires none

# --------------------------------------------------------------------------- #
# Namespaces
# --------------------------------------------------------------------------- #

test_namespaces_we_unshare() {
    # [ours] Explicit contract: pid+net namespaces and no controlling terminal.
    dry_run bash
    assert_contains "$output" "--unshare-pid" "pid namespace must be unshared"
    assert_contains "$output" "--unshare-net" "net namespace must be unshared"
    assert_contains "$output" "--new-session" "must detach from the terminal (TIOCSTI)"
}

test_all_namespaces_are_unshared() {
    # Full isolation on top of the explicit set above.
    dry_run bash
    assert_contains "$output" "--unshare-all" "every namespace must be unshared"
}

test_sandbox_dies_with_the_wrapper() {
    dry_run bash
    assert_contains "$output" "--die-with-parent" "sandbox must not outlive us"
}

# --------------------------------------------------------------------------- #
# Filesystem skeleton
# --------------------------------------------------------------------------- #

test_tmp_and_run_are_private_tmpfs() {
    dry_run bash
    assert_contains "$output" "--tmpfs /tmp" "/tmp must be private"
    assert_contains "$output" "--tmpfs /run" "/run must be private"
}

test_proc_and_dev_are_explicit() {
    dry_run bash
    assert_contains "$output" "--proc /proc" "proc must be an explicit mount"
    assert_contains "$output" "--dev /dev" "dev must be an explicit mount"
}

test_usrmerge_symlinks_are_explicit() {
    dry_run bash
    assert_contains "$output" "--symlink usr/bin /bin" "usr-merge links must be explicit"
    assert_contains "$output" "--symlink usr/lib /lib" "usr-merge links must be explicit"
    assert_contains "$output" "--symlink usr/lib64 /lib64" "usr-merge links must be explicit"
}

test_system_directories_are_read_only() {
    dry_run bash
    assert_contains "$output" "--ro-bind /usr /usr" "/usr must be read-only"
    assert_contains "$output" "--ro-bind /etc /etc" "/etc must be read-only"
    assert_not_contains "$output" "--bind /usr /usr" "/usr must never be writable"
    assert_not_contains "$output" "--bind /etc /etc" "/etc must never be writable"
}

test_home_is_a_private_tmpfs_not_the_real_one() {
    dry_run bash
    assert_contains "$output" "--tmpfs $HOME" "HOME must be a fresh tmpfs"
    assert_not_contains "$output" "--bind $HOME $HOME" "real HOME must never be bound wholesale"
    assert_not_contains "$output" "--ro-bind $HOME $HOME" "real HOME must never be bound wholesale"
}

test_home_is_set_in_the_environment() {
    dry_run bash
    assert_contains "$output" "--setenv HOME $HOME" "HOME must be set"
}

# --------------------------------------------------------------------------- #
# Working directory
# --------------------------------------------------------------------------- #

test_working_directory_is_bound_read_write() {
    dry_run bash
    assert_contains "$output" "--bind $PWD $PWD" "working dir must be a rw bind"
}

test_sandbox_starts_in_the_working_directory() {
    dry_run bash
    assert_contains "$output" "--chdir $PWD" "must chdir into the working dir"
}

test_working_directory_bind_comes_after_the_read_only_ones() {
    dry_run bash
    local before="${output%%--bind $PWD $PWD*}"
    assert_contains "$before" "--ro-bind /usr /usr" \
        "system binds must be applied before the working dir"
}

test_subdirectory_is_the_working_directory_not_the_repo_root() {
    mkdir -p nested/deeper
    cd nested/deeper
    dry_run bash
    assert_contains "$output" "--chdir $PWD" "must use the actual cwd"
    assert_contains "$output" "--bind $PWD $PWD" "must bind the actual cwd"
}

# --------------------------------------------------------------------------- #
# Network
# --------------------------------------------------------------------------- #

test_network_is_never_shared() {
    # [ours] Inverted from upstream: deny-by-default, no --share-net in any mode.
    dry_run bash
    assert_not_contains "$output" "--share-net" "network must never be shared"
    assert_contains "$output" "--unshare-net" "net namespace must stay unshared"
}

test_offline_mode_is_visible_in_dry_run() {
    AGENT_NET=0 dry_run bash
    assert_contains "$output" "AGENT_NET=0" "mode must be inspectable"
}

# --------------------------------------------------------------------------- #
# Command construction
# --------------------------------------------------------------------------- #

test_agent_command_is_separated_by_a_double_dash() {
    dry_run bash
    assert_contains "$output" " -- " "command must be separated from bwrap args"
}

test_dry_run_does_not_execute_anything() {
    run_ai --dry-run bash -c "touch canary"
    assert_status 0 "$status" "dry-run should exit cleanly"
    [[ ! -e canary ]] || fail "--dry-run must not run the agent"
}

test_tooling_pins_apply_only_in_launcher_repo() {
    # [ours] The supply-chain pins must not make README/tests read-only in
    # ordinary projects that merely share the filenames, even with the flag.
    mkdir -p tests
    printf '# readme\n' > README.md
    dry_run --pin-tooling bash
    assert_not_contains "$output" "--ro-bind $PWD/README.md" "foreign README must stay writable"
    assert_not_contains "$output" "--ro-bind $PWD/tests" "foreign tests dir must stay writable"
}

test_tooling_pins_default_off_in_launcher_repo() {
    # [ours] Pinning is opt-in: the launcher repo stays writable without it.
    touch agent-sbx
    mkdir -p tests
    printf '# readme\n' > README.md
    dry_run bash
    assert_not_contains "$output" "--ro-bind $PWD/agent-sbx" "launcher must stay writable by default"
    assert_not_contains "$output" "--ro-bind $PWD/README.md" "README must stay writable by default"
    assert_not_contains "$output" "--ro-bind $PWD/tests" "tests must stay writable by default"
}
