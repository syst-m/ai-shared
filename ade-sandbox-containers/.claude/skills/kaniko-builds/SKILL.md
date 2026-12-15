---
name: kaniko-builds
description: Build and publish container images from *inside* the sandbox (cmux-dev / orca-dev) using kaniko via the k8s API — no docker, no buildx, no daemon, nothing installed in the pod. Use for "build this Dockerfile", "containerize this project", "build and push an image from the dev container", "can I build docker images in here?", or to validate a Dockerfile the sandbox just wrote. Built images default to the local registry at `10.10.111.134:5000`. Not for rebuilding the sandbox's *own* images from the laptop — that's `ade-sandbox-deploy` / `ade-sandbox-update-rollout`.
---

# kaniko builds from inside the sandbox

**The sandbox has no container runtime, and needs none.** There is no `docker`,
`buildx`, `podman`, `buildah` or `skopeo` in the cmux image. The way to build an
image from here is to ask the cluster to build it: kaniko is a *build-as-a-pod*
tool — you create a Job through the k8s API, kaniko builds the image inside that
pod and pushes it to a registry, and you read the outcome with `kubectl logs`.
The only capability required is RBAC to create pods, which the sandbox has (see
`k8s/rbac.yaml`: full control in every namespace except kube-system).

This is the no-Docker-in-Docker answer. DinD means running `dockerd` inside the
container, which needs `--privileged`; kaniko builds without a daemon at all.

## Defaults — use these unless told otherwise

| Thing | Default | Why |
|---|---|---|
| **Registry** | `10.10.111.134:5000` | The cluster's local registry. Plain HTTP, **no auth** (`GET /v2/` → `200`), so no credentials Secret is needed. |
| **Image ref** | `10.10.111.134:5000/<project>:<tag>` | Every built image lands here, and every image started later is referenced from here. |
| **Namespace for the Job** | `ade-sandbox` | The sandbox's own namespace. Any of the 24 non-kube-system namespaces works — the RBAC covers them all. |
| **Executor image** | `gcr.io/kaniko-project/executor:v1.24.0` | Pin the tag. The kaniko docs use `:latest`; pinning keeps a rebuild reproducible. Not mirrored in the local registry, so the node pulls it from gcr.io. |
| **Platform** | the pod's arch (`linux/amd64` here) | kaniko is single-platform. It cannot produce the multi-arch manifest that `docker buildx --platform linux/amd64,linux/arm64` produces on the laptop. |

## Why not docker / buildx in here

- The k3s nodes run **containerd, not docker** — there is no `/var/run/docker.sock`
  to mount in. The node socket is `/run/k3s/containerd/containerd.sock`, and
  mounting that hands the pod node-level runtime access, a far larger grant than
  a dev sandbox should hold.
- The pod is `runAsNonRoot: true`, uid 1000 — `dockerd` wants `--privileged`.
- Rootless alternatives exist (`buildah`, `podman`, `img`) but each means baking a
  new binary into the image and rebuilding it. kaniko needs **zero** image changes:
  it is pure kubectl, which the pod already has.

## The recipe

### 1. Pick a build context

Three ways to get files to kaniko, in order of preference:

| Context | `--context` value | Use when |
|---|---|---|
| **git** | `git://github.com/org/repo.git#refs/heads/main` | The code is pushed. kaniko clones it itself — no volume, no node constraint. Private repo: `git://TOKEN@github.com/org/repo.git#refs/heads/main`, or `GIT_USERNAME`/`GIT_PASSWORD` env vars on the container. |
| **a PVC** | `dir:///workspace/<subdir>` + mount the PVC | The code is in this sandbox's `~/workspace`. See the RWO note below. |
| **a tarball** | `tar://https://host/ctx.tgz` | An arbitrary local directory that isn't pushed anywhere. |

**The RWO constraint when building from `~/workspace`.** `workspace-cmux-dev-0`
is `ReadWriteOnce`, so it can only be mounted by pods on the node it is attached
to — the node `cmux-dev-0` runs on. Discover it and pin the kaniko pod there:

```sh
NODE=$(kubectl -n ade-sandbox get pod cmux-dev-0 -o jsonpath='{.spec.nodeName}')
```

Put `nodeName: "$NODE"` in the pod spec. Without it the scheduler moves the kaniko
pod to another node and the volume cannot attach; the pod sits in `ContainerCreating`
and times out. (The git context sidesteps this entirely, which is why it is the
default.)

### 2. Create the Job

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  # Name it after what you built, not `kaniko-build` — repeated builds with one
  # name collide, and a Job is immutable (editing its spec needs delete + recreate).
  name: kaniko-<project>
  namespace: ade-sandbox
  labels:
    app.kubernetes.io/part-of: ade-sandbox
