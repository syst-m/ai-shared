# Chapter 4 — Shuffle

**Scope:** the mechanism that makes wide transformations possible, the single largest source of Spark's performance and reliability behavior, and the component a platform team is most likely to operate directly (external shuffle services, ESS ports, shuffle disks).

**Prerequisites:** Chapters 2–3.

---

## 4.1 What shuffle is

A shuffle is the all-to-all redistribution of records between stages so that the right rows end up together. Concretely, for a `ShuffleDependency`:

1. **Map side:** every task of the parent stage writes its output records, partitioned by the dependency's `Partitioner`, into per-reduce-partition buffers on local disk.
2. **Metadata:** each map task reports its `MapStatus` — the byte size of each of its `R` output blocks — to the driver's **MapOutputTracker**.
3. **Reduce side:** every task of the child stage learns (from MapOutputTracker) which byte ranges to fetch from which executors, pulls them over the network, and merges them.

Everything else in this chapter is variation on those three steps.

## 4.2 Hash shuffle (≤1.2, historical) and why it died

`HashShuffleDependency` (1.x default): each map task opened **one open file per reduce partition** — M×R open file descriptors. 1,000 mappers × 1,000 reducers = 1M files per stage; on a real cluster this meant millions of open FDs, random writes thrashing disks, and gigabytes of tiny files. Kept only as `spark.shuffle.manager=hash` for regression parity; know it exists because old tuning guides still reference it.

## 4.3 Sort-based shuffle (1.2–3.x default) — the modern baseline

`SortShuffleManager` (default since 1.2, and the only JVM shuffle manager in 3.5) changed the file layout:

- Each map task writes **one data file + one index file** for all its outputs. Records are collected in per-partition in-memory buffers (`spark.shuffle.sort.initialBufferSize`=4096, `spark.shuffle.sort.fileBufferSize`=3 MB write buffer), serialized, and spilled to the single file as sorted (partition_id, record) runs; the index file records the byte offset of each reduce partition's start.
- **Three code paths** (the internals interview question):
  1. **Serialized shuffle** (fast path): when `numPartitions ≤ spark.shuffle.sort.bypassMergeThreshold` (200) *and* no map-side aggregation and no ordering requirement — skip sorting entirely; write one segment per partition, build the index. Cheapest path; most SQL shuffles with AQE take it.
  2. **Sorted merge path:** with aggregation/ordering, records are inserted into a `PartitionedPairCollection` (per-partition, sorted by key), spilled in sorted runs, and the runs are merged at write time.
  3. **bypassMergeThreshold** exists because sorting 200 partitions' worth of data costs more than the old hash approach's file overhead at small scale.
- **Compression:** shuffle writes are compressed with `spark.io.compression.codec` (default **lz4**; zstd available and often 20–40% smaller for ~2× CPU — `spark.sql.shuffle.compress=true` default). The compression codec choice is a real platform lever on network-bound clusters; benchmark zstd before fleet-wide rollout.
- **Serialization:** shuffle bytes use `spark.serializer` — `UnsafeRowSerializer` for SQL (Tungsten binary rows, near-zero deserialization cost) vs `JavaSerializer` for RDDs (slow; `KryoSerializer` is the RDD fix, **4.x:** Kryo is deprecated in favor of `UnsafeRow`/`GenKryo`-free paths — RDD serialization tuning is a dying art).

### MapOutputTracker — the driver's shuffle phonebook
- Driver-side singleton; for every shuffle it stores the `MapStatus` array (per map task: executor ID + per-reduce-partition byte sizes) and the reduce-side fetch results.
- **Size:** M map tasks × R reduce partitions × ~32 bytes. A 10k-task stage with 4k partitions ≈ 1.3 GB of driver heap for one shuffle's MapStatus — the #1 cause of driver OOM on large jobs. **3.3+** added `spark.mapOutput.useFilesystem` (default true ≥3.5): large MapStatuses are written to distributed storage instead of shipped over RPC, capping driver memory. If you're on 3.3–3.4 and see driver OOMs on big shuffles, this flag is the fix.
- **Fetch protocol:** reduce tasks fetch byte ranges via the **external shuffle service** (ESS) over netty (`spark.shuffle.service.enabled=true` — required for dynamic allocation in 3.x; on K8s the sidecar ESS or **4.x** push-based shuffles replace it), or directly from the executor's block manager when the executor is still alive and the service is off.
- **Watch:** "FetchFailedException" (failed to fetch block from executor X) = the executor holding shuffle data died. Consequences cascade: DAGScheduler resubmits the map stage to regenerate blocks (Ch. 2). Chronic fetch failures on a fleet = node churn/preemption + no durable shuffle → the exact problem Liquid Shuffles solve.

