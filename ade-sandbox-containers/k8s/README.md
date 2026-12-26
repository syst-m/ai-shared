# k8s sandbox deployment

Two long-lived dev containers in namespace `ade-sandbox`, one per ADE runtime.
Each is a single-replica StatefulSet with its own 120Gi persistent volume.

| Workload | Runtime | Image | External | Port |
|---|---|---|---|---|
| `statefulset/orca-dev` | Orca headless `serve` | `ade-sandbox/orca:latest` | `10.10.111.138` | 6768 |
| `statefulset/cmux-dev` | `cmuxd-remote` over sshd | `ade-sandbox/cmux:latest` | `10.10.111.139` | 2222 |

Both images bake in the same pinned toolchain plus the agent CLIs
(`claude`, `codex`, `opencode`) under `/opt/node/bin` — see `../README.md`.

## Layout

```
k8s/
  namespace.yaml           # ade-sandbox
  services.yaml            # headless (governing) + LoadBalancer per runtime
  rbac.yaml                # cmux-dev ServiceAccount + ClusterRole + RoleBinding per namespace
                           # + a narrow ClusterRole/ClusterRoleBinding for cluster-scoped reads
  agent-config.yaml        # ade-agent-env (env vars) + ade-agent-files (codex/claude files)
  claude-config.yaml       # claude-user-config (CLAUDE.md, rules.md) + claude-agents
                           # (agents/*.md) + claude-skills (the skills library)
  orca-statefulset.yaml    # 1 replica, 120Gi iscsi-ext4 -> /home/orca/workspace
                           # and $HOME (the same PVC, subPath: home)
  cmux-statefulset.yaml    # 1 replica, 4000m CPU / 16Gi, 120Gi iscsi-ext4 ->
                           # /home/cmux/workspace and $HOME (subPath: home)
  sessionctl.sh            # the preStop snapshot tool: writes workspace names,
                           # cwds, agents and the argv each terminal was running
                           # to $HOME/workspace/.cmux-sandbox/manifest.json on
                           # the PVC
  sessionctl.yaml          # the same script as ConfigMap sandbox-sessionctl
                           # (regenerate from sessionctl.sh; the exec bit comes
                           # from the StatefulSets' volume defaultMode)
  sandbox-reconnect.sh     # reconnects the cmux sandbox as the "cmux-dev (k8s)"
                           # cmux workspace: reaps phantom workspaces and stale
                           # ssh control sockets, then attaches; --resume replays
                           # the snapshot the pod left on its way out
                           # (supersedes the manual cmux-sandbox-connect procedure)
  test-sandbox-reconnect.sh # PATH-shim regression test for the script above:
                           # fake cmux/ssh/kubectl/nc plus real carrier processes
                           # stand in for the whole machine, and the six scenarios
                           # cover healthy, phantom and [ssh:error] workspaces,
                           # live and under --dry-run
                           # (./test-sandbox-reconnect.sh, no args, ~23s)
  create-agent-secret.sh   # builds ade-agent-keys from ~/.zshrc + `gh auth token`
  create-host-key-secret.sh # builds cmux-ssh-host-key (stable sshd host keypair)
  sync-claude-config.sh    # regenerates claude-config.yaml from the laptop's ~/.claude
                           # (+ this repo's .claude/skills); --print-mount emits the
                           # exact skills volume fragment the StatefulSets need
```

## Apply

Order matters: the Services must exist before the StatefulSets, because Orca
advertises its pairing address at startup and needs the LB IP already assigned.

