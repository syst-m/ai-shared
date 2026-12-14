# Chapter 2 — The Lifecycle of a Job

**Scope:** everything that happens between `spark-submit app.py` and the application reaching `FINISHED` — submission paths, DAG construction and stage splitting, task scheduling, task launch and execution, status reporting, and teardown. This is the chapter platform teams mine most, because "why is my job queued / stuck / slow to start" questions are answered here and nowhere else.

**Prerequisites:** Chapter 1 (object model).

---

## 2.1 The submission path

`spark-submit` is a Python script that is mostly a **config assembler**: it resolves `--master`, `--deploy-mode`, `spark-*` properties, assembles the JVM command line (`--class`, `--jars`, `--files`, `--archives`, `--conf`), and launches a JVM. Two facts matter operationally:

1. **`spark-submit` does not talk to the cluster manager.** The *driver JVM* does, when `SparkContext` initializes. If spark-submit succeeds but the app never appears in the cluster manager, the failure is in driver JVM startup (Java options, jar shading, main-class errors) — check the driver's stdout, not the RM.
2. **Config precedence** (highest wins): `-D` Java system properties → `--conf` / `-c` → `SPARK_*` environment variables → `spark-defaults.conf` → programmatic `.config()` on the builder is *lowest* among these. A platform that ships `spark-defaults.conf` in the container image is setting fleet-wide policy; a user's `--conf` overrides it; a user's `spark.conf.set` at runtime overrides even that for SQL configs. Debugging "the config didn't apply" is a precedence exercise before it is anything else. **4.x:** `spark-submit` gained `--properties-file` deprecation warnings for some env-var forms; check the 4.x migration notes before fleet-wide rollout.

### Deploy modes
- **client:** driver = the spark-submit process. On YARN the RM sees an app with only executors; the driver lives on the submitting host. Consequence: the submitting host must stay alive for the app's whole life, and driver logs live there. Interactive shells (spark-shell, pyspark) are always client mode.
- **cluster:** spark-submit exits after launching the driver on the cluster (YARN container / K8s pod). The driver's stdout goes to the container log — which is why platforms must ship driver logs somewhere (Chapter 10) or the event log is the only record.

## 2.2 From SparkContext to a running job — the sequence

```
1. SparkContext init
   ├─ SparkEnv created (serializer, metrics, security mgr)
   ├─ MapOutputTracker (driver) / MapOutputTrackerWorker (executor) started
   ├─ StatusTracker created (keeps JobExecution / StageAttempt / TaskInfo records)
   ├─ OutputCommitCoordinator started (3.0+; see Ch. 8)
   ├─ EventLog started (if spark.eventLog.enabled)
   └─ SchedulerBackend created (YARN / K8s / standalone / local)
      └─ TaskSchedulerImpl started; backend requests resources
2. User action (e.g., df.count())
   ├─ QueryExecution compiles plan → RDD chain (Ch. 1, Ch. 5)
   ├─ SparkContext.runJob(...) called by the action
   └─ DAGScheduler.submitMapStage / submitStage
3. DAGScheduler
   ├─ Builds Stage graph (ShuffleDependency = stage boundary; Ch. 3)
   ├─ Waits for parents; submits ready Stage as TaskSet
   └─ TaskSchedulerImpl.resourceOffers → SchedulerBackend
4. SchedulerBackend launches Tasks on executors
5. Executor runs Task → returns result / throws
6. DAGScheduler handles result:
   ├─ success → mark partition done; when stage done → wake children
   ├─ failure → TaskSetManager retry policy (Ch. 8)
   └─ all partitions done → Job finished → StatusTracker + event log
```

### 2.2.1 DAGScheduler: stage splitting rules

The DAGScheduler's only job is to turn an RDD dependency graph into **stages** and run them in order. The rules:

- A **stage** is the maximal set of narrow (1:1) dependencies computable in one pass. Every `ShuffleDependency` ends a stage. So the number of stages in a job = number of shuffles + 1 (per branch; a tree of joins yields a tree of stages).
- **Stage types:** `ShuffleMapStage` (produces shuffle output for children; its tasks are `ShuffleMapTask`s that write shuffle blocks) and `ResultStage` (the final stage; its tasks return results to the driver).
- **Eligibility:** a stage is submitted only when all parent stages have *finished* (not just started). This is the source of the classic "job is 90% done and nothing else is running" pattern: the child stage waits for the *slowest* task of the parent (stragglers block; see Watch box).
- **Job merging:** multiple `runJob` calls that share an unfinished stage get merged into one stage submission. This is why two concurrent actions on the same DataFrame in one thread serialize, and why the UI sometimes shows one stage serving two jobs.
- **Stage retry:** if a shuffle output is lost (executor died after writing it), the DAGScheduler resubmits the *parent* stage to regenerate the lost blocks — not just the missing tasks in 3.x (SPARK-30392 improved this to resubmit only missing partitions in specific cases). Long lineage chains with frequent executor loss can produce **resubmission storms**: every executor death re-runs ancestor stages. This is the operational justification for checkpointing (Ch. 8) and for Liquid Shuffles (Ch. 4, **4.x**).

