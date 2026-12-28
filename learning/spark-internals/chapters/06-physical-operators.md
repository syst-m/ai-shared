# Chapter 6 — Physical Operators and Execution

**Scope:** the operators that actually run on executors — scans and file pruning, the three join implementations, the two aggregate implementations, sorts, windows — plus the execution machinery beneath them (Tungsten, whole-stage codegen) and how to read `EXPLAIN` output.

**Prerequisites:** Chapters 3–5.

---

## 6.1 Scans: where every query's cost starts

The leaf operators determine bytes-on-disk behavior, which dominates most production queries.

- **`FileScan` / `FileSourceScanExec`** (the workhorse for Parquet/ORC/CSV/JSON): reads files through `spark.sql.files.*` logic — `maxPartitionBytes` (128 MB default) controls split sizing (Ch. 1's partition-count fact), `openCostInBytes` (4 MB) makes many small files merge into one partition, `mergeSchema` triggers a schema-inference job.
- **Three-level file pruning** (the Parquet story):
  1. **Partition-directory pruning:** `WHERE part_col = x` on Hive-style partitioned tables (`spark.sql.sources.partitionMode=static`) skips directories entirely — free and exact. Dynamic partition pruning (3.3+, `spark.sql.optimizer.dynamicPartitionPruning.enabled`) prunes a scan *from a join's build side at runtime* — a major platform win for star schemas.
  2. **Row-group min/max skipping:** Parquet footers store per-row-group column min/max; the scan skips row-groups whose ranges can't match pushed-down predicates (`spark.sql.parquet.filterPushdown=true`). Effectiveness depends on **data ordering** — a filter on a column uncorrelated with the sort order reads everything. This is why "sort your tables by the filter columns" is real advice (Z-ordering in Delta/Iceberg formalizes it).
  3. **Page-level / dictionary skipping** (ORC, Parquet 2.x): finer indexes; `spark.sql.parquet.filterMatchedCurrentFile`-style behaviors.
- **`InMemoryTableScan`** — reading a cached DataFrame (Ch. 5's InMemoryStrategy).
- **`DataSourceV2Scan`** — V2 connector scans (Delta, Iceberg, JDBC): the connector itself does planning (`scanBuilder`), so pruning logic lives in the connector, not Spark. JDBC pushdown of filters/limits is V2-negotiated.
- **`LocalTableScan` / `InMemoryRelation`** — broadcast-side small tables, `spark.sql.range`.

**Watch:** "scan reads 5 TB for a 50 GB query" = pruning failure. Diagnose in order: partition pruning (check `PartitionFilters` in EXPLAIN), pushdown (`PushedFilters` — a filter on a casted/UDF'd column won't push), then data layout (min/max useless).

## 6.2 Joins — the three implementations and their selection

| Operator | Mechanism | When chosen | Cost shape |
|---|---|---|---|
| **BroadcastNestedLoopJoinExec** (BNLJ) | Broadcast small side; probe in-memory on every core | Any join type when one side is small (`autoBroadcastJoinThreshold` 10 MB) or non-equi joins (inner equi prefers BHJ; BNLJ is the fallback for outer/cross non-equi) | O(M×N) per partition; broadcast memory on every executor |
| **BroadcastHashJoinExec** (BHJ) | Broadcast small side as hash map; stream large side | Equi-join, one side ≤ threshold (or AQE-measured small) | One-way shuffle (none for the broadcast side); the fast path |
| **SortMergeJoinExec** (SMJ) | Shuffle+sort both sides on join key; merge | Equi-join, both sides large | Two shuffles + two sorts; the default big-big join |
| **ShuffledHashJoinExec** (SHJ) | Shuffle both sides, build hash map per partition (no sort) | Equi-join, both sides large, `spark.sql.join.preferSortMergeJoin=false` (default false → prefers SHJ when sizes similar) | Two shuffles, no sort; sensitive to per-partition build-side size |

Internals that matter:
- **Broadcast mechanics:** the small side is collected to the driver (or **4.x** `spark.sql.broadcastExchange` improvements), then shipped to every executor as a **broadcast variable** (Ch. 2) — driver memory + network per executor. A 10 MB table to 500 executors = 5 GB of broadcast traffic. `spark.sql.broadcastTimeout` (300 s) failures = broadcast build too slow (big table misclassified as small — Ch. 5 CBO stats).
- **Join types vs strategies:** left/right outer can broadcast the *inner* side only in specific directions (broadcasting the outer side of a left join requires BNLJ semantics); full outer can't broadcast at all (BNLJ only). Anti/semi joins have dedicated paths (`BroadcastNestedLoopJoin` with existence checks; **4.x** added dedicated `LeftAnti`/`LeftSemi` hash paths).
- **Skew in SMJ:** the AQE skew join (Ch. 5) splits hot partitions; pre-AQE salting and bucketed joins (below) remain relevant.
- **Bucketed joins:** if both tables are bucketed on the join key with matching bucket counts, **no shuffle at all** — the planner matches bucket files pairwise (`SparkStrategies` bucketing path). The only shuffle-free big-big join in core Spark; Hive-style, largely superseded by Delta/Iceberg layout features in practice.
- **n-ary joins:** with `CollapseJoin` (Ch. 5), the planner orders multi-way joins by cost rather than left-deep-by-syntax — join order in the physical plan may not match SQL order.

**Watch:** "broadcast join OOM" = table over broadcast memory (`spark.sql.execution.maxRowSize`, driver collect cap, or executor broadcast memory). "SMJ with a 10 MB side" = stats missing (Ch. 5). "Join was fast yesterday, slow today" = stats changed or AQE measured different sizes — diff the executed plans.

## 6.3 Aggregates — two operators, one pattern

- **`HashAggregateExec`:** per partition, build a hash map of key → aggregate state (the `Aggregator` from Ch. 4's map-side combine), spill to sorted runs when memory-bound (`spark.sql.execution.streaming.*` n/a; spill via `spark.sql.shuffle.spillCompression`), then merge. Used for the first (partial) stage of every `groupBy` and the final stage after shuffle.
- **`SortAggregateExec`:** requires sorted input (from a sort or a sorted shuffle); streams groups without a hash map — constant memory, used when hash agg can't fit or for ordered aggregates.
- **The two-stage pattern** (partial → shuffle → final) is the SQL embodiment of Ch. 4's combining: `HashAggregateExec(partial)` before the shuffle, `HashAggregateExec(final)` after. `EXPLAIN` shows both; a query with *only* a final agg means no partial agg happened (usually a distinct-rewrite or window artifact).
- **`ObjectHashAggregate`:** for aggregates whose state is JVM objects (`collect_list`, `collect_set`, percentile) — unbounded per-group memory, the OOM class. `percentile_approx` uses t-digest (bounded); `collect_list` on a hot key is the classic single-task OOM.
- **Multiple distincts:** `RewriteDistinctAggregates` (Ch. 5) folds `count(distinct a), count(distinct b)` into one shuffle via generated grouping expansion — without it, each distinct would need its own shuffle.

## 6.4 Sorts and windows

- **`SortExec`:** in-memory sort per partition (spill via external merge sort); global sort adds a `RangePartitioner` shuffle (Ch. 4). `spark.sql.sort.spillThreshold`-era configs are now internal.
- **`WindowExec`:** shuffle by `PARTITION BY` key + sort by `ORDER BY`, then a per-partition frame evaluator. Frame type matters: `rowsBetween(unbounded, current)` streams; sliding frames buffer the whole partition; `rangeBetween` on timestamps evaluates by value windows. `row_number/rank/dense_rank` are streaming-capable; `lag/lead` buffer one row; aggregate-over-window buffers the frame.

## 6.5 Tungsten and whole-stage codegen — how operators actually execute

- **Tungsten (the data format):** SQL rows are `UnsafeRow` — a binary, offset-indexed, little-endian format (fixed-width slots + variable-length area) requiring no deserialization to read a field, no per-row JVM objects, cache-friendly. This is why DataFrame ops beat hand-written RDD code on memory and GC (Ch. 1, Ch. 7's off-heap connection).
- **Volcano model:** the classic iterator model (`next()` per row per operator) — every row crosses every operator boundary as a virtual call. Correct but slow.
- **Whole-stage codegen (WSCG, default since 2.x):** the codegen compiler (`CodeGenerator`, Janino-compiled at runtime) **fuses an entire stage's operators into one generated Java method** — filter+project+partial-agg become a single loop with no virtual calls between them. `EXPLAIN` marks each operator `*(1)`, `*(2)` — the star and number = codegen stage ID. Operators that *can't* codegen (some UDFs, some streaming states) appear without a star and break the stage.
- **What breaks codegen:** Python UDFs (separate process, Ch. 3), some `ObjectHashAggregate` paths, `Generate` variants, very large generated methods (method-size cap → fallback to interpreted), `spark.sql.codegen.wholeStage=false` (debugging only).
- **Why it matters to platforms:** codegen compile time is per-query (Janino compile ~ms–s); on query-serving fleets with thousands of short queries, `spark.sql.codegen.methodCompileThreshold` and the **query-level codegen cache** (`spark.sql.codegen.cache.size`, default 100) are real levers. The "query took 40 s but the plan is trivial" class often = codegen compile on cold cache.

## 6.6 Reading EXPLAIN — a worked anatomy

```
== Parsed Logical Plan ==        ← SQL as parsed (names unresolved)
== Analyzed Logical Plan ==      ← resolved columns/tables (Ch. 5)
== Optimized Logical Plan ==     ← post-RBO (projections/predicates pushed, joins collapsed)
== Physical Plan ==
*(2) HashAggregateExec keys=[customer] functions=[sum(amount)]        ← codegen stage 2
*(2) +- ShuffleQueryStage 0                                            ← AQE: materialized shuffle
     :  *(1) HashAggregateExec keys=[customer] functions=[partial_sum(amount)]  ← stage 1
     :  *(1) +- FileScan parquet db.sales[customer,amount]            ← pruned scan
     :     PushedFilters: [isNotNull(customer)]
     :     PartitionFilters: [isnotnull(dt), dt = '2026-12-01']
*(2) +- ...
```
Reading order: **Physical first** (what ran), then compare to **Optimized** (what was planned) — divergence = AQE (Ch. 5). The `ShuffleQueryStage N` lines are AQE-materialized shuffles; their presence means the plan was re-planned. `Row`s counts on each operator are the SQLMetrics (Ch. 10's per-query metrics). `df.explain(mode="FORMATTED")` (3.4+) gives a compact tree; `mode="COST"` shows CBO estimates.

## Hands-on

**Force each join implementation and read the plan node** (the fastest way to learn the three operators' signatures):

```sql
-- broadcast (SHJ): no SortMerge, no shuffle of the probe side
EXPLAIN FORMATTED
SELECT /*+ BROADCAST(dim) */ f.k, d.v
FROM fact f JOIN dim ON f.k = dim.k;
-- (1) BroadcastHashJoin [k], Inner, BuildRight            <- no Exchange under it
-- (2) *- FileScan parquet spark_catalog.default.f[...]    <- the scan's dataFilters now include f.k IS NOT NULL
-- (3) *- BroadcastExchange HashedRelationBroadcastMode    <- the build side materialized once

-- sort-merge (SMJ): the two Exchanges are the shuffles (Ch 4)
EXPLAIN FORMATTED
SELECT /*+ MERGE(f, dim) */ f.k, d.v FROM fact f JOIN dim ON f.k = dim.k;
-- (1) SortMergeJoin [k], Inner
-- (2) +- *(1) Sort [k ASC], Exchange hashpartitioning(k, 200)   <- probe side shuffled
-- (3) +- *(2) Sort [k ASC], Exchange hashpartitioning(k, 200)   <- build side shuffled

-- sort-merge with a hint that costs more than it saves:
EXPLAIN FORMATTED SELECT /*+ MERGE(big_a, big_b) */ ... -- forces SMJ where AQE would pick SHJ
```

Reading `EXPLAIN FORMATTED` vs `EXPLAIN`: FORMATTED gives the numbered operator tree (the shape above); plain `EXPLAIN` gives the string plan. The UI's SQL tab renders the same tree the CLI prints — both come from `QueryExecution` (Ch 1).

**Codegen on/off, same query:**

```sql
SET spark.sql.codegen.wholeStage=true;   -- default; operators fused into one Java method per stage
EXPLAIN EXTENDED SELECT ...              -- physical plan gains *(n) prefixes = WholeStageCodegenExec
SET spark.sql.codegen.wholeStage=false;  -- volcano-style interpretation; *(n) prefixes vanish
```

On a CPU-heavy aggregation the `false` run is typically 2–5x slower — that gap *is* the codegen chapter's thesis, measurable in 30 seconds.

## Self-check
1. A query on a Hive-partitioned table filters `WHERE dt='2026-12-01'` but reads all files. Name the two checks. *(`PartitionFilters` in EXPLAIN (static pruning), then `PushedFilters` (predicate pushdown — a cast/UDF on dt blocks it).)*
2. Why does a broadcast join cost *driver* memory and *every executor's* memory? *(The small side is collected to the driver then broadcast as a broadcast var to all executors — Ch. 2/6.2.)*
3. What does the `*(1)` prefix mean in a physical plan? *(Whole-stage codegen stage ID — operators fused into one generated method; non-starred operators break the stage.)*
4. `EXPLAIN` shows a SortMergeJoin but the table is now 5 MB. Two causes. *(Missing/stale stats (CBO) or AQE disabled/not-yet-measured; fix via ANALYZE / enable AQE — Ch. 5.)*
5. Why does `collect_list` OOM one task while `sum` never does? *(ObjectHashAggregate's per-group JVM-object state is unbounded; sum's state is fixed-size — Ch. 6.3/Ch. 7.)*