```sh
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/services.yaml
kubectl -n ade-sandbox get svc -w          # wait for EXTERNAL-IP on both *-lb

# authorized key for cmux ssh (out-of-band; nothing key-shaped is committed)
kubectl -n ade-sandbox create secret generic cmux-ssh-key \
  --from-file=publicKey=$HOME/.ssh/id_ed25519.pub

# agent CLI credentials (ANTHROPIC_API_KEY / ANTHROPIC_AUTH_TOKEN / OPENAI_API_KEY
# / GH_TOKEN), read out of ~/.zshrc and `gh auth token` into a Secret. The values
# are passed via the environment, never argv, so they stay out of the process list
# and shell history.
k8s/create-agent-secret.sh

# stable sshd host keypair, so clients stop needing `ssh-keygen -R` after every
# pod restart (generate-once: an existing Secret is left untouched)
k8s/create-host-key-secret.sh

kubectl apply -f k8s/agent-config.yaml

# CLAUDE.md + rules.md + agents/ + skills/ from the laptop's ~/.claude, merged with
# this repo's .claude/skills (regenerates k8s/claude-config.yaml, then applies it)
k8s/sync-claude-config.sh

# the preStop snapshot tool. A ConfigMap rather than a Dockerfile COPY so the
# resume logic can be fixed and rolled out without rebuilding either image;
# both StatefulSets mount it at /opt/sandbox/sessionctl.sh, so it must exist
# before they do.
#
# sessionctl.yaml is GENERATED — the sessionctl.sh key is the script verbatim,
# indented four spaces. Re-run the pair below after every edit to the script:
# the ConfigMap is the only thing the pods ever see, so editing the script alone
# changes nothing in the cluster. (Lines 1-29 are the prose preamble; the body
# is regenerated wholesale, so the two ranges never overlap.)
{ sed -n '1,29p' k8s/sessionctl.yaml; \
  sed -e 's/^/    /' -e 's/ *$//' k8s/sessionctl.sh; } > /tmp/sessionctl.yaml \
  && mv /tmp/sessionctl.yaml k8s/sessionctl.yaml
kubectl apply -f k8s/sessionctl.yaml

kubectl apply -f k8s/rbac.yaml             # must precede cmux-statefulset.yaml
kubectl apply -f k8s/orca-statefulset.yaml -f k8s/cmux-statefulset.yaml
kubectl -n ade-sandbox get pods -w
```

Two ordering rules, same failure mode — a pod whose referenced object doesn't exist
yet is `CreateContainerConfigError` until it does: `rbac.yaml` before
`cmux-statefulset.yaml` (the pod names `serviceAccountName: cmux-dev`), and
`sessionctl.yaml` before either StatefulSet (their `preStop` hook execs
`/opt/sandbox/sessionctl.sh` from ConfigMap `sandbox-sessionctl`).

## Agent credentials and config

The agent CLIs (`claude`, `codex`, `gh`) get their settings from nine objects, and
the split is deliberate:

| Object | Holds | Consumed by |
|---|---|---|
| Secret `ade-agent-keys` | the API keys + `GH_TOKEN` | `valueFrom.secretKeyRef` in both StatefulSets |
| Secret `cmux-ssh-host-key` | cmux's sshd ed25519 host keypair | `CMUX_SSH_HOST_KEY[_PUB]` env, written by the entrypoint |
| ConfigMap `ade-agent-env` | non-secret scalars (`ANTHROPIC_BASE_URL`, `CLAUDE_CODE_*`, `OPENAI_BASE_URL`) | `envFrom` in both StatefulSets |
| ConfigMap `ade-agent-files` | `codex-config.toml`, `claude-settings.json`, `mcp.json` | mounted read-only at `/opt/agent-config` |
| ConfigMap `claude-user-config` | `CLAUDE.md`, `rules.md` — user-level Claude memory and the agent routing layer | subPath-mounted at `~/.claude/CLAUDE.md` and `~/.claude/rules.md` |
| ConfigMap `claude-agents` | the agent library (`architect.md`, `debugger.md`, `deep-coder.md`, …) | mounted at `~/.claude/agents` |
| ConfigMap `claude-skills` | the skills library — `SKILL.md` plus each skill's scripts/data, merged from the laptop's `~/.claude/skills` and this repo's `.claude/skills` | mounted at `~/.claude/skills` |
| ConfigMap `sandbox-sessionctl` | `sessionctl.sh` — the preStop snapshot tool, generated from `k8s/sessionctl.sh` | `exec`ed by both StatefulSets' `preStop` hook at `/opt/sandbox/sessionctl.sh` |
| ServiceAccount `cmux-dev` (+ ClusterRole/RoleBindings) | the pod's k8s identity | `serviceAccountName` on cmux only |