## 4.4 The reduce side: partitioning functions

- **HashPartitioner** (`groupBy`, most joins): `hash(key) % numPartitions`. Deterministic; equal keys → same partition. Skew lives here: one hot key = one giant reduce partition. `spark.sql.adaptive.skewJoin.enabled` (Ch. 5) splits hot partitions at runtime; pre-AQE the manual fix was salting keys.
- **RangePartitioner** (`sortBy`, `sortWithinPartitions` with ranges): samples keys to pick range boundaries so partitions are size-balanced. Sampling cost is a job of its own (a sample stage).
- **RoundRobinPartitioner** (`repartition(n)` without keys): even distribution, no key affinity — useless before a keyed shuffle, correct before a size-balancing one.
- **Bucketing** (`bucketBy(n, col)` at write): the file layout *is* the partitioner — table files are pre-partitioned by hash. Joins/groupBys on the bucket key then need **no shuffle** (Ch. 6). The only pre-materialization shuffle-elimination tool in core Spark.

## 4.5 Map-side aggregation (combining)

For `reduceByKey`/`aggregateByKey`/`sum`-style aggregates, the `Aggregator` on the `ShuffleDependency` lets map tasks **pre-aggregate per key before writing**: instead of shuffling every row, each map task shuffles one partial per distinct key *per task*. `count` on a 10 B-row table shuffles ~n_tasks × n_distinct_keys partials, not 10 B rows. `groupByKey` has no aggregator — it moves everything, which is why `reduceByKey` beats `groupByKey` for reductions. In SQL, `HashAggregateExec` (Ch. 6) provides the same combining for `groupBy` queries.

## 4.6 Push-based shuffle and **4.x** Liquid Shuffles

The 3.x design's structural weakness: shuffle data lives on the *executor that computed it*. Executor death → recompute ancestors (Ch. 2). Dynamic allocation can't release executors with live shuffle data. ESS exists only to serve fetches after executor death, and it's a JVM sidecar with its own disk management.

- **SPARK-30602 push-based shuffle (3.2, opt-in):** mappers push small blocks to an ESS that merges them per-reduce-partition; reduces fetch one merged block per partition instead of M blocks. Fewer fetches, less small-file churn. Opt-in (`spark.shuffle.push.*`), never became the default in 3.x.
- **SPARK-48512 Liquid Shuffles (4.0, preview; 4.1+ maturing):** shuffle data is written to **pluggable storage** (object stores, HDFS, disk) as *metadata + data files* decoupled from executor lifecycle. Consequences that matter to platform teams:
  - Shuffle data survives executor and even application death → **shuffle reuse across queries** (`spark.sql.liquid.shuffling.reuse.*`): identical downstream stages in different queries can skip recomputation.
  - **Incremental compaction** replaces the per-stage file explosion; the "shuffle service" as a separate process disappears.
  - On object stores, shuffle-on-S3 becomes viable (the historical "never shuffle to S3" rule is being rewritten).
  - **Advisory:** track 4.1/4.2 liquid shuffling maturity before building a platform on it; the reuse semantics interact with AQE replanning (Ch. 5) and are still moving.

## 4.7 The shuffle-related config surface (the short list)

| Config | Default | What it really controls |
|---|---|---|
| `spark.sql.shuffle.partitions` | 200 | reduce partitions per shuffle; AQE overrides per-query |
| `spark.shuffle.sort.bypassMergeThreshold` | 200 | when to skip sorting on map side |
| `spark.io.compression.codec` | lz4 | shuffle/spill/file compression (zstd = smaller, slower) |
| `spark.serializer` | UnsafeRow (SQL) / Java (RDD) | shuffle byte format; Kryo for RDDs (deprecated 4.x) |
| `spark.shuffle.service.enabled` | false (3.x) | ESS for cross-executor fetches; required for dynamic allocation |
| `spark.shuffle.service.port` | 7337 | the port platform teams firewall |
| `spark.mapOutput.useFilesystem` | true (3.5) | offload big MapStatuses from driver heap |
| `spark.shuffle.compress` | true | compress shuffle output |
| `spark.shuffle.file.buffer` | 3 MB | write buffer per shuffle file (fewer syscalls) |
| `spark.reducer.maxSizeInFlight` | 48 MB | reduce-side fetch batching |

