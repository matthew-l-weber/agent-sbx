# agent-sbx

Bubblewrap sandbox launcher for coding agents (`opencode`, `agy`, `muse`).
Each run gets an empty network namespace, a throwaway `$HOME`, read-only
system mounts, and exactly one way out: a fail-closed allowlist egress
proxy whose decisions land in a shared JSONL audit log.

## Install

Requires `bwrap`, `socat`, `python3`, `curl`, and `git` (for repository
protection) on the host, plus at least one agent in `~/.local/bin`
(`muse`/`agy`/`opencode`), or `opencode` in `~/.opencode/bin`.

```bash
install -m 0755 agent-sbx ~/.local/bin/agent-sbx
agent-sbx opencode   # or: agent-sbx muse | agent-sbx agy
```

Wrapper flags must precede the command; unknown flags and everything after
`--` pass through to the agent verbatim. Flags: `--dry-run` prints the `bwrap`
command instead of running it; `--no-agent-state` mounts no agent credentials
(logged-out run); `--no-git` mounts no git metadata; `--git-rw` allows `.git` writes (commits, staging) that are
read-only by default; `--pin-tooling` pins the launcher/docs/tests read-only (off by default); `-h`/`--help` prints the full help. OpenCode 2 gets
`--standalone` automatically so its tools cannot escape to a shared host
server.

Run it from the project directory you want the agent to work in
(`agent-sbx` refuses `/`, `$HOME`, and directories above `$HOME`).

## How it works

- **Net:** `--unshare-all` leaves loopback as the only interface. A
  host-side Python proxy (allowlist + audit) is exposed inside at
  `127.0.0.1:8888` via a socket relay; `HTTP(S)_PROXY` point there.
- **Files:** `/usr` and `/etc` read-only (`/etc/shadow`, `/etc/gshadow`,
  `/etc/sudoers`, `/etc/ssh`, and the `shadow-`/`gshadow-`/`sudoers.d`
  peers masked when present), fresh tmpfs
  `$HOME`/`/tmp`/`/run` with `/dev/console` masked, the project dir
  read-write, agent state dirs bind-mounted so auth and sessions persist.
  `.git` metadata is read-only by default (`--git-rw` allows commits,
  including from subdirectories and linked worktrees); a worktree's `.git`
  pointer file and existing `.git/hooks`, `opencode.json`, and
  `opencode.jsonc` files stay read-only even with `--git-rw`. User-authored
  `opencode.json[c]` inside state dirs and the launcher/docs/tests in the
  project are pinned read-only too with `--pin-tooling` (off by default;
  only where `agent-sbx` lives at the project root), and any bound-state
  change prints at exit.
- **Env:** only a curated allowlist crosses (locale, `SHELL`/`PAGER`,
  provider API keys, agent config) plus `AGENT_EXTRA_ENV` names (loader
  control vars refused); dropped
  names print with the fix. `bwrap` itself starts with that same curated env
  so dropped values do not linger in `/proc/1/environ`. The wrapper pins
  `HOME`/`PATH`/`TMPDIR`/`AGENT_*` and scrubs server passwords plus
  shell/git injection vectors regardless.
- **Preflight:** every run probes `https://example.com` and requires proxy
  denial (`403`) or no route (`000`). `~/.ssh` must be absent — or hold
  only `known_hosts` under agent forwarding; `AGENT_SSH=1` opts into binding
  it — and the sandbox config dir must be absent.
- **Audit:** every proxied request — including malformed 400s and failed
  upstream connects — appends
  `{"ts","decision","method","host","port","path","reason"}` to
  `~/agent-stack/logs/egress.jsonl`, a host-owned trail outside the sandbox,
  so egress from every session is greppable in one place:
  `grep '"decision":"DENY"' ~/agent-stack/logs/egress.jsonl | tail`.
  `ALLOW` is logged only once the upstream connection (or response) succeeds.
- **Proxy limits:** request line and header lines are capped (8 KiB each),
  total headers 64 KiB / 100 headers max, and request/response bodies 10 MiB;
  concurrent connections are capped at 64 and idle/slow handler sockets time
  out after 30s; oversize/malformed input is denied with a 4xx/5xx and an
  audit reason.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `AGENT_NET` | `1` | `0` disables all egress (offline mode, preflight requires `000`) |
| `AGENT_ALLOW_HOSTS` | built-in list | Replaces the allowlist entirely (empty keeps the default) |
| `AGENT_EXTRA_HOSTS` | empty | Appended to the allowlist (one-offs; use an IP literal for LAN targets) |
| `AGENT_ALLOW_PORTS` | `80,443` | CONNECT ports the proxy dials (`*` allows all) |
| `AGENT_EXTRA_ENV` | empty | Extra host env names to pass into the sandbox (loader vars refused) |
| `AGENT_SECRETS_FILE` | `~/.config/agent-sbx/secrets.env` | Override per-host secrets file |
| `AGENT_SSH` | `0` | `1` bind-mounts `~/.ssh` read-only (see SSH) |
| `SSH_AUTH_SOCK` | unset | Live agent socket is forwarded automatically (see SSH) |
| `AGENT_LOG_FILE` | shared trail | Override audit log path |

