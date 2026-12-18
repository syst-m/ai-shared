---
name: cmux-sandbox-connect
description: Connect the cmux dev sandbox container to the running cmux app as an extra workspace, and keep the connection working across pod rollouts. Use for "connect to the cmux dev container", "add the sandbox as a cmux workspace", "open the dev container in cmux", or after any `kubectl rollout restart statefulset/cmux-dev` / `ade-sandbox-deploy` run that replaced the cmux pod. Not for building or deploying the images (that's `ade-sandbox-deploy`).
---

# cmux sandbox connect

Attach the `cmux-dev` sandbox container as a workspace in the live cmux app.

The container's SSH endpoint is `cmux@10.10.111.139:2222` (from `cmux-dev-lb`).
cmux has a first-class command for this — do not hand-roll a plain `ssh`
terminal, and do not use the cmux-cua MCP tools (those drive the app's UI via
accessibility, which is the wrong tool when a CLI exists).

## Default path: the script

```sh
k8s/sandbox-reconnect.sh
```

That's the whole procedure, for both the "connect me" case and the
post-rollout case. Safe to re-run; never prompts. Flags:

```
--host HOST       sandbox host (default: 10.10.111.139)
--port PORT       ssh port (default: 2222)
--user USER       ssh user (default: cmux)
--name NAME       workspace name (default: "cmux-dev (k8s)")
--namespace NS    k8s namespace (default: ade-sandbox)
--pod POD         pod name (default: cmux-dev-0)
--identity PATH   ssh private key for the auth probe and the attach
                  (default: ssh's own choice)
--dry-run         print every command and every close/unlink decision,
                  mutate nothing
--help
```

In order, it does:

1. Resolve the `cmux` binary — `command -v cmux`, else
   `/Applications/cmux.app/Contents/Resources/bin/cmux`.
2. Confirm the pod with `kubectl` (a **soft** check: missing kubectl or a
   Forbidden answer warns and continues — not every machine has it) and the
   port with `nc -z -G 5` (a **hard** check: a closed port fails with a
   message).
3. Verify key auth over the exact path cmux uses — a plain BatchMode `ssh`,
   not `kubectl exec` (see [the SetEnv note](#why-it-checks-over-ssh-not-kubectl-exec)
   below). A host-key mismatch runs `ssh-keygen -R '[host]:port'` and retries
   once; `Permission denied (publickey)` points at the `cmux-ssh-key` Secret.
4. Reap workspaces whose name matches the target. It parses `cmux workspace
   list` (tolerating the `*` selection marker in front of the ref) and asks
   whether the destination has any live carrier behind it — liveness from
   the **carrier process**, never from the `[ssh:connected]` badge, which
   lies (see below). No live carrier: every match is a phantom and all of
   them get closed. Live carrier: close nothing, report
   `already connected (N live carrier(s) for …)` and exit 0 — a carrier's
   argv carries no workspace ref and list order is not creation order, so
   no single match can be safely attributed and closed.
5. SIGTERM the zombie carriers (no `ssh` child) and unlink every socket under
   `~/.cmux/ssh/` that no live carrier claims. Never a socket a live carrier
   owns.
6. Attach: `cmux ssh <dest> --port … --name … --no-focus`, which prints
   `OK workspace:<ref> surface:<ref>`.
7. Verify the new carrier exists **and has an `ssh` child** — the only real
   liveness proof. Exit non-zero if it doesn't.

It ends with a greppable summary — lines like `closed workspace:1000050015`,
`unlinked stale socket ad4fafa2…`, `attached workspace:1000050016
surface:1000050077`, `carrier 67357 has ssh child 67403`. Use `--dry-run` to
see exactly what a run would reap before letting it touch anything.

Everything below is the diagnostics the script encodes — the knowledge that
tells you *why* it does each step, and the manual fallback when the script
itself is the thing that's broken.

## Why the script exists: the failure modes

### Phantom workspaces: the badge lies

`[ssh:connected]` in `cmux workspace list` does *not* prove liveness. Every
failed `cmux ssh` attempt still creates the workspace, so a window accumulates
phantom `[ssh:connected]` entries — workspaces reporting connected with
nothing behind them. Re-running the manual procedure adds another one each
time; reap the phantoms *before* retrying rather than after — one good
workspace plus zero stale ones is the target state. This is exactly the reap
step the script runs, and why it judges liveness by carrier process.

Refs from `workspace list` must be passed back in `workspace:<n>` form. A bare
`1000050015` fails with `Error: Workspace index not found` — the CLI does not
accept the bare number even though `workspace list` prints it that way.

### Zombie carriers and stale control sockets

```
Error: ssh_failed: cmux-tui link did not report a socket within the connect timeout.
```

The workspace looks fine but won't accept input, and re-running `cmux ssh`
fails even though plain `ssh` to the same host works. Cause: a previous
`cmux-tui remote ssh <dest> --carrier` process survived its own workspace
being closed (despite `--exit-with-parent`) and still holds the state dir
(`~/.cmuxterm/cmux-tui-client`) and the SSH ControlPath socket, so a new link
can't claim them and times out.

The reliable test is counting the carrier's children:

```sh
pgrep -fl "cmux-tui remote ssh"
pgrep -P <carrier_pid>
```

A **healthy** carrier has an `ssh -T ... -p 2222` child (the live tunnel). A
**zombie** has none. A zombie leaves its ControlPath socket behind in
`~/.cmux/ssh/<hash>` — and a unix socket cannot be "restored from disk":
there is nothing to recreate, so the only repair is garbage collection. Kill
the zombie (SIGTERM is enough), `rm -f` the socket it left behind. The script
does exactly this, unlinking any socket under `~/.cmux/ssh/` no live carrier
claims — each live carrier's argv carries the `ControlPath=` it owns, so a
healthy carrier's socket is never touched.

### Host key rotation

sshd's files (`host_ed25519_key`, `authorized_keys`, `sshd_config`, the pid
file) live in `/var/lib/cmux-ssh` — the image's own filesystem, not
`~/.ssh`. It is off the home-dir PVC because `fsGroup` leaves a PVC
group-writable and sshd's StrictModes rejects a group-readable host key.

Because the host key comes from the `cmux-ssh-host-key` Secret, the
fingerprint survives pod restarts: a rollout does **not** rotate it, and no
`ssh-keygen -R` is needed after one. You only need to clear it for a pod that
predates the Secret — or on a cluster without it, where the entrypoint
generates a throwaway key. Then every pod replacement fails the next SSH
connection with `REMOTE HOST IDENTIFICATION HAS CHANGED` until the stale entry
is removed:

```sh
ssh-keygen -R '[10.10.111.139]:2222'
```

Note the quoting: the host must be `[ip]:port`, or `ssh-keygen` does not
match the entry. The script performs this automatically — with the correct
bracket form — whenever its auth probe reports a host-key mismatch.

**Order matters when a rollout is also pending.** Do the rollout first, then
clear the key once, then connect. Clearing the key before a rollout means
clearing it twice.

## Manual fallback

When the script can't run (or you're driving cmux by hand):

