# Git metadata handling: .git is read-only by default so an agent can edit
# tracked files but cannot rewrite history, with --git-rw as the escape
# hatch. Ported from ai-bwrap 40-git; the symlinked-workdir case asserts
# canonical paths because this wrapper chdirs there.

requires none

test_git_dir_is_read_only_by_default() {
    make_repo
    dry_run bash
    assert_contains "$output" "--ro-bind $PWD/.git $PWD/.git" ".git must be ro by default"
}

test_git_rw_removes_the_read_only_bind() {
    make_repo
    dry_run --git-rw bash
    # Trailing space: the hooks protection legitimately binds $PWD/.git/hooks.
    assert_not_contains "$output" "--ro-bind $PWD/.git " "--git-rw must not ro-bind .git"
}

test_non_git_directory_gets_no_git_bind() {
    dry_run bash
    # Match the bind specifically: the hooks protection legitimately names
    # .git/hooks, so a bare ".git" substring test would always trip.
    assert_not_contains "$output" "--ro-bind $PWD/.git" "no git bind outside a repo"
}

test_subdirectory_resolves_to_the_repository_git_dir() {
    make_repo
    mkdir -p sub/deeper
    cd sub/deeper
    dry_run bash
    # $PWD here is the subdirectory; the git dir still belongs to the root.
    assert_contains "$output" "--ro-bind ${PWD%/sub/deeper}/.git" \
        "subdir must bind the repository's .git, not \$PWD/.git"
}

test_linked_worktree_resolves_the_common_git_dir() {
    # Repo and worktree both live inside this test's own temp dir; putting the
    # worktree at ../wt would share one path across every test run.
    mkdir repo wt-parent
    cd repo
    make_repo
    local main="$PWD"
    git worktree add -q ../wt-parent/wt -b wt
    cd ../wt-parent/wt
    dry_run bash
    # In a linked worktree .git is a file pointing into the main repo, so the
    # bind must name the common dir, absolutely.
    assert_contains "$output" "--ro-bind $main/.git $main/.git" \
        "worktree must bind the main repo's git dir"
}

# Regression: `rev-parse --path-format=absolute` needs git 2.31+. Older git
# does not reject the unknown flag, it echoes it back and exits 0, so the bind
# source silently became the flag itself and bwrap could not start in any repo.
test_no_unparsed_git_flag_leaks_into_the_bind() {
    make_repo
    dry_run bash
    assert_not_contains "$output" "path-format" \
        "a git flag must never appear as a bind path"
    assert_not_contains "$output" "--ro-bind .git" \
        "the git bind must be absolute, not relative"
}

test_linked_worktree_git_file_is_read_only() {
    # A worktree's .git is a file naming its git dir; rewritten, it would
    # point git on the host at a git dir of the agent's choosing.
    mkdir repo wt-parent
    cd repo
    make_repo
    git worktree add -q ../wt-parent/wt -b wt
    cd ../wt-parent/wt
    dry_run bash
    assert_contains "$output" "--ro-bind $PWD/.git $PWD/.git" \
        "the worktree's .git file must be read-only"
}

test_git_hooks_and_opencode_configs_are_protected() {
    make_repo
    printf '{}\n' > opencode.json
    printf '{}\n' > opencode.jsonc
    dry_run bash
    assert_contains "$output" "--ro-bind $PWD/.git/hooks $PWD/.git/hooks" \
        "hooks must be pinned read-only"
    assert_contains "$output" "--ro-bind $PWD/.git/config $PWD/.git/config" \
        "git config must be pinned read-only"
    assert_contains "$output" "--ro-bind $PWD/opencode.json $PWD/opencode.json" \
        "opencode.json must be pinned read-only"
    assert_contains "$output" "--ro-bind $PWD/opencode.jsonc $PWD/opencode.jsonc" \
        "opencode.jsonc must be pinned read-only"
    dry_run --git-rw bash
    assert_contains "$output" "--ro-bind $PWD/.git/hooks $PWD/.git/hooks" \
        "hooks must stay read-only under --git-rw"
    assert_contains "$output" "--ro-bind $PWD/.git/config $PWD/.git/config" \
        "git config must stay read-only under --git-rw"
    assert_contains "$output" "--ro-bind $PWD/opencode.json $PWD/opencode.json" \
        "opencode.json must stay read-only under --git-rw"
    assert_contains "$output" "--ro-bind $PWD/opencode.jsonc $PWD/opencode.jsonc" \
        "opencode.jsonc must stay read-only under --git-rw"
}

