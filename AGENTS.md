# AGENTS.md — agent-sbx

Single-file bash sandbox launcher (`agent-sbx`) + behavioral test suite.
No build step; the script is the product. The repo is source of truth; the
live copy at `~/.local/bin/agent-sbx` must match it after every script
change: `install -m 0755 agent-sbx ~/.local/bin/agent-sbx` (atomic
rename, so running sessions keep the old inode) + `bash -n` + `diff -q`.
Never `cp` over the live copy while sessions run.

## Test workflow

- Harness: `tests/run.sh` (tiers `none`/`bwrap`/`net`; missing tiers skip,
  never fail). Run one file with `./tests/run.sh <pattern>` (a match
  pattern like `55-proxy`, not a path — a path matches nothing), `VERBOSE=1`
  to watch progress.
- Keep suite runs out of the shared audit log:
  `AGENT_LOG_FILE=$(mktemp) ./tests/run.sh`. `TEST_LAN_SSH_HOST` enables
  the gated SSH test.
- Full suite must pass before committing. A failing test is acceptable
  only when it documents a real gap in `tests/README.md` (Known failing);
  never leave red unexplained, and never weaken a test to fit code — fix
  the code, or update the test only on a deliberate contract change.
- Test files run sequentially in one process; never run suite files in
  parallel (the teardown test counts global `/tmp` state).

## Product rules (earned the hard way)

- Cleanup must run on every exit path (teardown test proves it). Never
  `exec` the sandbox; run it foreground so terminal semantics hold.
- Never background the main sandbox process: `&` redirects its stdin from
  `/dev/null` and ignores SIGINT/SIGQUIT, breaking all interactive use.
- Backgrounded daemons (proxy, relay) must redirect stdio to `RUN_DIR`
  logs — inherited pipes hang `$(...)` capture forever.
- Signals: no INT trap (Ctrl-C reaches the sandbox directly); forward
  TERM to the bwrap child only, never group-kill.
- Fail closed: unknown `AGENT_NET` values go offline; weird allowlist
  entries match nothing. Audit every decision (ALLOW/DENY, including
  malformed-request 400s). Secret values must never reach the audit log.
- CLI shape: leading wrapper flags, `--` separator, everything else passes
  through verbatim. Config is env vars (`AGENT_*`), documented in `--help`.
- Wrapper diagnostics go to stderr with the `agent-sbx: ` prefix (greppable,
  filterable); agent stdout stays clean for exact-match assertions.
- Embedded code (opencode gate, proxy) carries `BEGIN`/`END` markers so
  tests can extract it; keep marker text stable.

## Safety rules

- Never kill by broad pattern (`pkill -f` matches your own shell). Match
  exact cmdlines, list before killing, verify after — and keep hands off
  user sessions (agent TUIs), the devcontainer sidecar, and tail monitors
  unless explicitly told otherwise. `pgrep -f` also matches literals
  elsewhere in your own cmdline (e.g. an `rm` path): filter out `$$`
  in every check, including the final still-running test.
- Guard anything that can hang with `timeout`; capture agent output to
  files, not pipes (`opencode --version` holds pipes open).
- TUI behavior needs a pty (`script -qec`) to test, and the user's own
  terminal is ground truth — report what you could and couldn't observe.
- Clean up only strays you created (time-gated to your run window); leave
  pre-existing orphans for the user unless asked. Never `rm` paths you
  can't attribute — list contents before removing, and treat a familiar
  naming pattern alone as weak attribution.

## Upstream relationship

- Test numbering mirrors ai-bwrap file-for-file so future coverage ports
  cleanly; `[ours]` marks deliberate divergences. Upstream revs are pinned
  in `tests/README.md` — re-clone at the pinned rev for reference work and
  remove the clone when done.
- ai-bwrap is MIT (harness vendored with attribution). ai-jail is GPL:
  behavioral parity only, clean-room — never copy its code.

## Git

- Signed-off, area-sliced commits (`-s`): tests / runtime / docs. Green
  suite before committing.
- Never commit hunks you can't attribute; split or leave them for the user.
- The user edits in parallel: checksum the tree before long runs and
  re-verify after, and report drift instead of bulldozing it.
- Push only when asked.