### 2.2.2 TaskSchedulerImpl and the scheduler backend

`TaskSchedulerImpl` is the broker between stages and resources. Mechanics worth knowing:

- **Resource offers:** the backend (YARN `YarnSchedulerBackend`, K8s `KubernetesSchedulerBackend`, standalone `StandaloneSchedulerBackend`) periodically offers the set of currently-free executor slots. TaskSchedulerImpl's `TaskSetManager` decides which pending tasks to launch against those offers.
- **Locality wait:** for each offer, TaskSetManager searches pending tasks for one whose preferred locations match the offered node. It waits up to `spark.locality.wait` (default `3s`) for a node-local match, then `spark.locality.wait.rack` (default = locality.wait) for rack-local, then launches any task on the offer. For HDFS reads, preferred locations come from block locations via `getPreferredLocations`; **for object-store reads (S3/GCS/ADLS) there are no block locations**, so every task is "anywhere" — locality waits are pure delay on cloud object stores, and platforms often set `spark.locality.wait=0s` for object-store-only workloads.
- **Fairscheduler:** with `spark.scheduler.mode=FIRE` (default FIFO) one job's stages consume all offers. With `FAIR` + pools (`spark.scheduler.mode.allocation` in 4.x, `spark.scheduler.pool` in 3.x via `sc.setLocalProperty`), jobs share offers per pool weights. Multi-tenant platforms almost always run FAIR with per-team pools; the pool config is per-SparkContext, so **pool-based fairness requires one SparkContext per tenant-group** — a core architecture constraint for session-per-user platforms.
- **Task priority:** within a stage, tasks are launched in a priority order influenced by `spark.scheduler.task.priority` (4.x) and by the stage's job group priority (`sc.setJobGroup(..., priority=)`). Platform schedulers that implement "small jobs first" set job-group priorities.

### 2.2.3 Task launch and execution on the executor

1. Backend sends the serialized `Task` (closure + properties + partition) to the executor over netty/RPC.
2. Executor's `TaskRunner`: sets thread context (properties, `TaskContext`), deserializes the closure (broadcast variables are fetched from the driver via the broadcast exchange — see Watch box), runs `run(taskContext, metrics)`.
3. `ShuffleMapTask.run` computes the shuffle write and returns a `MapStatus` (block sizes per reduce partition) to the driver's MapOutputTracker. **Result tasks** return the actual rows (capped by `spark.driver.maxResultSize`, default 2 GB — exceeding it fails the job with the famous "Total size of serialized results of N tasks ... bigger than spark.driver.maxResultSize" error; the fix is almost always "stop collecting big things," not raising the cap).
4. `TaskOutput` (success/failure + metrics) is sent to the driver; StatusTracker records it; event log appends `SparkListenerTaskEnd`.
5. Executor keeps the thread slot until the task returns — **cores are the concurrency ceiling**: a 5-core executor runs exactly 5 tasks; a 6th launch waits. Task count per executor is not elastic.

### 2.2.4 Status reporting and teardown

- Every task end appends to the **event log** (Ch. 10) and updates the **StatusTracker** (drives the live UI).
- When a stage's last task finishes, the DAGScheduler wakes dependent stages; when the last job finishes, the app idles until the next action or exits.
- **Teardown on YARN:** `spark.yarn.submit.waitAppCompletion` (client) makes spark-submit block until the app finishes; cluster mode exits immediately. `spark.yarn.am.waitTime` (300s) is how long the AM waits for executors to register before considering the app failed — a classic "app killed before images pull" cause on K8s-with-YARN hybrids.
- **Teardown on K8s:** driver pod exits → `spark.kubernetes.driver.pod.cleanUp.tryDeleteOnTimeout` / `spark.kubernetes.executor.deleteOnTermination` control pod GC. Zombie Completed pods are a quota problem on busy fleets (Ch. 9).

## 2.3 Watch boxes

