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
  cmux-statefulset.yaml    # 1 replica, 4000m CPU / 16Gi, 120Gi iscsi-ext4 -> /home/cmux/workspace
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

kubectl apply -f k8s/rbac.yaml             # must precede cmux-statefulset.yaml
kubectl apply -f k8s/orca-statefulset.yaml -f k8s/cmux-statefulset.yaml
kubectl -n ade-sandbox get pods -w
```

`rbac.yaml` before `cmux-statefulset.yaml`: the pod names `serviceAccountName:
cmux-dev`, and a pod whose SA doesn't exist yet stays stuck in
`CreateContainerConfigError` until it does.

## Agent credentials and config

The agent CLIs (`claude`, `codex`, `gh`) get their settings from eight objects, and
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
| ServiceAccount `cmux-dev` (+ ClusterRole/RoleBindings) | the pod's k8s identity | `serviceAccountName` on cmux only |

No secret value is committed to this repo — the StatefulSets reference the Secret by
name, and `create-agent-secret.sh` is the only place the values are read.

`ade-agent-env` and `ade-agent-files` are separate ConfigMaps because `envFrom`
exports *every* key as an env var, and a file key like `codex-config.toml` is not a
valid env var name — kubelet skips it with an `InvalidVariableNames` warning.

### How each file reaches `$HOME`

Three mechanisms, and picking the wrong one silently loses the file:

- **`codex-config.toml` and `claude-settings.json` are copied** by the
  `seed-agent-config` initContainer into `~/.codex` and `~/.claude`. Both targets
  are writable, so the copies take (the CLIs write session state next to their
  settings, and Orca injects its own hooks into `settings.json` at runtime — a
  read-only ConfigMap mount on `~/.claude` breaks both), and the copy-if-absent
  test means an existing file always wins over the seeded default. `~/.codex` is
  an `emptyDir`; `~/.claude` is the workspace PVC mounted at `subPath:
  claude-home`, so what the CLI writes there — transcripts, history — outlives the
  pod ([Storage](#storage)).
- **`mcp.json` is mounted**, not copied: each StatefulSet projects that one key as
  `~/.mcp.json` via `volumeMounts.subPath`. Claude Code reads `~/.mcp.json` as
  user-scoped MCP config, on top of any `.mcp.json` in an opened project root.
  A `cp` to a bare `$HOME` path would not work — a bare path is not a volume, so
  the initContainer's copy lands on the init container's own filesystem layer and
  is discarded the moment it exits. Only paths that are themselves volumes
  (emptyDir, PVC, ConfigMap, `subPath`) are shared with the main container.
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
| `~/.claude` | the same PVC, `subPath: claude-home` |

Worth knowing:

- **`reclaimPolicy: Delete`.** Deleting a PVC destroys the volume and everything
  in it. `kubectl delete pvc workspace-cmux-dev-0 -n ade-sandbox` is not
  reversible. Scaling the StatefulSet to 0 keeps the PVC; deleting the StatefulSet
  does not — and since `~/.claude` now lives on that PVC, so do the transcripts.
- **Claude Code sessions survive a pod rotation.** They did not used to. `~/.claude`
  was an `emptyDir` on the node's root disk, so every rollout silently destroyed
  the session history while the repo those sessions describe sat safely on the PVC
  one directory away — `claude --continue` came back empty, which is a rough way to
  learn that a 1200-line transcript was never on the disk you thought it was on.
  Claude keys transcripts by cwd slug
  (`~/.claude/projects/-home-cmux-workspace-git-ai-shared/*.jsonl`), so persisting
  the repo without persisting `~/.claude` was half a backup. The fix is the
  `subPath` mount above rather than a second `volumeClaimTemplate`: that field is
  **immutable**, so adding one needs `kubectl delete sts --cascade=orphan` plus a
  re-apply, while `volumeMounts` are mutable and a plain `kubectl apply` rolls it
  out. The first rollout after the change was therefore also its test — a
  pre-staged transcript was confirmed still present afterwards.
- **Everything else outside `~/workspace` is still ephemeral.** `$HOME/.config`,
  `$HOME/.npm`, shell history, `go install` output, and `$HOME/.ssh` are on the
  container's writable layer and reset on every pod replacement. In particular:
  - Orca's profile and paired-device state reset on restart — re-pair after a rollout.
  - cmux's sshd host key is *not* regenerated any more; it comes from the
    `cmux-ssh-host-key` Secret. The `ssh-keygen -R '[10.10.111.139]:2222'` ritual
    now only applies on a cluster without that Secret, where the entrypoint falls
    back to generating a throwaway key.

  If `.config` or `.npm` become annoying, the same trick extends — mount the
  workspace PVC at `~/.config` with `subPath: dot-config` instead of adding a
  template.

`fsGroup: 1000` on the pod makes kubelet chown the freshly-formatted ext4 volume,
otherwise the uid-1000 service user cannot write to a new volume.

## Connecting

```sh
# cmux: from the macOS app
cmux ssh -p 2222 cmux@10.10.111.139

# Orca: read the ready contract (pairing URL, version) from the pod log
kubectl -n ade-sandbox logs orca-dev-0 | head -5
```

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