Default allowlist: `github.com`, `registry.npmjs.org`, `opencode.ai`,
`googleapis.com`, `api.meta.ai`, `raw.githubusercontent.com`. Match is
exact-or-subdomain, case-insensitive. A single `*` entry allows (and logs)
everything — debugging aid; the preflight switches to reachability mode.

Ports default to `80,443` (`AGENT_ALLOW_PORTS`; `*` allows all — the SSH
examples below need `22`). Dial policy: explicit IPs dial as listed;
allowlisted names (including under `*`) resolve only to global addresses;
`*` also refuses non-global IP literals. Denials name the fix.

## SSH from the sandbox

Raw TCP has no route inside, so SSH must ride an HTTP `CONNECT` tunnel:

```bash
ssh -o ProxyCommand='socat - PROXY:127.0.0.1:%h:%p,proxyport=8888' host
git -c core.sshCommand="ssh -o ProxyCommand='socat - PROXY:127.0.0.1:%h:%p,proxyport=8888'" fetch
```

The target must be allowlisted and its port allowed (`AGENT_ALLOW_PORTS="22,80,443"`
— the default is web-only). Allowlisted names resolve only to global
addresses, so a LAN target must be listed by IP literal in
`AGENT_EXTRA_HOSTS` and reached by that IP (for example via `HostName`).
Authentication, preferred first:

1. **Agent forwarding (recommended):** `eval "$(ssh-agent -s)"` +
   `ssh-add` on the host; the socket is forwarded automatically and
   `known_hosts` rides along read-only. The session can sign but key
   material never crosses the boundary.
2. **`AGENT_SSH=1`:** mounts all of `~/.ssh` read-only. Works, but keys are
   readable inside — a compromised agent could exfiltrate them through an
   allowlisted host. Prefer single-purpose keys. `known_hosts` must already
   cover the target (a read-only mount cannot learn new hosts).

## Secrets

Per-host credential headers live in `~/.config/agent-sbx/secrets.env`
(override with `AGENT_SECRETS_FILE`). One entry per line; blank lines and
`#` comments are ignored:

```
host|Header-Name|value
```

Host matching is exact and case-insensitive. The header replaces any existing
header of the same name on forwarded non-CONNECT requests for that host;
values are never written to the audit log. Values are whitespace-trimmed
on load, so secrets must not rely on leading or trailing spaces. Keep the
file private (mode 0600); it sits outside the sandbox with the rest of the
wrapper config.

## Proxy notes

Non-CONNECT requests are forwarded (never upgraded); header injection from
the secrets file applies to that path only — CONNECT tunnels are opaque.
Malformed request targets and header values are denied with `400` and
logged as `DENY`. `Proxy-Authorization` is stripped on forward;
`Proxy-Authenticate` is stripped from responses.

## Troubleshooting

- `opencode requested but not found`: opencode lives in `~/.opencode/bin` or
  `~/.local/bin`, both bind-mounted read-only; reinstall there.
- `Preflight failed`: the proxy is unreachable or something answered for
  `example.com` — inspect with
  `agent-sbx sh -c 'curl -sS -o /dev/null -w "%{http_code}\n" https://example.com'`
  before trusting the sandbox.
- `Host key verification failed`: with forwarding, the host `known_hosts`
  lacks the target — `ssh-keyscan` it on the host first.
- Stale `proxy.py`/`socat` processes after killed sessions: the `EXIT` trap
  normally reaps them; leftovers can be found via `ps -ef | grep agent-sbx`
  and killed by PID.

## Open items

Current boundaries and possible future refinements (not blockers):

- **Agent state writes and cross-agent exposure:** state dirs for every
  agent are mounted read-write whenever they exist, regardless of which
  command runs. Only `opencode.json`/`opencode.jsonc` are pinned read-only;
  other files under those dirs (including other agents' auth tokens and
  session histories, plus plugins, commands, MCP config, binaries, and
  caches) are readable and writable inside and can affect later host-side
  launches. `--no-agent-state` avoids mounting them at all. A symlink placed
  at a pinned config path that resolves makes the next launch fail
  (bwrap refuses symlink mount destinations) until removed; a dangling
  symlink is skipped by the existence check.
- **Git discovery fail-open:** a failed/missing `git` is treated as
  "not a repository"; `.git` then remains writable inside the rw project bind
  even without `--git-rw`. (The resolver scrubs all currently known
  discovery-influencing variables.)
- **Git metadata under `--git-rw`:** `.git` itself is not a mountpoint, so it
  can be renamed and replaced with an attacker-controlled directory; missing
  `.git/hooks` or `.git/config` paths are also not pinned. Creating `.git` in
  a non-repository workspace (or with `--no-git`) can seed hooks/config for
  later host-side git use.