```sh
cmux ssh cmux@10.10.111.139 --port 2222 --name "cmux-dev (k8s)" --no-focus
```

Prints `OK workspace:<ref> surface:<ref>`. The `cmux` binary is on PATH inside
a cmux session; from outside it is
`/Applications/cmux.app/Contents/Resources/bin/cmux`. Add `--identity <path>`
if the key isn't the default `~/.ssh/id_ed25519`, and `-A` to forward the
agent. Confirm with `cmux workspace list`.

Managing an existing connection:

```sh
cmux workspace list                                 # workspaces in the current window
cmux workspace close --workspace workspace:1000010003
cmux ssh-session-list --all-workspaces              # can be slow; prefer `workspace list`
cmux ssh-session-cleanup --all-workspaces --session-id <id>
cmux list-windows                                   # windows + their workspace counts
```

After a pod rollout, an existing SSH workspace usually auto-reconnects. If it
sits paused (host briefly unreachable during the recreate), clear the host key
first, then close the dead workspace and re-run `cmux ssh` — there is no
`workspace reconnect` subcommand, and re-running `cmux ssh` is what rebuilds
the link. Reconnecting without clearing the key just re-runs into the same
verification failure. (Or just run the script — that ordering is built in.)

## Why it checks over ssh, not `kubectl exec`

`kubectl exec` and an SSH shell get their environments from different places,
and only one of them is the one `cmux ssh` uses. sshd builds a session
environment from a fixed whitelist plus `SetEnv` and does not pass the rest of
its environment to sessions, so every var the pod spec injects has to appear
in `SetEnv` to reach an SSH shell. A pod can therefore have all nine agent vars
under `kubectl exec` and still give `claude` none of them over SSH — which is
the exact failure that made claude prompt for configuration in a workspace that
looked healthy. Check the path the user actually uses:

```sh
ssh -p 2222 -o BatchMode=yes cmux@10.10.111.139 \
  'echo "AK=${#ANTHROPIC_API_KEY} AT=${#ANTHROPIC_AUTH_TOKEN} OK=${#OPENAI_API_KEY} GH=${#GH_TOKEN}"'
```

Non-zero lengths mean the credentials arrived; `0` means sshd's `SetEnv` is
not carrying them, regardless of what the pod spec says.

Then the config and cluster access, in the same session:

```sh
ssh -p 2222 -o BatchMode=yes cmux@10.10.111.139 '
  ls -l ~/.mcp.json ~/.claude/settings.json ~/.codex/config.toml
  gh auth status
  kubectl get pods -n ade-sandbox
'
```

All three files must exist. `~/.mcp.json` is `subPath`-mounted from the
ConfigMap rather than copied by the init container — a copy would now
persist, since the home dir itself is the PVC, but the mount keeps the file
byte-identical to the ConfigMap and read-only, and it's what worked before
`$HOME` became a volume. `gh auth status` is the only proof of gh login
(`gh --version` succeeds with no token), and `kubectl get pods` works only
because the pod runs as the `cmux-dev` ServiceAccount; on a pod without it,
kubectl answers `Forbidden`.

## Related

- `ade-sandbox-deploy` — rebuild/push/rollout the images. Run it first if the
  sandbox is down or stale; this skill assumes a running `cmux-dev-0`.
- `k8s/sandbox-reconnect.sh` — the script that automates everything above.
- `k8s/README.md` — the persistent home-dir layout (`subPath: home`) and the
  ssh directory note (`/var/lib/cmux-ssh`) behind the host-key ritual.