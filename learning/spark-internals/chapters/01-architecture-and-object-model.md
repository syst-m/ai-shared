# Chapter 1 — Architecture and Object Model

**Scope:** the objects that make up a running Spark application, who creates each one, who owns it, and what its lifetime is. Everything in later chapters is described in terms of these objects, so this chapter is vocabulary first.

**Prerequisites:** you have submitted a Spark job and read a Spark UI once.

---

## 1.1 The layered stack

Spark is often described as "the DataFrame API," but the DataFrame API is a façade over four layers, each with distinct data structures and distinct failure modes:

```
SparkSession / SparkContext          ← session & cluster connection
  DataFrame / Dataset                ← typed/untyped relational API
    LogicalPlan (Catalyst)           ← "what to compute"
      QueryExecution                 ← optimization pipeline state
        SparkPlan (physical RDDs)    ← "how to compute"
          RDD[T]                     ← the execution primitive
            TaskSet / Task           ← units of execution
              Executor               ← where tasks run
```

The critical architectural fact: **DataFrame is a thin wrapper around RDD.** `Dataset[T]` holds a `QueryExecution` and, lazily, the `RDD[T]` produced by compiling the physical plan. When you call `.count()` on a DataFrame, Spark does not have a separate "DataFrame execution engine" — it walks the physical plan, each `SparkPlan` node produces an RDD, and the leaf RDDs are the actual work. All of Spark's execution semantics — task sizing, shuffle, memory, retries — are RDD semantics. This is why an internals primer can be written almost entirely in terms of RDDs even though almost nobody writes RDD code anymore.

**4.x delta:** the RDD API is marked for removal in Spark 5. Spark 4 has been systematically migrating remaining RDD-based internals (notably `ExternalCatalog` and parts of the metastore interaction) to the `Dataset` API. For platform teams this matters because some tooling reaches for `spark.sparkContext` APIs that will stop existing; audit any internal library's use of `SparkContext` methods and prefer `SparkSession` entry points.

## 1.2 Object-by-object

### SparkContext (SC)
- **Created by:** the driver process, at application start (via `SparkSession.builder.getOrCreate()`).
- **Owns:** the connection to the cluster manager (`SchedulerBackend`), the `TaskSchedulerImpl`, the `MapOutputTracker`, the `StatusTracker`, the `AccumulatorV2` registry, the `SparkEnv` (per-JVM singleton holding serialization, metrics, block manager references).
- **Lifetime:** one per JVM (enforced). A second `new SparkContext()` in the same JVM throws. `getOrCreate()` returns the existing one.
- **Why platform teams care:** the SparkContext is the object a *platform* talks to when it isn't running queries — `sc.addJar`, `sc.setJobGroup`, `sc.setCallSite`, `sc.cancelAllJobs`, `sc.getExecutorStorageStatus`. Multi-session behavior (multiple `SparkSession`s sharing one SC vs `spark.sql.session.isolated.buffers` etc.) is governed here. Session-per-user vs session-per-notebook vs session-per-job is a platform architecture decision made at this object.