No secret value is committed to this repo — the StatefulSets reference the Secret by
name, and `create-agent-secret.sh` is the only place the values are read.

`ade-agent-env` and `ade-agent-files` are separate ConfigMaps because `envFrom`
exports *every* key as an env var, and a file key like `codex-config.toml` is not a
valid env var name — kubelet skips it with an `InvalidVariableNames` warning.

### How each file reaches `$HOME`

Five mechanisms, and picking the wrong one silently loses the file:

- **`codex-config.toml` and `claude-settings.json` are copied** by the
  `seed-agent-config` initContainer into `~/.codex` and `~/.claude`. Both targets
  are writable, so the copies take (the CLIs write session state next to their
  settings, and Orca injects its own hooks into `settings.json` at runtime — a
  read-only ConfigMap mount on `~/.claude` breaks both), and the copy-if-absent
  test means an existing file always wins over the seeded default. Neither target
  is an `emptyDir` any more: `~/.codex` and `~/.claude` both sit under the home
  dir, which is the workspace PVC mounted at `subPath: home`, so what the CLIs
  write there — codex sessions and `session_index.jsonl`, Claude transcripts and
  history — outlives the pod ([Storage](#storage)).
- **`mcp.json` is mounted**, not copied: each StatefulSet projects that one key as
  `~/.mcp.json` via `volumeMounts.subPath`. Claude Code reads `~/.mcp.json` as
  user-scoped MCP config, on top of any `.mcp.json` in an opened project root.
  A `cp` would now persist — the home dir itself is the PVC at `subPath: home` —
  but the subPath mount keeps the file byte-identical to the ConfigMap,
  read-only, and unable to be edited into drift by a running CLI. It is also
  what worked before `$HOME` became a volume, when a copy to a bare `$HOME`
  path landed on the init container's own filesystem layer and was discarded
  the moment it exits.
- **`CLAUDE.md` and `rules.md` are subPath-mounted**, one file each, from
  `claude-config.yaml`. They sit inside the `~/.claude` volume, so a copy would
  also have worked — but a subPath mount keeps them byte-identical to the laptop
  file and can't be edited into drift by a running CLI. Mounting the ConfigMap
  over the whole `~/.claude` instead would hide the seeded `settings.json` and the
  persisted transcripts.
- **The agent library is mounted as a directory** at `~/.claude/agents`, which is
  where Claude Code discovers subagents. A directory mount rather than nine
  per-file subPaths on purpose: kubelet syncs ConfigMap *directory* mounts into a
  running pod (~1 min), while a `subPath` mount is frozen at pod-creation time and
  only picks up edits on the next restart. So editing an agent spec reaches a
  running sandbox; editing `CLAUDE.md` needs a pod restart.
- **The skills library is mounted as a directory** at `~/.claude/skills`, for the
  same reason — that is where Claude Code discovers skills, and a directory mount
  propagates edits without a restart. The ConfigMap can't express the nesting
  directly: **ConfigMap keys may not contain `/`**, so every file carries a
  flattened key (`kaniko-builds/SKILL.md` → `kaniko-builds__SKILL.md`) and the
  StatefulSet's `items[].path` rebuilds the real path — `items[].path` *may*
  contain `/`, which is the only way to mount a tree from a flat ConfigMap. The
  same trick `mcp.json` → `.mcp.json` already used. `k8s/sync-claude-config.sh
  --print-mount` emits the exact `items:` block so the two hand-written
  StatefulSets can be checked against the generated ConfigMap in one command
  instead of by eye.

  Skills have two sources merged into one ConfigMap — the laptop's
  `~/.claude/skills` and this repo's `.claude/skills` — with **the repo winning on
  name collisions** (its skills are version-controlled *for* the sandbox; the
  laptop's are personal) and a warning printed per collision. Two things are
  excluded: `__pycache__/` (interpreter-generated) and `decision-gate/.gate-eval-cache.json`
  (683 KB of generated eval cache — on its own 65% of the ConfigMap budget, and it
  is rebuilt on demand).

  **The apply is server-side** (`kubectl apply --server-side --force-conflicts`),
  and that's not cosmetic. A ConfigMap's `data` is capped at 1 MiB, but
  client-side apply stores the whole object as JSON in the
  `kubectl.kubernetes.io/last-applied-configuration` annotation, and *annotations*
  are capped at 262,144 bytes — a much smaller ceiling, hit first. `claude-skills`
  is ~291 KB of data, so a client-side apply dies with `metadata.annotations: Too
  long` long before the 1 MiB limit matters. Server-side apply keeps field
  ownership in the API server and has no such annotation, leaving 1 MiB as the only
  ceiling; `--force-conflicts` adopts fields on the ConfigMaps that were originally
  created client-side.

### kubectl in the sandbox

`rbac.yaml` gives the cmux pod its own identity — the k8s-native equivalent of the
laptop's `~/.kube/config`: same binary, an identity granted by RBAC instead of a
cluster-admin client certificate. The projected SA token rotates on its own and
kubectl picks it up with no kubeconfig file. `orca-statefulset.yaml` deliberately
has no `serviceAccountName`: Orca doesn't shell into the cluster, so it keeps the
RBAC-less `default` SA. See the header of `rbac.yaml` for the reasoning.

**Scope: full control in every namespace except kube-system.** That exclusion is
why the broad grant is a `ClusterRole` plus one `RoleBinding` per namespace rather
than a single `ClusterRoleBinding` — a ClusterRoleBinding grants its role in
*every* namespace with no way to carve one out, so excluding kube-system requires
binding per namespace. Two consequences of that choice:

- **New namespaces need a RoleBinding added.** A binding isn't inherited from a
  namespace existing, and RBAC is additive, so the only way to grant or revoke a
  namespace is to add or delete its binding here.
- **RoleBindings cannot grant cluster-scoped resources at all.** `namespaces`,
  `clusterroles`, `clusterrolebindings`, `clusterissuers` and CRDs live above the
  namespace layer, so no number of RoleBindings reaches them.

The second gap is closed by a **second, separate** ClusterRole —
`ade-sandbox-cluster-read`, bound by a ClusterRoleBinding — rather than by binding
the broad `cmux-dev` role a second way. Binding `*/*/*` at cluster scope would
grant full control in kube-system too, which is the one thing the per-namespace
layout exists to prevent (and effectively cluster-admin). So the file now carries
both binding kinds, on purpose, for two different roles: the broad `cmux-dev` role
is bound per-namespace only, and the narrow `ade-sandbox-cluster-read` role is
bound at cluster scope only. It grants read on CRDs and write on
clusterroles/clusterrolebindings/clusterissuers — what a release like freeidp
applies — plus `namespaces: get,list,watch`, so `kubectl get ns` works.

`kubectl auth can-i get namespaces` answered `yes` even before that grant existed;
for non-namespaced resources the `can-i` answer and the real call disagree. Trust
the real call — the pre-change pod returned `Error from server (Forbidden)` for
`kubectl get ns` while `can-i` said yes.

Changing RBAC needs no pod restart: the API server evaluates grants per request,
and the token is tied to the ServiceAccount. Editing an existing RoleBinding's
`roleRef` *is* another matter — that field is immutable, so switching a binding
from a Role to a ClusterRole requires deleting it and re-applying.

On **cmux**, sshd's `SetEnv` is generated at container start from the full container
environment, which is what makes these vars visible to an SSH-launched shell — see
`../Dockerfile.cmux`. **Orca has no sshd**, so `envFrom`/`secretKeyRef` alone cover it.

Namespaces are written explicitly in every manifest. `kubectl apply -f a.yaml
-f b.yaml` does **not** carry a namespace from one file into the next — anything
without an explicit `metadata.namespace` silently lands in `default`.

## Storage

`volumeClaimTemplates` on StorageClass `iscsi-ext4` (default class, `ReadWriteOnce`,
`allowVolumeExpansion: true`), 120Gi each. Each StatefulSet has **one** template,
but each pod mounts it twice:

| Mount path | Source |
|---|---|
| `~/workspace` | the PVC, bare |
| `~` (the whole home dir) | the same PVC, `subPath: home` |

Nothing else is mounted. `~/.claude`, `~/.codex`, `~/.config` and `~/.npm` all live
inside `$HOME` and so ride on the PVC; the only things layered on top of those two
mounts are single-file and directory ConfigMap mounts (`~/.mcp.json`,
`~/.claude/CLAUDE.md`, `~/.claude/rules.md`, `~/.claude/agents`, `~/.claude/skills`)
and `/opt/sandbox/sessionctl.sh`. There is not one `emptyDir` left in either
StatefulSet. sshd's files are the deliberate exception: they live in
`/var/lib/cmux-ssh`, on the image's own filesystem rather than under `$HOME`, so no
volume's ownership reconciliation can loosen their modes (see the `emptyDir` note
below).

Worth knowing:

- **`reclaimPolicy: Delete`.** Deleting a PVC destroys the volume and everything
  in it. `kubectl delete pvc workspace-cmux-dev-0 -n ade-sandbox` is not
  reversible. Scaling the StatefulSet to 0 keeps the PVC; deleting the StatefulSet
  does not — and since the home dir now lives on that PVC, so do the transcripts.
- **Claude Code sessions survive a pod rotation.** They did not used to. `~/.claude`
  was an `emptyDir` on the node's root disk, so every rollout silently destroyed
  the session history while the repo those sessions describe sat safely on the PVC
  one directory away — `claude --continue` came back empty, which is a rough way to
  learn that a 1200-line transcript was never on the disk you thought it was on.
  Claude keys transcripts by cwd slug
  (`~/.claude/projects/-home-cmux-workspace-git-ai-shared/*.jsonl`), so persisting
  the repo without persisting `~/.claude` was half a backup. The fix is the
  `$HOME` mount above (`subPath: home`) rather than a second `volumeClaimTemplate`:
  that field is **immutable**, so adding one needs `kubectl delete sts
  --cascade=orphan` plus a re-apply, while `volumeMounts` are mutable and a plain
  `kubectl apply` rolls it out. The first rollout after the change was therefore
  also its test — a pre-staged transcript was confirmed still present afterwards.
- **The whole home dir now persists** — `~/.claude`, `$HOME/.config`,
  `$HOME/.npm`, shell history, `go install` output. The old `~/.claude` mount
  (`subPath: claude-home`) covered exactly one directory, and `~/.ssh` and
  `~/.codex` sat beside it as `emptyDir`s, so three contents of the home dir reset
  on every pod replacement. Two corrections to an earlier version of this note,
  because `~/.claude.json` is a *sibling* of `~/.claude` rather than a directory
  inside it. It was described here as stranded on the writable layer, then
  described as nonexistent — and it was absent from orca-dev-0, but only because
  that home dir had never run an agent: `~/.claude/projects` and
  `~/.claude/sessions` did not exist either. One `claude -p` run created
  `-rw------- 811 bytes` at `$HOME/.claude.json` plus `~/.claude/{projects,
  sessions,state,backups,plugins,session-env}`. So the file is written, it does
  sit at `$HOME`, and the only reason it survives a pod replacement is that
  `$HOME` itself is the volume. Mounting the PVC at `$HOME` is what covers
  everything under the home dir in one edit.
- **`~/.codex` and `~/.ssh` stopped being `emptyDir`s.** `~/.codex` first, and the
  old rationale was backwards: it holds codex sessions and `session_index.jsonl`,
  which is history, not "drift without history". `~/.ssh` is the one that mattered,
  and it broke loudly: the kubelet creates an `emptyDir` owned by **root** with
  group `fsGroup` and mode `2777`, and the cmux entrypoint runs
  `chmod 700 "$HOME/.ssh"` under `set -eu`. uid 1000 is not the owner, chmod fails
  with `EPERM`, and the container dies before sshd ever listens — cmux-dev-0 sat in
  `CrashLoopBackOff` on precisely that line. A `|| true` in the entrypoint would
  have stopped the crash but left the directory `2777`, which sshd's StrictModes
  then rejects, so the fix belongs in the spec: the mount is gone and `~/.ssh` is
  PVC-backed like the rest of `$HOME`. That stopped the crash and not the mode
  problem — `fsGroup` leaves the volume group-writable, and a `0660` host key in
  `~/.ssh` is precisely what StrictModes rejects, one step later. sshd's files
  therefore left `$HOME` for `/var/lib/cmux-ssh` in the image layer, which nothing
  reconciles. (An earlier version of this note carried the duplicate-append as a
  live cost: the entrypoint's unguarded `>>` appends the public key once per boot,
  inert but accumulating. Moot now — each pod starts from a fresh image layer
  rather than an `authorized_keys` that outlived the last one.) In
  particular:
  - Orca's profile and paired-device state used to reset on every rollout —
    re-pair was the ritual. They live under `$HOME`, so they now survive it;
    anything an image writes *outside* `$HOME` would still reset.
  - cmux's sshd host key is *not* regenerated any more; it comes from the
    `cmux-ssh-host-key` Secret. The `ssh-keygen -R '[10.10.111.139]:2222'` ritual
    now only applies on a cluster without that Secret, where the entrypoint falls
    back to generating a throwaway key. `k8s/sandbox-reconnect.sh` automates that
    much of the ritual (and more) when reconnecting from the macOS side.

`fsGroup: 1000` on the pod makes kubelet chown the freshly-formatted ext4 volume,
otherwise the uid-1000 service user cannot write to a new volume.

## Session snapshots and resume

Persisting the home dir keeps the transcripts, but a transcript is not a *session*:
after a pod is replaced, every terminal the sandbox had is simply gone, and nothing
on the mac side knows what was running in it. Each StatefulSet therefore carries a
`preStop` hook:

```yaml
lifecycle:
  preStop:
    exec:
      command: ["/bin/sh", "-c", "/opt/sandbox/sessionctl.sh snapshot || true"]
```

`preStop` runs **before** SIGTERM, so the cmux server is still alive when it
enumerates terminals — the only moment workspace names, cwds, agents and the
running argv are all readable. `sessionctl.sh` writes the result to
`$HOME/workspace/.cmux-sandbox/manifest.json` on the PVC:

```json
{"version": 1, "pod": "cmux-dev-0", "saved_at": "2026-12-17T10:41:00Z",
 "backend": "cmux-tui",
 "session": {"id": "…", "name": "cmux"},
 "terminals": [{"id": "term_…", "workspace": "cmux-dev", "cwd": "/home/cmux/…",
                "agent": "claude", "agent_session": "…",
                "argv": ["/home/cmux/.local/share/cmux-tui/shims/claude",
                         "--resume", "…"]}]}
```

Notes on how it works:

- **The backend is chosen by what the binary offers, not by pod name.** A
  `cmux-tui` on `PATH` or at any of the three install paths gives the rich backend
  (`session list --json`, per-selector `session <sel> snapshot --json`,
  `agent list --json`); otherwise it falls back to enumerating the process table
  and the agent state directories (`~/.claude/sessions/`, `~/.codex/sessions/`,
  `~/.local/share/opencode/`). Orca has no `cmux-tui`, so it gets the fallback.
- **Sockets are found by scanning `/proc/*/cmdline`** for `--mux-socket`, falling
  back to `/tmp/cmux-tui-$(id -u)/cmux.sock`. Never `ps`: it truncates argv, which
  is exactly where the socket argument lives.
- **The hook cannot block termination.** `sessionctl.sh` bounds its own server stop
  with `timeout 10`, `|| true` swallows a failure at the hook level, and the script
  exits 0 even on a partial manifest. The whole thing must fit inside
  `terminationGracePeriodSeconds` — 30 on cmux, 60 on Orca.
- **It is a ConfigMap, not a `Dockerfile COPY`.** Resume logic can then be fixed
  and rolled out without rebuilding either image, which matters most the first few
  times, before the feature has ever run in a pod. `k8s/sessionctl.yaml` is
  generated from `k8s/sessionctl.sh` (the script is indented under
  `data.sessionctl.sh: |`); the exec bit comes from `defaultMode: 0755` on the
  volume, because a ConfigMap key's mode is a *volume* property.

`k8s/sandbox-reconnect.sh --resume` reads that manifest back over the same ssh path
its auth probe uses and relaunches each recorded terminal in the sandbox's own
workspace:

```sh
k8s/sandbox-reconnect.sh --resume
```

The replay runs **on the sandbox**, not on the mac: the recorded argv are sandbox
paths, and `--on-exit` exists only in `cmux-tui` (the app's `cmux` CLI has no `run`
subcommand at all). Each terminal is relaunched with
`cmux-tui workspace <name> run --on-exit keep -- <argv…>`. It is strictly additive —
without `--resume` the script behaves exactly as it did before — and every failure
mode is non-fatal: no manifest, no `cmux-tui` in the sandbox, no `jq` on the mac, or
a terminal whose argv was empty (the snapshot caught it before anything started in
it) are each reported and skipped, never a `die()`.

## Connecting

```sh
# cmux: from the macOS app (or scripted — k8s/sandbox-reconnect.sh does the
# full reconnect: pod/port checks, host-key and key-auth verification, phantom
# workspace + [ssh:error] workspace + stale ssh control socket reaping, attach,
# verify)
k8s/sandbox-reconnect.sh            # or: cmux ssh -p 2222 cmux@10.10.111.139

# after a pod was replaced and you want its terminals back: replay the
# preStop snapshot the dying pod wrote to the PVC (see above)
k8s/sandbox-reconnect.sh --resume

# Orca: read the ready contract (pairing URL, version) from the pod log
kubectl -n ade-sandbox logs orca-dev-0 | head -5
```

`--resume` is the flag to reach for after *any* rollout, not just a crash: the hook
runs on every termination, graceful or not, so the manifest is always the state the
sandbox had immediately before it went away.

In-cluster DNS for the pods themselves:
`orca-dev-0.orca-dev.ade-sandbox.svc.cluster.local`,
`cmux-dev-0.cmux-dev.ade-sandbox.svc.cluster.local`.

## Updating the images

The images are mutable `:latest` with `imagePullPolicy: Always`, so a rebuild and
push does nothing until the pods restart:

```sh
docker buildx build --builder multi-arch --platform linux/amd64,linux/arm64 \
  -t 10.10.111.134:5000/ade-sandbox/orca:latest --push -f Dockerfile.orca .
kubectl -n ade-sandbox rollout restart statefulset/orca-dev
kubectl -n ade-sandbox rollout status  statefulset/orca-dev
```

### If a push silently uploads nothing

The registry (`registry-ns/local-registry`) runs with
`storage.cache.blobdescriptor: inmemory`. That cache maps blob digest -> size and
survives deletion of the blobs underneath it. If anything removes blob data out
from under the running registry — a `registry garbage-collect`, or a push that
died on a full disk — then `HEAD /v2/.../blobs/sha256:<d>` keeps answering
`200 OK` with the correct `Content-Length` for a blob that is no longer on disk.
buildx trusts that HEAD, skips the upload, pushes the manifest anyway and exits 0.
The image looks published but is unrecoverable: pulls fail with
`short read: expected N bytes but got 0`.

Symptom check, and the fix:

```sh
# 200 here while the file is absent == stale cache
curl -sI http://10.10.111.134:5000/v2/ade-sandbox/cmux/blobs/sha256:<digest> | head -1

# clearing the cache requires a registry restart
kubectl -n registry-ns rollout restart deploy/local-registry
```

The registry PVC is `ReadWriteOnce`, so `rollout restart` deadlocks: the new pod
cannot attach the volume until the old one releases it. Delete the old pod
explicitly. Re-push **after** the restart — buildx re-dedups against the registry
on every push, so the same command uploads correctly once HEAD tells the truth.
Deleting the repo directory under the registry does *not* help; the cache is not
repo-scoped.

## Verify

```sh
kubectl -n ade-sandbox get sts,pods,pvc,svc -o wide
kubectl -n ade-sandbox exec cmux-dev-0 -- bash -lc '
  claude --version; codex --version; opencode --version
  go version; java -version 2>&1 | head -1; python3.12 --version
  bun --version; uv --version; kubectl version --client; gh --version | head -1
  # make + C toolchain + helm + rust: without gcc, `go test -race` cannot compile
  # (Go defaults CGO_ENABLED=0 with no cc), so CGO_ENABLED is the check that
  # actually proves the toolchain landed — not just that `gcc` is on PATH.
  make --version | head -1; gcc --version | head -1
  go env CGO_ENABLED                   # expect 1
  helm version --short                 # expect v3.19.0+g...
  rustc --version; cargo --version'
kubectl -n ade-sandbox exec orca-dev-0 -- df -h /home/orca/workspace
```

Then the three integration checks — config, gh, and in-pod kubectl. Run them over
**SSH**, not just `kubectl exec`: sshd's `SetEnv` is what exposes the Secret-backed
vars to a real session, so `exec` and `ssh` can disagree (see the sshd note above).

```sh
ssh -p 2222 cmux@10.10.111.139 '
  ls -l ~/.mcp.json ~/.claude/settings.json ~/.codex/config.toml
  ls -ld /var/lib/cmux-ssh             # drwx------ uid 1000 — sshd's key material,
                                       # on the image layer so fsGroup cannot
                                       # loosen it (StrictModes rejects a
                                       # group-readable host key). ~/.ssh under
                                       # $HOME is not what sshd reads any more
  ls -l ~/workspace/.cmux-sandbox/manifest.json # the preStop snapshot; absent
                                       # until the pod has been terminated once
  gh auth status                       # "Logged in ... (GH_TOKEN)"
  kubectl get pods -n ade-sandbox      # works via the cmux-dev SA token
  kubectl auth can-i get pods -n monitoring    # yes — full control outside kube-system
  kubectl auth can-i get pods -n kube-system   # no — the one namespace left out
  # cluster-scoped, from the ClusterRoleBinding. These two are what a freeidp
  # `helm template | kubectl apply` used to print two Forbidden lines for.
  kubectl get ns                               # yes — namespaces is cluster-scoped
  kubectl get clusterrole freeidp-controller   # yes
'
```

`gh auth status` is the only check that can't be satisfied by a file: without
`GH_TOKEN` in the Secret, `gh` prints "not logged in" even though the binary is
present. `gh --version` alone proves nothing about auth.

## Teardown

```sh
kubectl -n ade-sandbox delete -f k8s/cmux-statefulset.yaml -f k8s/orca-statefulset.yaml
# The PVCs survive deleting the StatefulSets. Delete them only when the data is
# really wanted gone — iscsi-ext4 reclaims (wipes) on PVC deletion:
kubectl -n ade-sandbox delete pvc -l 'app in (orca-dev,cmux-dev)'
kubectl -n ade-sandbox delete -f k8s/services.yaml -f k8s/namespace.yaml
```