**"Job queued but not running"** — ranked causes: (1) queue capacity / dynamic allocation minExecutors=0 with slow executor launch; (2) on YARN: queue max cores/memory hit — check RM, not Spark; (3) K8s: pod pending (insufficient CPU/mem, image pull); (4) driver-side: DAGScheduler single-threaded event loop saturated by huge stage counts (10k+ stages) — check driver GC logs; (5) `spark.locality.wait` inflating launch latency on object stores.

**"Stage 3 of 5 stuck at 99%"** — straggler tasks. Causes: data skew (one partition huge — check task duration distribution and shuffle read sizes per task), slow node (disk/GC), or speculative execution disabled (`spark.speculation=false` default). Fix ladder: enable speculation with care (`spark.speculation.quantile=0.75`, `spark.speculation.multiplier=1.5`), fix skew (Ch. 4/6), AQE skew join (Ch. 5).

**"Job fails with maxResultSize"** — a collect()/take()/toPandas() on a large frame. The cap is per-driver across all live results; raising it trades driver OOM risk. The correct fix is the pattern: write to disk / use `toLocalIterator` / aggregate first.

**"App restarts executors repeatedly"** — executor OOM (Ch. 7 sizing), preemption (YARN capacity), K8s eviction (node pressure), or `spark.executor.heartbeatInterval` vs `spark.network.timeout` mismatch (default 10s/120s) on loaded executors.

## Hands-on

The submission path, both platforms:

```bash
# YARN, cluster mode — the production pattern (Ch 2.1)
spark-submit --master yarn --deploy-mode cluster \
  --conf spark.executor.instances=20 \
  --conf spark.executor.memoryOverhead=1g \
  --conf spark.eventLog.enabled=true \
  --class com.acme.EtlJob target/etl-1.0.jar

# Kubernetes, native spark-submit
spark-submit --master k8s://https://k8s.acme.com:6443 \
  --deploy-mode cluster \
  --conf spark.kubernetes.container.image=acme/spark:3.5.3 \
  --conf spark.kubernetes.authenticate.driver.serviceAccountName=spark \
  --conf spark.executor.instances=10 \
  local:///opt/spark/jobs/etl-1.0.jar
```

Watching the sequence from 2.2 live — driver REST is the fastest instrument:

```bash
curl -s localhost:4040/api/v1/applications | jq '.[0].id'      # app id
curl -s localhost:4040/api/v1/applications/<APP>/jobs | \
  jq '.[] | {jobId, status, numStages, submissionTime}'        # job queue state
curl -s localhost:4040/api/v1/applications/<APP>/stages | \
  jq '.[] | {stageId, status, numTasks, numActiveTasks, numFailedTasks}'
curl -s localhost:4040/api/v1/applications/<APP>/environment | \
  jq '.sparkProperties'   # the EFFECTIVE config — Ch 2.1 precedence resolved
```

Sample `jobs` entry and how to read it:

```json
{"jobId": 3, "status": "RUNNING", "numStages": 1,
 "stageIds": [2], "submissionTime": "2026-12-14T18:02:11.4Z",
 "jobGroup": "etl.daily", "description": "count at SalesAgg.scala:44"}
```

`jobGroup` comes from `sc.setJobGroup(...)` (Ch 1) — orchestrators tag it to trace their apps; `description` is the call site of the action that triggered it. The `stages` entry's `numActiveTasks` vs `numCompleteTasks` is the straggler detector from the Watch boxes.

## Self-check
1. A job has 3 joins in a chain. How many stages, and why? *(4 — each ShuffleDependency ends a stage; 3 joins = 3 shuffles + the final result stage. Broadcast joins add no shuffle and thus no stage.)*
2. Why does a job on S3-only input still show a 3-second delay before the first task launches, and what config removes it? *(Locality wait for node/rack-local offers that can never exist for object-store reads; set `spark.locality.wait=0s`.)*
3. An executor with 4 cores runs 4 tasks; a 5th task is pending. Which component enforces this and where is the config? *(SchedulerBackend slot accounting; `spark.executor.cores`.)*
4. Where does a cluster-mode YARN app's driver stdout go, and what must a platform do to keep it? *(YARN container logs (log aggregation if enabled); platforms ship driver logs to object store or rely on the event log.)*
5. Why does killing an executor mid-shuffle cause *ancestor* stage re-execution, and what two mechanisms bound this? *(Lost shuffle blocks must be regenerated; checkpointing truncates lineage; 4.x Liquid Shuffles make shuffle data durable independent of executor life.)*