### SparkSession (SS)
- **Created by:** user code; one "active" per thread via thread-local, plus a global default.
- **Owns:** the `SQLContext`, the `SessionCatalog` (in-memory catalog of temp views and, via delegation, the external metastore), the `ExtensionExecutor` (where SQL extensions — e.g., a platform's custom optimizer rules — are injected), and the `spark.sql.*` config map.
- **Lifetime:** as long as the user wants; `SparkSession.builder.getOrCreate()` returns the default if one exists.
- **Why platform teams care:** `SparkSession.extensions()` is the official injection point for custom analyzer/optimizer rules — this is how a tertiary platform injects policies (row-level security, masking, lineage annotations) into every query without users changing code. The `spark.sql.extensions` config takes a comma-separated list of `SparkSessionExtensions` class names.

### DataFrame / Dataset[T]
- **Created by:** transformations (each op returns a new one) or readers (`spark.read`, `spark.sql`).
- **Owns:** a `QueryExecution` (which caches the logical plan, analyzed plan, optimized plan, physical plan, and the executed plan's RDD) and the schema.
- **Lifetime:** immutable and cheap. A DataFrame is a *plan*, not data. Materialization happens only at actions, and materialization results are not stored in the DataFrame itself (except via caching).
- **Key subtlety:** two DataFrames derived from the same base share the same underlying RDD lineage; caching one does not cache the other unless the cached plan matches. `df.cache()` caches the *current plan's* result — if you cache before a filter and then filter, the filter is not cached.

### LogicalPlan
- **Created by:** the Analyzer (from an unresolved plan built by the parser).
- **Owns:** the relational tree: `Project`, `Filter`, `Join`, `Aggregate`, `Sort`, `Range`, `LocalTableScan`, `Project`, `SubqueryAlias`, and `LogicalRelation`/`DataSourceV2Relation` leaves.
- **Lifetime:** regenerated per query; the analyzed and optimized variants are memoized on `QueryExecution`.
- **Why platform teams care:** the *unresolved* plan is where table names exist as written; after analysis, tables are resolved to `CatalogTable` objects with location, provider, and properties. A lineage tool that wants "which physical paths did this query read" must read the analyzed plan's `CatalogTable.location`, not string-match the SQL.

### QueryExecution
- **Created by:** every action on a DataFrame (one per action).
- **Owns:** the entire compilation pipeline state — `analyzed`, `optimizedPlan`, `sparkPlan`, `executedPlan`, plus the `SQLMetrics` accumulators (rows read, bytes scanned, spill sizes) that the UI and event log display.
- **Lifetime:** per action. This is the object whose `toString` produces the `EXPLAIN` output, and whose metrics become the event-log `SQLQueryMetric`s. **A platform that wants per-query metrics without the History Server reads `df.explain()`/`QueryExecution` in-process, or the event log out-of-process — there is no third source.**
- **Key subtlety:** each action creates a *new* `QueryExecution` and re-runs the full optimization pipeline, even for the same DataFrame. Repeated `.count()` calls re-optimize (cheap) and re-execute (expensive). There is no plan cache across actions (AQE caches *some* results within one query, not across queries).

### SparkPlan (physical plan node)
- **Created by:** the SparkPlanner (cost-based strategy selection over the optimized logical plan).
- **Owns:** the physical operator choice (`SortMergeJoinExec` vs `ShuffledHashJoinExec` vs `BroadcastNestedLoopJoinExec`, `SortAggregateExec` vs `HashAggregateExec`, etc.), expression trees for projections/filters, and the row-level implementation (codegen'd Java/Scala or interpreted).
- **Lifetime:** per action; memoized on QueryExecution.
- **Why platform teams care:** the physical plan is the artifact that explains *why a query was slow*. The logical plan says what was asked; the physical plan says what was done, including the choices CBO/AQE made. Chapter 6 dissects it.

### RDD[T]
- **Created by:** physical plan nodes (each `SparkPlan.doExecute()` returns an RDD), by `spark.read`/`spark.parallelize`, or directly by RDD code.
- **Owns:**
  - **partitions** (`Array[Partition]`): the unit of parallelism; each partition is a slice of input (a file split, a shuffle block range, a range of rows).
  - **dependencies** (`Seq[Dependency[T]]`): the edge list of the DAG. `OneToOneDependency`/`NarrowDependency` (map/filter/union: parent and child partitions align) vs `ShuffleDependency` (group by/join/repartition: all-to-all data movement).
  - **function** (`(Iterator[T], TaskContext) => Iterator[U]`): the compute closure.
  - **transitions**: the serialization boundary — `ShuffleDependency` carries the key ordering, partitioner, serializer, and aggregator that define the shuffle.
- **Lifetime:** the RDD object is immutable and cheap; its *computed* partitions live on executors (in memory if cached, otherwise materialized transiently during a task).
- **Key subtlety:** **partition count is the parallelism.** A DataFrame's RDD partition count at the leaves equals the number of input file splits (not the number of files — a 256 MB Parquet file is one split; six 1 MB files are six tiny splits). This single fact drives the most common performance complaints on fleets: small-file inputs → thousands of tiny tasks → scheduler overhead dominates; one giant file → one task → no parallelism. Platform-side fixes (input coalescing, compaction jobs) exist purely because of this line.

### TaskSet / Task
- **Created by:** DAGScheduler (TaskSet per stage) and the scheduler backend (Tasks per launch).
- **Owns:** TaskSet = the set of tasks for one stage plus their statuses and the job group. Task = one partition's computation: the serialized closure, partition index, task ID, attempt number, and local metrics accumulators.
- **Lifetime:** TaskSets live until the stage completes or is resubmitted. Tasks live per attempt; failed attempts are kept in `TaskSetManager` history (this is where "failed attempts" in the UI come from).
- **Why platform teams care:** task-level metrics (executor run time, GC time, shuffle read/write bytes, spill bytes, peak execution memory) are produced *per task attempt* and aggregated upward. Every Spark metric you will ever chart is an aggregation of these. Chapter 10 covers the plumbing.

### Executor
- **Created by:** the cluster manager (YARN container, Kubernetes pod, Mesos container) at the request of the scheduler backend; **executors do not create themselves** and the driver does not run tasks by default (`spark.driver.memory` exists because the driver *can* run tasks in client mode on YARN; on K8s the driver never runs tasks).
- **Owns:** a thread pool running tasks (`spark.executor.cores`, default 5), one `BlockManager` (local disk + memory for cached blocks and shuffle files), the `MemoryManager` singleton, and the broadcast variable registry.
- **Lifetime:** from launch until killed (dynamic allocation, preemption, eviction, OOM, node loss). Executor loss semantics differ by resource mode — Chapter 9.
- **Key subtlety:** **cores are the concurrency unit and the memory denominator.** `spark.executor.memory` is shared by all `spark.executor.cores` task slots; one task's OOM kills the executor and all its in-flight tasks and cached blocks. The sizing arithmetic is Chapter 7.

### Driver
- **Created by:** `spark-submit` (client or cluster mode; Chapter 9).
- **Owns:** the SparkContext, the DAGScheduler, TaskSchedulerImpl, MapOutputTracker (metadata for every shuffle block: sizes, not contents), StatusTracker, and the event log writer.
- **Key subtlety:** **the driver holds all task metadata.** A 100k-task application puts ~100k task records in driver memory (StatusTracker), and every shuffle's block sizes in MapOutputTracker. Driver OOM on large jobs is almost always this metadata, not the user's collected data. The `spark.ui.*` and event-log retention settings are the usual levers; `spark.driver.memoryOverhead` covers JVM-internal usage.

## 1.3 Ownership map (the one to memorize)

| Object | Created by | Lives in | Lifetime |
|---|---|---|---|
| SparkContext | spark-submit | driver JVM | whole app |
| SparkSession | user code | driver JVM | per user/session |
| DataFrame | user code | driver JVM | per variable (cheap) |
| QueryExecution | each action | driver JVM | per action |
| RDD | physical plan / reader | driver (object) | per plan |
| RDD partitions | tasks | executor mem/disk | per task or cached |
| TaskSet | DAGScheduler | driver | per stage |
| Task | scheduler backend | executor (runs there) | per attempt |
| Executor | cluster manager | worker node | until killed |
| Shuffle blocks | map tasks | executor disk → shuffle service | until app end (3.x) |

## Hands-on

A session, a plan, and the partition-count fact, in ~10 lines:

```python
from pyspark.sql import SparkSession, functions as F

spark = SparkSession.builder.appName("ch01").getOrCreate()   # creates/reuses SparkContext

df = (spark.read.parquet("s3a://warehouse/sales/")           # FileScan parquet leaf
      .where(F.col("status") == "open")                       # narrow Filter, same stage
      .withColumn("amount_usd", F.col("amount") / 100))       # narrow projection

df.explain()            # prints all four plan variants (Ch 5): parsed/analyzed/optimized/physical
df.rdd.getNumPartitions()  # leaf partition count = input file splits — Ch 1's parallelism fact

df.count()   # action #1 → new QueryExecution → job #1 (scan, no shuffle)
df.show(5)   # action #2 → new QueryExecution → job #2 (reads just enough partitions)
```

Things to verify while running it:
- Open the driver UI (`http://<driver>:4040`) → **Jobs** tab: two jobs, one stage each. The `show()` job reads a *subset* of partitions — that's the "cheap action" behavior from 1.2.
- `df.explain()` output vs the UI's SQL tab plan — identical, because both render the same `QueryExecution`.
- On a cluster with `spark.sql.extensions` set, the extensions' injected rules appear in the optimized plan — check a rule name from your platform in the `explain()` output.

Session patterns to try (the platform decision from 1.2):
```bash
# session-per-app (default): one SparkSession per spark-submit
# session-per-user on a shared driver (Spark Connect, 4.x — Ch 11):
spark = SparkSession.builder.remote("sc://gateway.acme.com:15002").getOrCreate()
```

## Self-check
1. You call `df.count()` then `df.show()` on the same uncached DataFrame. How many jobs run, and how many times is Catalyst optimization run? *(Two jobs — count and show are both actions; optimization runs twice, once per QueryExecution.)*
2. A user reports "my DataFrame has 50,000 partitions" from a 50 GB input of 200k small files. Where does that number come from, and what is the first fix? *(Leaf RDD partitions = input splits ≈ one per small file; fix is input compaction or `spark.sql.files.maxPartitionBytes`-driven merging on read.)*
3. Which single object must a platform use to inject a custom optimizer rule into every user query? *(SparkSession via `spark.sql.extensions` / `SparkSession.extensions()`.)*
4. Why does killing one executor kill multiple tasks and invalidate cached data? *(Executors own thread pools running many tasks and a BlockManager holding cached blocks; loss is atomic per executor.)*
