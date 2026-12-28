# Chapter 9 — Deployment, Kubernetes, and Sizing

**Scope:** the deployment topologies (standalone, YARN, Kubernetes), the resource-scheduling math each one imposes, the Kubernetes-specific mechanics that dominate modern Spark operations, dynamic allocation and its shuffle coupling, and the sizing decisions a platform team owns.

**Prerequisites:** Chapters 1–2, 7.

---

## 9.1 The three resource managers

| | Standalone | YARN | Kubernetes |
|---|---|---|---|
| **Executor launch** | Master spawns in agent JVMs | RM container (AM per app) | Driver pod creates executor pods |
| **Deploy modes** | client/cluster | client/cluster | **cluster only** (driver is always a pod) |
| **Queue model** | none (FIFO per app) | hierarchical queues, ACLs | namespaces + resource quotas (+ YARN-style queues via `spark.yarn.queue` n/a) |
| **Dynamic alloc** | yes (3.x+) | yes (ESS required) | yes (3.2+; **4.x** improved) |
| **Elasticity** | poor (agents are static JVMs) | good | **best** (per-pod sizing, bin-packing via scheduler) |
| **Where platforms are going** | legacy | legacy-on-the-way-out | default for new platforms |

**The architectural fact for platform teams:** on YARN, each app runs an **ApplicationMaster** (the driver in cluster mode) that negotiates with the RM; queue capacity is the tenancy boundary. On K8s, the **driver pod is the app**, the `spark-operator` (or spark-submit's native K8s path) creates executor pods via the K8s API, and **namespaces + ResourceQuota** are the tenancy boundary. Everything about multi-tenancy on K8s — quotas, pod budgets, priority classes, image registries, network policies — is K8s platform work that Spark inherits and documents poorly.

## 9.2 Kubernetes mechanics (the parts that bite)

- **Driver pod:** created by the operator/spark-submit; runs the driver JVM; `spark.kubernetes.driver.*` (labels, annotations, serviceAccount, secrets, imagePullSecrets). The driver **never runs tasks** on K8s (Ch. 1) — its sizing is pure metadata + broadcast + collect memory (Ch. 2's maxResultSize).
- **Executor pods:** created per `spark.executor.instances` (static) or by dynamic allocation. `spark.kubernetes.executor.podNamePrefix`, `spark.kubernetes.executor.deleteOnTermination` (default true — completed pods vanish; set false for postmortem forensics), `spark.kubernetes.driver.pod.cleanUp.*`.
- **Pod templates** (`spark.kubernetes.driver.podTemplateFile` / `spark.kubernetes.executor.podTemplateFile`, 3.1+): the *only* supported way to set per-pod CPU/memory limits, tolerations, affinity, sidecars, volumes. The `--conf spark.executor.memory` maps to the container **request**; limits come from the template (`spark.kubernetes.executor.*` memory limits). **The request≠limit trap:** if limits > requests, CPU throttling (cgroup CFS) silently strangles executors — the "executor at 40% CPU but tasks slow" pattern (Ch. 7's throttling metric).
- **Volumes for scratch:** `spark.local.dir` on K8s = `spark.kubernetes.executor.volumes.*` — `emptyDir` (node disk, size-limited by `sizeLimit` — **shuffle/spill fills it and the pod gets evicted**), `hostPath` (fast, node-pinned), or PVCs (slow to provision, per-pod PVCs via `spark.kubernetes.executor.volumes.persistentVolumeClaim.*` templates). Shuffle/spill sizing (Ch. 7) becomes a **volume sizeLimit** decision here; the default emptyDir (node's kubelet limit) is the usual failure.
- **Sidecars:** the **external shuffle service** on K8s runs as a DaemonSet (`spark.shuffle.service.enabled=true` + the K8s ESS sidecar image) — required for dynamic allocation in 3.x; **4.x** push-based/liquid shuffles (Ch. 4) reduce the sidecar's role. Other standard sidecars: log shippers (Fluent Bit), Istio/ambient mesh (watch: mesh sidecars + Spark's netty shuffle = latency tax; platforms exclude Spark pods from meshes).
- **Networking:** driver↔executor RPC on `spark.driver.port`/`spark.blockManager.port` (default range 4096:65536 — NetworkPolicy must allow it); executor↔ESS on 7337; broadcast fetches; on K8s these are pod-to-pod — NetworkPolicies, NetworkPolicies, NetworkPolicies (the #1 "works in namespace A, fails in B" cause).
- **The operator:** `spark-operator` (Kubeshop) vs raw `spark-submit --master k8s://`: the operator adds `SparkApplication` CRD (app lifecycle, scheduling, history-server integration, UI service), image build tooling (`spark-operator controller` image builder), and multi-cluster submission. Raw spark-submit gives you the pods but no CRD lifecycle. Platforms standardize on the operator; the CRD's `spec` is a 1:1 mirror of spark-submit flags — a platform's "app template" is a CRD template.

## 9.3 Dynamic allocation (DA) — the mechanics and the shuffle coupling

`spark.dynamicAllocation.enabled=true`: the scheduler requests executors to match pending tasks (minExecutors/maxExecutors/initialExecutors), and releases idle executors after `spark.dynamicAllocation.executorIdleTimeout` (60s).

The coupling that matters: **an executor with live shuffle data cannot be released** (3.x) — its shuffle blocks must survive until consumers fetch them. So DA's release logic consults MapOutputTracker (Ch. 4): executors holding shuffle output for unfinished stages are kept. Consequences:
- **DA without ESS on YARN** = executors with shuffle data are pinned → maxExecutors effectively inflated by every unfinished stage's footprint. **ESS (3.x) or liquid shuffles (4.x) free them.**
- **DA + AQE:** AQE's coalescing reduces partition counts, which reduces the number of executors needed to hold shuffle data — the two features interact favorably.
- **DA + streaming:** streaming apps hold shuffle data across micro-batches → executors pinned → DA effectively disabled; set `spark.dynamicAllocation.cachedExecutorIdleTimeout` or run streaming with static allocation.
- **DA on K8s:** executor pods are created/deleted per the same logic; pod churn (image pull, scheduling latency) makes DA feel slow — image pre-pull (DaemonSet) or `imagePullPolicy=IfNotPresent` on cached nodes is the fix. **4.x** reworked DA's executor selection (SPARK-51115 lineage) — check release notes before upgrading a DA-heavy fleet.

## 9.4 Sizing decisions a platform owns (not the user)

The platform sets fleet policy via `spark-defaults.conf`/pod templates; users override per-app. The decision list:
1. **Executor shape** (Ch. 7.5): cores 4–5, memory 4–8 GB/core, heap ≤ 31 GB.
2. **Deploy mode policy:** cluster-only on YARN (client mode leaks drivers onto submit hosts); K8s is cluster-only by construction.
3. **Queue/namespace tenancy:** per-team YARN queues or K8s namespaces with ResourceQuota sized to team contracts.
4. **Image strategy:** base Spark image per version (pinned digest), user-code-as-mount vs user-code-baked (the `spark.kubernetes.file.upload.path` / `spark.yarn.isPython` tradeoffs), registry GC policy.
5. **DA policy:** on for batch, off for streaming; maxExecutors per queue = quota ÷ executor size.
6. **Shuffle infra:** ESS DaemonSet sizing (disk! Ch. 4), or 4.x liquid shuffles on object store.
7. **Event log + history server** (Ch. 10) — non-optional for a platform.
8. **GC/JVM flags:** fleet-wide `spark.executor.extraJavaOptions` (Ch. 7.4), the 4.x `--add-opens` table.

## Hands-on

**Pod template + submit** (9.2) — the pair a platform team ships per app profile:

```yaml
# exec-template.yaml
apiVersion: v1
kind: Pod
spec:
  containers:
    - name: spark-kubernetes-executor        # exact name required (9.2)
      resources:
        requests: {cpu: "2", memory: 8Gi}    # matches --executor-cores 2 --executor-memory 8g
        limits:   {cpu: "4", memory: 9216Mi} # 8g + 10% overhead — the pod must fit the whole budget
  nodeSelector: {workload: spark}
  tolerations: [{key: spark, operator: Exists}]
```

```bash
spark-submit --master k8s://https://k8s.acme.com:6443 --deploy-mode cluster \
  --conf spark.kubernetes.container.image.digest=sha256:... \   # pin digests, not tags (9.4)
  --conf spark.kubernetes.driver.podTemplateFile=driver-template.yaml \
  --conf spark.kubernetes.executor.podTemplateFile=exec-template.yaml \
  --conf spark.kubernetes.executor.deleteOnTermination=true \
  --conf spark.dynamicAllocation.enabled=true \
  --conf spark.dynamicAllocation.minExecutors=2 \
  --conf spark.dynamicAllocation.maxExecutors=50 \
  --conf spark.shuffle.service.enabled=true \                    # DA on K8s needs ESS (or liquid shuffles, 4.1+)
  local:///opt/spark/jobs/app.jar
```

**The DA↔shuffle check** (9.3): `spark.dynamicAllocation.enabled=true` with `spark.shuffle.service.enabled=false` on 3.5 = executors reaped while their shuffle output is still needed = fetch failures (Ch 4.4). On 4.1+ with Liquid Shuffles the coupling disappears — shuffle state lives in storage, not on executor pods.

## Self-check
1. Why can't an executor with live shuffle data be released by DA in 3.x, and what two things fix it? *(Its shuffle blocks must survive until consumers fetch them; ESS (3.x) or Liquid Shuffles (4.x) decouple data from executor.)*
2. Executor pods show CPU throttling at 40% utilization. The template sets requests=2, limits=4. Fix? *(Set limits=requests (or remove limit) — CFS throttling from limit>request; Ch. 9.2.)*
3. Shuffle fills the executor's emptyDir and the pod is evicted. Which config sizes the volume? *(spark.kubernetes.executor.volumes...sizeLimit / volume spec; Ch. 9.2.)*
4. Why is the driver's memory sizing on K8s different from an executor's? *(Driver runs no tasks; its memory is metadata + broadcast + collect (Ch. 1/2) — size from task count and collect patterns, not cores.)*
5. What does the spark-operator add over raw spark-submit on K8s? *(SparkApplication CRD lifecycle, scheduling, UI services, image tooling; raw submit gives pods but no lifecycle management.)*