test_subdirectory_enables_cross_mount_git_discovery() {
    make_repo
    local root="$(pwd -P)"
    mkdir -p sub
    cd sub
    dry_run bash
    assert_contains "$output" "--ro-bind $root/.git $root/.git"
    assert_contains "$output" "--setenv GIT_DISCOVERY_ACROSS_FILESYSTEM 1" \
        "subdir must let git cross the bind mount boundary"
    dry_run --git-rw bash
    assert_contains "$output" "--bind $root/.git $root/.git" \
        "--git-rw from a subdir must mount the repo git dir writable"
    assert_contains "$output" "--ro-bind $root/.git/hooks $root/.git/hooks" \
        "nested hooks must stay read-only under --git-rw"
    assert_not_contains "$output" "--ro-bind $root/.git $root/.git " \
        "--git-rw must not ro-bind the whole git dir"
}

test_linked_worktree_git_metadata_is_mounted_from_subdirs() {
    mkdir repo wt-parent
    cd repo
    make_repo
    local main="$(pwd -P)"
    git worktree add -q ../wt-parent/wt -b wt
    cd ../wt-parent/wt
    local wt="$(pwd -P)"
    mkdir -p sub
    cd sub
    dry_run bash
    assert_contains "$output" "--ro-bind $main/.git $main/.git"
    assert_contains "$output" "--ro-bind $wt/.git $wt/.git" \
        "worktree .git file must be mounted read-only from a subdir"
    assert_contains "$output" "--setenv GIT_DISCOVERY_ACROSS_FILESYSTEM 1"
    dry_run --git-rw bash
    assert_contains "$output" "--bind $main/.git $main/.git" \
        "--git-rw must bind the common git dir writable"
    assert_contains "$output" "--ro-bind $wt/.git $wt/.git" \
        "worktree .git pointer must stay read-only even under --git-rw"
    assert_contains "$output" "--ro-bind $main/.git/hooks $main/.git/hooks" \
        "common-dir hooks must stay read-only under --git-rw"
}

test_linked_worktree_root_works_with_git_rw() {
    mkdir repo wt-parent
    cd repo
    make_repo
    local main="$(pwd -P)"
    git worktree add -q ../wt-parent/wt -b wt
    cd ../wt-parent/wt
    dry_run --git-rw bash
    assert_contains "$output" "--bind $main/.git $main/.git" \
        "--git-rw must still expose the common git dir in a linked worktree"
    assert_contains "$output" "--ro-bind $PWD/.git $PWD/.git" \
        "worktree .git file must stay read-only"
}

test_symlinked_working_directory_binds_git_canonically() {
    # [ours] Unlike upstream this wrapper chdirs to the canonical path, so
    # the bind lands there too -- which is the path the agent actually uses.
    mkdir real
    (cd real && make_repo)
    ln -s real link
    local real="$PWD/real"
    cd link
    dry_run bash
    assert_contains "$output" "--ro-bind $real/.git $real/.git" \
        "the read-only bind must land where the agent works"
}

