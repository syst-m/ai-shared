# Chapter 8 — Fault Tolerance and the Write Path

**Scope:** how Spark recovers from failures (lineage, checkpointing, retry semantics, the commit protocol), and how data actually lands on storage — the FileSource V1 write protocol, the S3 two-phase-commit problem, and the V2 Data Sources API that replaced it.

**Prerequisites:** Chapters 1–4.

---

## 8.1 The fault-tolerance model in one sentence

Spark has **no replication for in-flight computation**: it recovers by *recomputation from lineage* — every RDD knows its parents and the function that derives it, so a lost partition is rebuilt by re-running its task, recursively up the lineage if ancestors are also gone.

### What gets retried, by whom
| Failure | Handler | Mechanism |
|---|---|---|
| Task fails (exception, OOM-kill of task) | `TaskSetManager` | retry on another executor, up to `spark.task.maxFailures` (4) attempts per task; attempts are spread across executors (a node poisoning itself is discovered by attrition) |
| Executor dies | `TaskSchedulerImpl` + DAGScheduler | all in-flight tasks on it are rescheduled (attempts consumed); **cached blocks and shuffle outputs on it are lost** → ancestor shuffle stages resubmitted to regenerate blocks (Ch. 2) |
| Node lost (YARN container preempted, K8s pod evicted) | scheduler backend | same as executor death; `spark.scheduler.blacklist.*` (3.x) / excludeOnFailure (4.x) park bad nodes |
| Stage fails (task exhausts attempts) | DAGScheduler | the *job* fails; if the stage is a shuffle stage, ancestors may be recomputed when a child needs their output |
| Driver dies | **nothing** (in-JVM state is gone) | YARN AM restart (`spark.yarn.maxAppAttempts`, default 1) re-runs the *whole app*; K8s driver pod restart (restartPolicy) re-runs the app; **4.x** driver-side fault tolerance via **Spark Connect + durable session state** is the architectural answer |
| Shuffle output lost | DAGScheduler | resubmit producing stage (bounded by checkpointing / **4.x** Liquid Shuffles, Ch. 4) |

### Lineage and checkpointing
- **Lineage** = the RDD dependency graph (Ch. 1). Long lineage (iterative ML: 1000 iterations of `reduceByKey`) means a single failure recomputes thousands of tasks.
- **`rdd.checkpoint()`** truncates lineage: materializes the RDD to storage (checkpoint dir on HDFS/object store) and *forgets* its parents. Cost: a full write + the loss of in-memory caching benefits (checkpoint writes are serialized to reliable storage, not memory).
- **`localCheckpoint(eager)`** — materializes to *executor-local* storage (not reliable — an executor loss loses it), cheaper; `eager=true` materializes immediately instead of at first action.
- **`df.checkpoint()` / `df.localCheckpoint()`** (3.x): DataFrame wrappers; **4.x** deprecates RDD checkpointing in favor of DataFrame checkpointing (same machinery, `Dataset` API).
- **When to checkpoint:** iterative jobs (>~50 stages deep), jobs with chronic executor loss, and jobs whose driver metadata is exploding. The modern alternative for the shuffle-loss half of the problem is Liquid Shuffles (4.x, Ch. 4) — checkpointing remains the answer for the *compute* half.

## 8.2 The write path — FileSource V1 (the one everyone runs)

`df.write.parquet(path)` on the V1 path (`InsertIntoHadoopFsRelationCommand`) executes the **Hadoop FileOutputCommitter protocol**, and its details are the source of the most common platform-level data-correctness incidents:

1. **Task writes:** each task writes its output to a **task staging directory** (`_temporary/<taskAttemptId>` style paths), not the final location.
2. **Task commit:** on success, the task's staging files are moved/renamed into the job's staging area (`_temporary/...` → per-task final names). The driver's **`OutputCommitCoordinator`** (3.0+, SPARK-27314) arbitrates: exactly one attempt per task may commit (fixes the classic "task succeeded twice → duplicate files" bug from speculative execution + lost task results).
3. **Job commit:** after *all* tasks succeed, the driver moves the whole staging tree to the final output directory (`_temporary` → final), then deletes `_temporary`.
4. **The failure mode:** if the job commit's move fails partway (object stores: rename = copy+delete, slow and non-atomic at scale), you get **partial writes** — some partitions present, some missing, and a `_temporary` dir littering the table. On S3, a 10k-file move at job commit takes minutes and can fail after 60% success. This is the **S3 two-phase-commit problem**: Spark's commit protocol needs atomic multi-file rename; S3 doesn't have it.
   - **Fixes ranked:** (a) table formats with manifest commits — Delta/Iceberg write files then commit a *single* metadata pointer (atomic on S3 via conditional put / DynamoDB / metastore) — this is why "use Delta on S3" is platform doctrine; (b) **S3A magic committer** (`spark.sql.sources.commitProtocolClass=...MagicCommitProtocol`, part of Hadoop-AWS 3.3+) — stages via multipart-upload and commits without renames; (c) **4.x** `spark.sql.sources.commitProtocolClass` consolidation and the V2 write path (below) make the committer a connector concern, not a global one.