- **`--no-git`:** opting out skips git metadata mounts *and* the `.git/hooks`
  / `.git/config` pins. With that flag, `.git` files inside the project are
  writable like the rest of the workspace.
- **Tooling pins:** off by default (`--pin-tooling`); when on, they trigger
  on any project containing a regular file named `agent-sbx`, so an
  unrelated project with that filename gets those paths pinned, while the
  launcher repo gets no pins if `agent-sbx` is absent at launch. Other
  supply-chain files such as `.github/workflows` are not pinned.
- **Terminal file descriptors:** `/dev/console` is masked, but when launched
  interactively the agent's stdio remains a host pty; same-uid sandbox
  processes can still reach it through `/proc/<pid>/fd` (for example PID 1's
  stdio). Isolating this needs more than a device mask.
- **`/etc` surface:** `/etc` is read-only with existing `shadow`, `gshadow`,
  `sudoers`, `ssh`, and the `shadow-`/`gshadow-`/`sudoers.d` peers masked
  (masks are omitted when absent); other
  host files such as `hosts`, `resolv.conf`, `machine-id`, and any nonstandard
  key locations remain visible. A curated minimal `/etc` would narrow this
  further at the cost of distro-specific file lists.
- **Address classification:** `_is_public` uses Python `ipaddress.is_global`,
  which treats some special ranges as global (for example NAT64
  `64:ff9b::/96`, 6to4 relay `192.88.99.0/24`, and multicast) and varies by
  Python version.
- **Audit detail:** the JSONL trail records decisions (including malformed
  requests and failed upstream connects) but records only the requested
  host (not the resolved IP) and has no per-session correlation ID, tunnel
  byte counts, or automatic rotation.
- **Workspace path can shadow sandbox mounts:** the guard refuses only `/`,
  `$HOME`, and ancestors of `$HOME` (compared against raw, non-canonical
  `$HOME`). The project bind lands late, so launching from `/etc`, `/dev`,
  `/run`, `/usr`, `/proc`, `/sys`, or `/tmp` overmounts the read-only copies
  and masks with the host dirs read-write; subdirectories of `$HOME` such as
  `~/.aws` or `~/agent-stack` (host audit log) are likewise bound rw.
- **Git handling is single-repo; submodules refused, nested repos unpinned:**
  launching inside a submodule trips the forged-worktree refusal; launching
  from the parent does not pin `mod/.git`, so the pointer stays writable in
  default read-only mode. Pre-existing nested repos are likewise unpinned,
  and repo config (`core.hooksPath`, `include.path`, `config.worktree`) can
  point outside the pinned `.git/hooks` and `.git/config`.
- **Preflight conflates denial with dead proxy:** a denied CONNECT probe makes
  curl report `000`, which the default preflight accepts — so an unreachable
  proxy passes just like a correct denial. Conversely, allowlisting
  `example.com` while reachable yields 200 and fails startup. Wildcard
  detection compares the raw string, so `*.` (wildcard to the proxy) is not
  one to preflight (fails closed).
- **OpenCode `--standalone` gate bypasses:** the gate keys on basename
  `opencode` and scans all args for help/version flags, so `opencode --
  --help` and indirect invocation (`sh -c`, `env`, renamed wrappers)
  skip `--standalone`.
- **SSH agent forwarding is all-or-nothing:** any live unix socket at
  `SSH_AUTH_SOCK` is bound rw without verifying it speaks the agent
  protocol, with no per-run opt-out; the raw protocol allows destructive ops
  (`REMOVE_IDENTITY`, `LOCK`, ...). Note `ssh.github.com:443` already works
  via the default subdomain rule, and `~/.ssh/config` is not forwarded.
- **Existence-gated pins can be created, not just bypassed:** missing
  project/state `opencode.json[c]` (and missing tooling files) are skipped,
  so an agent can create one and the next launch pins — but still loads —
  the attacker-authored config.
- **State dirs allow host-only symlink planting:** the rw binds let the agent
  plant symlinks to host paths absent inside (e.g. host `~/.ssh/id_rsa`),
  which later host-side tools following them can read.
- **Proxy aggregate limits:** body caps are per connection (64 maxed
  connections exceed 1 GiB buffered) and `getaddrinfo` has no timeout.
- **Kept env still crosses via inheritance:** loader control names are
  refused in `AGENT_EXTRA_ENV`, but every other kept var still reaches
  bwrap's own environment (only the child gets `--unsetenv`). Delivering
  kept vars via bwrap `--setenv`/`--args` would close the class, at the
  cost of printing secret values in `--dry-run` output.
- **Cleanup can leak on some exit paths:** one observed run wrote its
  after-state snapshot but left its proxy and run directory behind;
  mechanism unknown (seen once, not reproduced).
- **Worktree acknowledgment trusts target-controlled files:** the
  forged-pointer check accepts any `$GIT_COMMON_DIR/worktrees/*/gitdir`
  entry naming this worktree, which the target's controller can plant.
  Verifying against `git worktree list` plumbing would be stronger.

## License

MIT — see [LICENSE](./LICENSE).