test_git_path_abs_canonicalizes_absolute_symlinks() {
    # [ours] Unit-pins git_path_abs via extraction (like the opencode
    # gate): absolute inputs must resolve symlinks. All current callers
    # pass git's already-canonical output, so this is unreachable
    # black-box today; it guards the function contract for callers that
    # may one day pass raw pointer text.
    mkdir real
    ln -s "$PWD/real" rt
    local fn out
    fn="$(awk "/GITPATH-BEGIN/{flag=1;next}/GITPATH-END/{flag=0}flag" "$AGENT_SBX")"
    [[ -n "$fn" ]] || { fail "git_path_abs markers not found"; return 1; }
    eval "$fn"
    out="$(git_path_abs "$PWD/rt")"
    assert_contains "$out" "$PWD/real" "absolute symlinked path must canonicalize"
}

test_forged_worktree_pointer_is_refused() {
    # [ours] A .git file pointing at a git dir that never registered this
    # worktree could otherwise mount (and rewrite) arbitrary metadata.
    mkdir victim && (cd victim && make_repo)
    mkdir forge
    echo "gitdir: $PWD/victim/.git" >forge/.git
    cd forge
    dry_run bash
    assert_status 1 "$status" "forged pointer must be refused"
    assert_contains "$output" "refusing: " "refusal must say why"
    assert_contains "$output" "--no-git" "refusal must name the bypass"
    assert_not_contains "$output" "--bind $PWD/victim/.git" "forged metadata must not be mounted"
    assert_not_contains "$output" "--ro-bind $PWD/victim/.git" "forged metadata must not be mounted"
}

test_no_git_mounts_no_metadata() {
    # [ours] Escape hatch for forged pointers and repos that should stay
    # invisible to the agent.
    make_repo
    dry_run --no-git bash
    assert_status 0 "$status"
    assert_not_contains "$output" "--ro-bind $PWD/.git" "no metadata must mount"
    assert_not_contains "$output" "--bind $PWD/.git " "no metadata must mount"
    assert_contains "$output" "git mounts disabled (--no-git)"
}

test_git_mount_mode_is_announced() {
    # [ours] Silent remounts are how metadata quietly becomes writable.
    make_repo
    dry_run bash
    assert_contains "$output" "agent-sbx: git metadata read-only: $PWD/.git"
    dry_run --git-rw bash
    assert_contains "$output" "agent-sbx: git metadata writable (--git-rw): $PWD/.git"
}

test_poisoned_git_env_does_not_redirect_discovery() {
    # [ours] Resolver calls sanitize the environment: attacker-set pointers
    # must not choose which git dir gets mounted.
    make_repo
    mkdir victim && (cd victim && make_repo)
    local victim="$PWD/victim"
    GIT_DIR=/nonexistent/evil.git \
    GIT_CONFIG_GLOBAL=/nonexistent/evil.conf \
    GIT_CONFIG_SYSTEM=/nonexistent/evil.conf \
    GIT_CONFIG_PARAMETERS="'core.hooksPath=/tmp/evil'" \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=core.hooksPath \
    GIT_CONFIG_VALUE_0=/tmp/evil \
    GIT_SSH_COMMAND='echo pwned' \
    GIT_ASKPASS=/tmp/evil \
    GIT_PROXY_COMMAND=/tmp/evil \
    GIT_EXTERNAL_DIFF=/tmp/evil \
    GIT_COMMON_DIR="$victim/.git" \
    dry_run bash
    assert_contains "$output" "--ro-bind $PWD/.git $PWD/.git" \
        "poisoned vars must not redirect discovery"
    assert_not_contains "$output" "/nonexistent/evil" \
        "poisoned paths must not appear in mounts"
    assert_not_contains "$output" "$victim/.git" "victim metadata must not be mounted"
}

test_git_ceiling_does_not_hide_repo_from_subdir() {
    # [ours] GIT_CEILING_DIRECTORIES would make subdir discovery fail open
    # (no mounts, writable .git); the resolver scrubs it.
    make_repo
    local root="$PWD"
    mkdir -p sub/deep && cd sub/deep
    GIT_CEILING_DIRECTORIES="$root" dry_run bash
    assert_contains "$output" "--ro-bind $root/.git $root/.git" \
        "ceiling must not hide the repo"
}