5. **Save modes:** `Append`/`Overwrite`/`ErrorIfExists`/`Ignore` — `Overwrite` on a partitioned table with dynamic partition overwrite (`spark.sql.sources.partitionOverwriteMode=DYNAMIC`, default **STATIC**!) deletes *all* partitions then rewrites, vs dynamic which replaces only touched partitions. The STATIC default has destroyed more production tables than any other single default in Spark. Platforms set DYNAMIC fleet-wide.

## 8.3 The V2 Data Sources API (the replacement)

`DataSourceV2` (`spark.sql.sources.catalog` / `spark.sql.catalog.*`) rewrites the read/write contracts:
- **Read:** `ScanBuilder` negotiates *pushdowns* with the connector (filters, projections, limits, aggregations, **4.x** `SupportsPushDownVariantPushDownAndSplitSize` and friends) — the connector decides what it can do, not Spark guessing.
- **Write:** `WriteBuilder` → `TableProvider`/`StagedTable`/`StagingTableCapture`: the **connector owns the commit protocol** (`TableCommit`), so Delta/Iceberg commit atomically via their own metadata layer; the FileOutputCommitter dance becomes one implementation among many.
- **Why platforms care:** every modern table format (Delta, Iceberg, Hudi) and every serious connector (JDBC, BigQuery, Kafka) is V2. Custom formats written for V1 need porting; `spark.sql.catalog.spark_catalog` swap (e.g., to Iceberg's `SparkCatalog`) changes resolution for *all* tables — a platform-wide blast radius, not a per-query one.
- **4.x:** V1 sources are deprecated (the `FileSource` path remains for plain files); new APIs land V2-only. Audit internal connector usage now.

## 8.4 Streaming writes and exactly-once

Structured Streaming's write path adds the **offset log** (`_spark_metadata` / checkpoint dir): each micro-batch's output files are recorded in a log before being visible; a replayed batch detects its offset already committed and skips re-write — this is the *actual* exactly-once mechanism (idempotent replay via metadata), not a distributed transaction. **4.x** streaming planner changes (Ch. 3) alter the per-batch execution; the offset-log contract is stable.

## Hands-on

**The V1 write protocol** (8.2) — the staging dance, on a small table:

```python
df.write.mode("overwrite").format("parquet").save("/tmp/out")
# ls /tmp/out: part-*.parquet only — no _SUCCESS marker (removed in 2.4; tools that
# glob for it break on 3.x/4.x — a classic tertiary-platform bug)
df.write.mode("append").format("parquet").save("/tmp/out")   # adds files, no rewrite
```

**The S3 commit problem** (8.3): the same write to `s3a://` on 3.5 renames every file into place — list-before-rename on S3A is slow and non-atomic. The 3.5+ fix:

```properties
spark.sql.sources.directoryAllocationPolicy.enabled=true   # SPARK-52752: allocate directories, not per-file renames
```

**The V2 write path** (8.4) — the atomic path table formats give you:

```python
df.writeTo("iceberg_catalog.sales.sales").overwrite(...)   # snapshot replace: zero file renames,
                                                            # atomic, and the table IS the metadata
```

**Checkpointing** (8.1):

```python
spark.sparkContext.setCheckpointDir("hdfs:///checkpoints")
clean = raw.rdd.map(normalize).checkpoint()   # eager job writes the RDD; lineage cut here
# 4.x: RDDs are maintenance-mode (Ch 1) — the DataFrame equivalent is cache() or writing a table
```

## Self-check
1. A task fails 3 times on 3 different executors; the 4th attempt succeeds. What config allowed this, and what does the UI show? *(spark.task.maxFailures=4; UI shows 3 failed attempts + 1 success in the stage's task table.)*
2. Why does `Overwrite` on a partitioned table sometimes delete partitions the query didn't touch? *(STATIC partitionOverwriteMode (default) drops all partitions; set DYNAMIC.)*
3. Name the two mechanisms that make S3 writes safe, and the one that makes them atomic. *(Task staging + OutputCommitCoordinator (single-commit-per-task); table formats' single-pointer commit (Delta/Iceberg) or S3A magic committer provide atomicity.)*
4. What does `rdd.checkpoint()` trade? *(Full materialization write + loss of in-memory cache benefits, in exchange for truncated lineage (bounded recomputation).)*
5. Driver dies on YARN with `spark.yarn.maxAppAttempts=1`. What happens? *(App fails; no AM restart; the whole app must be resubmitted — in-JVM state (StatusTracker, MapOutputTracker, cached RDDs) is unrecoverable.)*