## 4.8 Watch boxes

- **Spill-heavy shuffles** (`MemoryBytesSpilled` high in task metrics): reduce-side merge buffers exceed execution memory (Ch. 7); fix with more partitions (smaller partitions) or more memory — not more cores.
- **Skew:** one reduce task with 100× the shuffle-read bytes of its siblings. Fixes: AQE skew join (Ch. 5), salt the key (manual), bucket the table (Ch. 6), or filter the hot key out and union back.
- **Fetch-failed storms:** node churn + executor-local shuffle. Fixes: ESS (3.x), liquid shuffles (4.x), reduce preemption (Ch. 9).
- **Small-file explosion post-shuffle:** 200 partitions × 50 stages = 10k shuffle files per app; AQE's `coalescePartitions` and liquid shuffles both attack this.

## Hands-on

**Reading a shuffle from the REST API** (the numbers behind the UI's shuffle columns):

```bash
curl -s localhost:4040/api/v1/applications/<APP>/stages/2/0/taskSummary | jq '
  {n: .count, shuffleRead: [.shuffleReadBytes.min, .shuffleReadBytes.median, .shuffleReadBytes.max]}'
# {n: 200, shuffleRead: [1048576, 2097152, 2147483648]}
#  → median 2 MB, max 2 GB: ~1000x skew on one partition. Fix: AQE skew join (Ch 5.3) or salting.
```

**Config block for a 5 TB shuffle job** (opinionated platform defaults):

```properties
spark.sql.shuffle.partitions=4096        # ~1.25 GB/partition pre-AQE; AQE coalesces anyway on 3.2+
spark.io.compression.codec=zstd          # 20-40% smaller than lz4 for ~2x CPU — benchmark first
spark.mapOutput.useFilesystem=true       # default in 3.5; set explicitly on 3.3-3.4 (driver-OOM fix)
spark.shuffle.compress=true
spark.reducer.maxSizeInFlight=96m        # bigger fetch batches on network-rich clusters
```

**MapStatus math** (the driver-memory check from 4.3): 10,000 map tasks × 4,096 reduce partitions × ~32 B ≈ **1.3 GB** of driver heap for this one shuffle. On 3.3–3.4 without `spark.mapOutput.useFilesystem`, this is the driver OOM.

**4.x check:** on a 4.0+ cluster with Liquid Shuffles enabled, the same job writes shuffle to configured storage, MapStatus shrinks to file metadata, and the fetch-failure class disappears — check `spark.shuffle.provider` in the environment endpoint before diagnosing 4.x shuffles with 3.x instincts.

## Self-check
1. Why does `reduceByKey` shuffle less than `groupByKey` on the same data? *(The Aggregator on the ShuffleDependency enables map-side combining — one partial per key per map task vs every row.)*
2. A 10k-task, 4k-partition shuffle OOMs the driver on Spark 3.4. Name the structure and the config. *(MapStatus array in MapOutputTracker (~1.3 GB); set `spark.mapOutput.useFilesystem=true` — default in 3.5.)*
3. What does the bypassMergeThreshold path skip, and when does it apply? *(Sorting; applies when partitions ≤ 200, no map-side agg, no ordering — writes one unsorted segment per partition with an index.)*
4. What breaks when an executor dies in 3.x that liquid shuffles fix? *(Its shuffle blocks die → ancestor stages recompute; dynamic allocation can't release executors holding shuffle data. Liquid shuffles decouple shuffle data from executor lifecycle.)*
5. Why is `spark.shuffle.service.port` a platform-operable config but `spark.sql.shuffle.partitions` a per-query one? *(ESS is a cluster service with a fixed port; partition count is query-scoped SQL config.)*
