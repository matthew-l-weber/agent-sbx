# agent-sbx

Bubblewrap sandbox launcher for coding agents (`opencode`, `agy`, `muse`).
Each run gets an empty network namespace, a throwaway `$HOME`, read-only
system mounts, and exactly one way out: a fail-closed allowlist egress
proxy whose decisions land in a shared JSONL audit log.

## Install

Requires `bwrap`, `socat`, `python3`, `curl` on the host, plus at least one
agent: `muse`/`agy` in `~/.local/bin`, or `opencode` in `~/.opencode/bin`.

```bash
cp agent-sbx ~/.local/bin/agent-sbx
chmod +x ~/.local/bin/agent-sbx
agent-sbx opencode   # or: agent-sbx muse | agent-sbx agy
```

Run it from the project directory you want the agent to work in
(`agent-sbx` refuses `$HOME` and `/`).

## How it works

- **Net:** `bwrap --unshare-net` removes all interfaces except loopback. A
  host-side Python proxy (allowlist + audit) is exposed inside at
  `127.0.0.1:8888` via a socket relay; `HTTP(S)_PROXY` point there.
- **Files:** `/usr` and `/etc` read-only, fresh tmpfs `$HOME`/`/tmp`/`/run`,
  the project dir read-write, agent state dirs bind-mounted so auth and
  sessions persist, `.git/hooks` and `opencode.json` pinned read-only.
- **Preflight:** every run probes `https://example.com` and requires proxy
  denial (`403`) or no route (`000`). `~/.ssh` must be absent — or hold
  only `known_hosts` under agent forwarding — and the sandbox config dir
  must be absent.
- **Audit:** every proxied request appends
  `{"ts","decision","method","host","port","path"}` to
  `~/agent-stack/logs/egress.jsonl` — the same trail the devcontainer
  egress-proxy writes, so all sandbox egress is greppable in one place:
  `grep '"decision":"DENY"' ~/agent-stack/logs/egress.jsonl | tail`.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `AGENT_NET` | `1` | `0` disables all egress (offline mode, preflight requires `000`) |
| `AGENT_ALLOW_HOSTS` | built-in list | Replaces the allowlist entirely |
| `AGENT_EXTRA_HOSTS` | empty | Appended to the allowlist (LAN hosts, one-offs) |
| `AGENT_SSH` | `0` | `1` bind-mounts `~/.ssh` read-only (see SSH) |
| `SSH_AUTH_SOCK` | unset | Live agent socket is forwarded automatically (see SSH) |
| `AGENT_LOG_FILE` | shared trail | Override audit log path |

Default allowlist: `github.com`, `registry.npmjs.org`, `opencode.ai`,
`googleapis.com`, `api.meta.ai`, `raw.githubusercontent.com`. Match is
exact-or-subdomain, case-insensitive. A single `*` entry allows (and logs)
everything — debugging aid; the preflight switches to reachability mode.

## SSH from the sandbox

Raw TCP has no route inside, so SSH must ride an HTTP `CONNECT` tunnel:

```bash
ssh -o ProxyCommand='socat - PROXY:127.0.0.1:%h:%p,proxyport=8888' host
git -c core.sshCommand="ssh -o ProxyCommand='socat - PROXY:127.0.0.1:%h:%p,proxyport=8888'" fetch
```

The target must be allowlisted (`AGENT_EXTRA_HOSTS="192.168.1.226"`).
Authentication, preferred first:

1. **Agent forwarding (recommended):** `eval "$(ssh-agent -s)"` +
   `ssh-add` on the host; the socket is forwarded automatically and
   `known_hosts` rides along read-only. The session can sign but key
   material never crosses the boundary.
2. **`AGENT_SSH=1`:** mounts all of `~/.ssh` read-only. Works, but keys are
   readable inside — a compromised agent could exfiltrate them through an
   allowlisted host. Prefer single-purpose keys. `known_hosts` must already
   cover the target (a read-only mount cannot learn new hosts).

## Proxy notes

The embedded proxy (generated into a temp dir each run) is byte-identical
to the devcontainer template; only the bind env differs. Keep them in sync:

```bash
awk "/<<'PY'/{flag=1;next}/^PY$/{flag=0}flag" ~/.local/bin/agent-sbx \
  | cmp - ~/3dmodels/.devcontainer/egress-proxy/proxy.py && echo IN-SYNC
```

Non-CONNECT requests are forwarded (never upgraded); header injection from
the secrets file applies to that path only — CONNECT tunnels are opaque.

## Troubleshooting

- `exec: opencode: not found`: opencode lives in `~/.opencode/bin`, which is
  bind-mounted; reinstall opencode if the directory is missing.
- `Preflight failed`: the proxy is unreachable or something answered for
  `example.com` — inspect with
  `agent-sbx sh -c 'curl -sS -o /dev/null -w "%{http_code}\n" https://example.com'`
  before trusting the sandbox.
- `Host key verification failed`: with forwarding, the host `known_hosts`
  lacks the target — `ssh-keyscan` it on the host first.
- Stale `proxy.py`/`socat` processes after killed sessions: the `EXIT` trap
  normally reaps them; leftovers can be found via `ps -ef | grep agent-sbx`
  and killed by PID.

## License

MIT — see [LICENSE](./LICENSE).