spec:
  backoffLimit: 0          # a failed Dockerfile should not retry-loop
  activeDeadlineSeconds: 1800
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: ade-sandbox
    spec:
      restartPolicy: Never  # required by Job
      # nodeName: um760-1  # uncomment ONLY when mounting the workspace PVC
      containers:
        - name: kaniko
          image: gcr.io/kaniko-project/executor:v1.24.0
          args:
            - --context=git://github.com/org/repo.git#refs/heads/main
            - --dockerfile=Dockerfile            # path relative to the context
            - --destination=10.10.111.134:5000/<project>:<tag>
            - --insecure                         # registry is plain HTTP
            - --insecure-pull                    # ...also for pulling the base image
            - --cache=true
            - --cache-repo=10.10.111.134:5000/<project>/cache
            # - --no-push                        # build-only: validates a Dockerfile
            #   without publishing it. Use this first when testing someone's Dockerfile.
          resources:
            requests: { cpu: 500m, memory: 1Gi }
            limits:   { cpu: "2",  memory: 2Gi }
          # No docker-config Secret: the registry needs no auth. A
          # /kaniko/.docker/config.json is only needed for credentialed registries.
```

Apply, then watch and read:

```sh
kubectl -n ade-sandbox wait --for=condition=complete job/kaniko-<project> --timeout=900s
kubectl -n ade-sandbox logs job/kaniko-<project> | tail -40   # one line per layer
```

`wait` blocks until the Job finishes; on a failure, `kubectl logs` carries the
failing `RUN` step. Add `--verbosity=debug` to the args when the log is not
specific enough.

### 3. Verify the push actually landed

Do not trust a green Job alone — verify the manifest exists in the registry:

```sh
REPO=<project>; TAG=<tag>
curl -s -o /dev/null -w '%{http_code} %{header_json}\n' \
  -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
  "http://10.10.111.134:5000/v2/$REPO/manifests/$TAG"
# the digest the registry reports:
curl -sI -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
  "http://10.10.111.134:5000/v2/$REPO/manifests/$TAG" | grep -i docker-content-digest
```

`200` plus a `Docker-Content-Digest` is proof. This check exists because of a known
failure in this registry: its in-memory blob-descriptor cache can report a blob as
present when the bytes are gone, so a push can exit 0 having uploaded nothing. The
full write-up is in `k8s/README.md` → "If a push silently uploads nothing".

### 4. Clean up

```sh
kubectl -n ade-sandbox delete job kaniko-<project>
```

Completed Jobs keep their pods and logs around; delete them or the namespace fills
with one pod per build.

## The flags that actually matter

- **`--insecure` vs `--skip-tls-verify`** — these are not interchangeable.
  `10.10.111.134:5000` speaks plain HTTP, so the correct flag is `--insecure`
  (push) / `--insecure-pull` (pull). `--skip-tls-verify` is for a registry that
  *does* speak TLS with an untrusted certificate; using it against an HTTP registry
  still fails, because kaniko attempts an HTTPS handshake that never answers. The
  per-registry forms are `--insecure-registry 10.10.111.134:5000` and
  `--skip-tls-verify-registry <name>`, which are preferable once a pod talks to more
  than one registry.
- **`--destination`** is required to push. Omit pushing entirely with `--no-push`
  to validate a Dockerfile without publishing (cache layers still push unless
  `--no-push-cache` is also set).
- **`--dockerfile`** is a path *relative to the context* — `Dockerfile`, or
  `docker/Dockerfile.prod` for a non-root one.
- **`--cache=true` + `--cache-repo`** — without these every build is cold and
  rebuilds every layer. The cache repo is inferred from `--destination` if omitted;
  setting it explicitly keeps cache in the local registry.
- **`--tar-path=<path>`** saves the built image as a tarball instead of (or
  alongside) pushing — the closest thing here to `docker save`. There is no
  `--tar-build` flag.

## Limits, stated plainly

- **Single-platform.** kaniko builds for the arch it runs on (`linux/amd64` in this
  cluster). Multi-arch images still require buildx with qemu on the laptop, as
  `ade-sandbox-deploy` does.
- **No `docker run`.** To start a built image, create a pod from it and read its
  logs — there is no local runtime to exec it in.
- **kaniko executes `RUN` instructions by running them in the image rootfs**, which
  differs subtly from BuildKit in places (some `RUN --mount=type=cache` forms,
  `COPY --link`). A Dockerfile that builds with buildx can occasionally fail under
  kaniko; that is usually a kaniko limitation, not a bug in the Dockerfile.
- **Build time is cluster-scheduled.** Queue + schedule + pull the executor image
  before any build work starts, so a build that takes 30s of compile can take
  minutes end to end. Use `--wait` timeouts generously.

## Related

- `ade-sandbox-deploy` / `ade-sandbox-update-rollout` — building the sandbox's own
  images on the laptop with buildx (multi-arch), then rolling them out.
- `k8s/rbac.yaml` — where the sandbox's ability to create these Jobs comes from.
- `k8s/README.md` — registry details, including the blob-descriptor cache failure.
