# agent-sbx test suite

Behavioral tests for the wrapper, ported from two upstream sandbox projects
so future coverage can be picked up file by file. Tests marked `[ours]` assert
this wrapper's contract where it deliberately differs from upstream.

Starting refs (pin new ports against these):

- ai-bwrap <https://github.com/didvc/ai-bwrap> at
  `a930e6bbf2c86ca9972bfa17d6bc1adf3760035d` (2026-12-22, MIT).
  `run.sh` and `lib.bash` are vendored from this revision with attribution
  headers; the adaptations are: tool path, tier set (dropped overlay/pasta),
  env scrub (`AGENT_*`, `SSH_AUTH_SOCK`), leading `--dry-run`, and an
  online probe for the net tier.
- ai-jail <https://github.com/akitaonrails/ai-jail> at
  `c2a013385f6f6764f0ae1e4e77af7b01df7e654b` (2026-12-29, GPL-3.0).
  Test names and behaviors were studied; every test here is original
  expression -- no ai-jail code was copied (see License below).

## Layout

| File | Tier | Source |
| --- | --- | --- |
| 10-core | none | ai-bwrap 10-core (namespaces, mounts, dry-run) |
| 20-agents | none | ai-bwrap 20-agents (no registry; shared state set) |
| 22-opencode-gate | none | ours (gate matrix incl. serve) + ai-bwrap 25 formats |
| 25-opencode | none | ai-bwrap 25-opencode (wiring, not versions) |
| 30-options | none | ai-bwrap 30-options (parsing, help) |
| 35-net | none | ai-bwrap 35-net (allowlist composition) |
| 40-git | none | ai-bwrap 40-git (.git handling) |
| 50-config | none | ai-bwrap 50-config (env-only surface) |
| 55-proxy | none | ours (embedded proxy: allowlist, audit, injection) |
| 60-confinement | bwrap | ai-bwrap 60 + ai-jail teardown/observability |
| 65-net-live | net | ai-bwrap 65 + ai-jail filtered_egress |

Tiers: `none` runs anywhere (dry-run only); `bwrap` needs bubblewrap + user
namespaces; `net` additionally needs curl, python3, socat, and an internet
route. Missing tiers skip, never fail.

## Running

```bash
./tests/run.sh                 # everything runnable here
./tests/run.sh 10-core         # only files matching a pattern
VERBOSE=1 ./tests/run.sh       # print each test name as it runs
```

Point the audit log at a scratch file so suite runs do not append to the
shared log: `AGENT_LOG_FILE=$(mktemp) ./tests/run.sh`. Set
`TEST_LAN_SSH_HOST` to exercise the LAN SSH test on hosts that have one
(a `user@host` form is accepted; for a LAN target use an IP literal or a
globally-resolving hostname, since private-resolving names are denied).

## CI reference environment

`.github/workflows/test.yml` runs the suite on push and pull request. The
runner is pinned to `ubuntu-24.04`; the workflow installs `bubblewrap`,
`socat`, and `curl`, enables unprivileged user namespaces (same sysctl as
bubblewrap's own CI), and runs with a scratch audit log. The suite runs once, with a single
retry on failure (transient public-DNS flakes). The job fails on
any file-level tier skip, so a runner that cannot sandbox fails loudly
instead of green. Expected CI-only skips, all test-level: the LAN SSH
test (no `TEST_LAN_SSH_HOST`), agent-binary tests (no agent installed),
and ssh tests needing a host `~/.ssh`.

## Porting guide

Upstream CLI maps to ours as: `ai-bwrap <agent> [flags] -- [cmd]` becomes
`agent-sbx [flags] <agent-or-command> [args...]`, with `--dry-run` leading
instead of trailing the agent. To port a new upstream test:

1. Find its file above (same number); copy the test body.
2. Convert the invocation (`dry_run`/`run_ai` keep their names).
3. Keep the assertion if the contract matches; invert or adapt it with an
   `[ours]` marker if the contract deliberately differs.
4. If the behavior is missing and should exist, keep the test failing and
   add it to Known failing below. If the surface does not exist here at
   all, note it in Omissions instead of adding a dead test.
5. Run the file: `./tests/run.sh <number>`.

Harness limitation: `run_ai` captures via `$()`, which waits for EOF. Our
own proxy/socat once hung it by inheriting the pipe (fixed: their stdio now
goes to `RUN_DIR` logs); any agent that daemonizes with stdout open would
do the same, so capture those to a file with a `timeout` guard instead.

## Omissions (deliberate, with reasons)

- 26-check-sandboxed (`scripts/check-sandboxed.py`): we ship no verifier
  tool, but every property it checks is covered by construction or live
  tests (building the tool itself is future work):
  - PID-namespace isolation -> `10-core` unshare tests + `60` fresh-proc
    test (`init1=bwrap`, the exact condition its in-sandbox warning checks).
  - bwrap ancestor + start dir -> `60` sandbox-root test (PID 1 is bwrap,
    its cwd is the workdir).
  - network own-vs-host -> `10-core` never-shared + `60` loopback-only
    (we have no shared mode, so it is always "own").
  - opencode kinds (client/private-server/shared-service) -> `22` gate
    matrix, including `serve` forms (all run contained as our child).
  - process discovery, interpreter matching, exit codes -> N/A (display
    behavior of a tool we do not ship).
- 70-overlay: no copy-on-write mode exists here. Future work.
- Agent registry (`--list`, aliases, unknown-agent errors): generic exec
  instead of a registry, by design.
- `--bind/--ro-bind/--dev-bind/--env/--branch`: no custom-mount surface.
  Feature candidates, not promises.
- pasta/nft/host-port/DNS-forwarding model: different mechanism (proxy
  allowlist); covered by ours instead. Entry validation is N/A (opaque
  strings fail closed, never become injected rules).
- Config files, drop-ins, precedence: env-only configuration.
- ai-jail profiles/devin/onboarding/TUI/product/macOS/pty/rlimit/forge:
  no such surface. `port_forwarding` is a tracked gap (no host-port relay).
## ai-jail triage

Ported (behavioral parity, original code): `filtered_egress` matching
(subdomain, exact, suffix-trick, case-insensitivity, IP literals),
`concurrent_launch`, `teardown_report_integrity` (stray check),
`run_observability` (signal propagation), `audit_log` (JSONL shape),
`command_path_env`/`relative_command`, `sandbox_escape` (covered by the
outside-files and home-shape tests). Any-port tunneling is asserted as a
deliberate divergence from ai-jail's per-port model.

## Known failing

None — the suite is green.

## License

Suite code is MIT (see `../LICENSE`). `run.sh` and `lib.bash` carry their
ai-bwrap (MIT) attribution headers; ai-jail-derived tests are clean-room
behavioral ports, which keeps the suite MIT without GPL obligations.
