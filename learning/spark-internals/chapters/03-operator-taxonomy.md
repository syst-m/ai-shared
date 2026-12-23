# Chapter 3 — Operator Taxonomy

**Scope:** the complete surface of things you can *do* to data in Spark — DataFrame/Dataset operators, RDD operators, and Structured Streaming operators — organized by what they cost the engine rather than by what they mean to the user. The organizing distinction is **narrow vs wide**: operators that stay within partitions vs operators that move data between them.

**Prerequisites:** Chapters 1–2.

---

## 3.1 The one classification that matters

Every operator falls into exactly one of two cost classes:

- **Narrow (1:1 or many:1 within a partition):** map, filter, select, withColumn, union, explode (per-partition), expressions. These compile into the *same stage* as their parent. Cost = CPU per row. No data movement, no materialization between operators (they fuse — see codegen, Ch. 6). Adding 50 filters to a query costs ~the scan plus per-row CPU.
- **Wide (data crosses partition boundaries):** everything that changes *which rows live together*: groupBy, join, distinct, repartition, orderBy (global), crossJoin, sample-by-key. Each one inserts a **ShuffleDependency**, ends the current stage, and materializes shuffle output. Cost = serialize + write + network + fetch + merge, per record. **One shuffle is typically 5–20× the cost of the scan feeding it.**

The practical skill this buys: reading a DataFrame script and *counting shuffles*. `df.groupBy(a).count().groupBy(b).sum()` = two shuffles. `df.join(df2, "k").groupBy(a).count()` = one shuffle if the join is broadcast, two if it's sort-merge. `df.select(...).filter(...).limit(10)` = one tiny extra job for the limit's partial fetch. Platform tools that "explain" queries (Ch. 11) are largely shuffle-accounting tools.

### The dependency types (RDD level)
| Dependency | Meaning | Examples |
|---|---|---|
| `OneToOneDependency` | child partition i ← parent partition i | map, filter, union (NarrowDependency base) |
| `ShuffleDependency[R,K,V]` | child partitions aggregate across all parents via partitioner | groupByKey, reduceByKey, joins, repartition |
| `RangeDependency` | child partition i ← a *range* of parent partitions | sort + range partitioning internals |

`ShuffleDependency` carries four things that define the shuffle's behavior: the **partitioner** (HashPartitioner, RangePartitioner, or 4.x bucketing), the **key ordering** (for sort-based shuffles), the **serializer**, and the **aggregator** (for combine-by-key ops — this is how `reduceByKey`/`aggregateByKey` do map-side combining; `groupByKey` has none and moves everything).

## 3.2 DataFrame/Dataset operator surface (by cost class)

**Free (metadata-only):** `printSchema`, `columns`, `dtypes`, `schema`. No job, no scan.

**Cheap (scan-only, no shuffle):** `show`, `head`/`take` (runs a job on a subset of partitions — `show` reads just enough partitions to fill 20 rows), `count` (scan, no shuffle), `describe`/`summary` (scan + single global aggregate → one shuffle for the final merge), `first` (take 1 from first partition).

**Narrow transforms (no new stage):** `select`/`withColumn`/`withColumns`/`drop`/`withColumnRenamed`, `filter`/`where`, `where` with subqueries, `cast`, `alias`, `colRegex`, `dropDuplicates` *within* partitions (rare), `explode`/`posexplode`/`inline` (per-row fan-out — can inflate a partition's size without a shuffle), `json_tuple`/`from_json`/`schema_of_json`, all column functions (Ch. 3.4), `sortWithinPartitions`, `sample` (per-partition), `limit` (partial limit per partition, then global — the per-partition partial is narrow; the global merge is a tiny shuffle).

**Wide transforms (shuffle):**
- `groupBy(...).agg(...)` — HashPartitioner on group keys. The canonical shuffle.
- `agg(...)` (global) — single-group aggregate; Spark still shuffles to one partition for the final merge (two-stage: partial per partition → final).
- `distinct()` — groupBy(all columns) under the hood; full-record shuffle. `dropDuplicates(cols)` same on the given columns.
- `join(other, on, how)` — inner joins on co-partitioned/bucketed data can be shuffle-free (Ch. 6); otherwise one shuffle (broadcast side has none) or two (sort-merge both sides).
- `repartition(n)` / `repartition(cols*)` / `coalesce(n)` — explicit partitioning changes. `repartition` = full shuffle; `coalesce` = narrow many:1 merge (no shuffle, but shrinks parallelism without rebalancing — see Watch).
- `orderBy`/`sort` (global) — RangePartitioner shuffle: samples the data to pick range boundaries, then shuffles. Expensive; `sortWithinPartitions` is the narrow alternative.
- `rollup`/`cube`/`groupingSets` — expand each row into multiple grouping keys, then one shuffle (not one per grouping set — the expansion is narrow).
- `intersect`/`except`/`union` — set ops: union is narrow (append); intersect/except are joins in disguise → shuffles.
- `sampleBy` — keyed sampling, shuffles.
- `bucketBy` (write-time) — creates a bucketed table so future joins/groupBys on the bucket key skip shuffles (Ch. 6).

### Watch: coalesce vs repartition
`coalesce(n)` merges partitions without shuffling — but it merges *whole* partitions, so it can't balance skewed data and it can't increase parallelism (only decrease). `df.repartition(1)` on a big frame = one giant shuffle to one task = the classic "write 200 GB through one task" anti-pattern; the fix is `repartition(n)` sized to output bytes, or `spark.sql.adaptive.coalescePartitions` (AQE, Ch. 5) which does it per-query automatically.

### Watch: the hidden joins in plain code
`df.join(df, df.a, "inner")` self-joins resolve to two scans of the source (unless cached). `df.explode(...).groupBy(...)` inflates rows before the shuffle — pre-aggregating before explode when possible shrinks the shuffle. `df.filter(col("x").isin(huge_list))` compiles to a large IN-expression (interpreted per row), not a join — for >~1k values, a broadcast join against a values table is faster.

## 3.3 RDD operator surface (still load-bearing)

Most DataFrame internals are RDD internals; the RDD API also remains in use for non-tabular work and is marked for removal in Spark 5 (**4.x** deprecation), so platform teams should inventory usage now.

- **Narrow:** `map`, `flatMap`, `mapPartitions`, `mapPartitionsWithIndex`, `filter`, `union`, `glom`, `sample`, `mapWithPartitionMetadata` (**4.x** adds partition-metadata access).
- **Wide:** `groupByKey`, `reduceByKey` (aggregator → map-side combine), `aggregateByKey` (user combiner, zero-value), `combineByKey` (the primitive the others build on), `sortByKey` (RangePartitioner), `partitionBy(p)` (explicit partitioner), `join`/`cogroup` (cogroup = multi-RDD groupBy — the RDD equivalent of multi-way joins), `zip`/`zipPartitions` (narrow, requires matching partitioning).
- **Actions:** `collect`, `reduce`, `count`, `countByKey`, `countByValue`, `take`, `top`, `fold`, `foreach`, `foreachPartition`, `saveAsTextFile`/`saveAsParquetFile`/`saveAsHadoopFile`, `saveAsNewAPIHadoopFile` (the FileOutputCommitter v2 path, Ch. 8).
- **Caching:** `persist(StorageLevel)`/`cache()` — the storage-memory side of the memory model (Ch. 7). Storage levels (`MEMORY_ONLY`, `MEMORY_AND_DISK`, `MEMORY_ONLY_SER`, `DISK_ONLY`, `OFF_HEAP`, `_2` replicas) determine what serialization costs and what recomputation is avoided. **4.x:** RDD persistence is deprecated in favor of `DataFrame.cache()`/`DataFrame.persist()`; DataFrame caching uses the same BlockManager machinery.

### Watch: serialization in caching
`MEMORY_ONLY` caches JVM objects — high memory, fast reads, GC pressure (Ch. 7). `MEMORY_ONLY_SER` caches serialized bytes — 2–5× denser, costs deserialization on every read; for DataFrames the internal row format (UnsafeRow) makes DataFrame caching inherently compact, which is one reason DataFrame cache beats RDD cache in practice.

## 3.4 Built-in functions (pyspark.sql.functions) — the taxonomy that matters

The function library is large; internals-wise it splits into four implementation classes with different costs:

1. **Interpreted expressions** (`CatalystExpression` evaluated per row): most of `functions.py` — string ops, math, date/time (`date_trunc`, `from_utc_timestamp` — note the DST subtleties), collections (`array_*`, `map_*`), `when/otherwise`, `coalesce`, `nvl`. These fuse into codegen (Ch. 6) and are fast.
2. **Aggregate functions** (`AggregateFunction` with update/merge/evaluate): `count`, `sum`, `avg`, `min/max`, `count_distinct` (exact = expensive: shuffles distinct sets; `approx_count_distinct` = HyperLogLog, constant memory), `collect_list`/`collect_set` (unbounded memory per group — the OOM special), `percentile_approx` (t-digest), `corr/covar/stddev`, grouping functions (`grouping`, `grouping_id`). The declarative/merge split is what enables map-side combine (Ch. 4).
3. **Window functions** (`Window.specifyWindow`): `row_number`, `rank`, `dense_rank`, `lag/lead`, `first_value/last_value`, `sum().over()`. Internally: a shuffle by partition-by key + sort by order-by key, then a frame evaluator per partition. `rowsBetween` vs `rangeBetween` change the frame semantics; unbounded-preceding windows stream, sliding windows buffer.
4. **User-defined:** `udf` (Python UDF = **separate Python worker process**, batched Arrow IPC — expensive: serialization per batch, no codegen fusion; **4.x** improved with improved Python worker reuse and pandas API), `pandas_udf`/`pandas API on Spark` (Arrow-vectorized, 10–100× faster than row UDFs), Java/Scala UDF (in-process, codegen'd), UDAF (user aggregate), and **expressions via `registerFunction`** (Kotlin/Java typed). The Python-UDF cost cliff is a standard optimization target: platforms lint for it and suggest built-in equivalents.

## 3.5 Structured Streaming operators (the streaming surface)

Structured Streaming reuses the same optimizer and physical operators; the deltas:
- **Sources** (`readStream`): files, Kafka, rate, socket; sources declare `supportsSchemaEvolution`/`getOffset` semantics (V2 API, Ch. 8).
- **Watermarking** (`withWatermark`): defines lateness bounds; aggregates and joins become *stateful operators* with state stores (RocksDB/HashMap, Ch. 6) — state size and checkpointing dominate streaming performance.
- **Streaming-specific operators:** `withWatermark`, `window` (event-time tumbling/hopping), `update`/`append`/`complete` output modes, `foreachBatch`, `trigger` (processing-time/once/available-now), streaming `join` (operator state: inner/outer streaming joins keep state on both sides; range joins; lookup joins).
- **The micro-batch execution** (3.x default) compiles each batch to the same batch physical plan — everything in Ch. 5–6 applies per batch. **4.x:** the **Continuous execution** mode and the **planner-based streaming rewrite** (SPARK-50197 lineage) move streaming toward a different execution model; check the 4.0/4.1 release notes before building platform features on streaming internals.

## Hands-on

**The shuffle-counting drill.** Count the shuffles each line adds (answers inline):

```python
import pyspark.sql.functions as F

a = df.groupBy("user_id").agg(F.sum("amount"))     # +1  HashPartitioner on user_id
b = a.groupBy("region").agg(F.count("user_id"))    # +1  re-shuffles on region
c = b.join(users, "region")                        # +1  SMJ — or +0 if `users` is broadcastable
d = c.orderBy("region")                            # +1  RangePartitioner (sample + shuffle)
e = d.limit(100)                                   # +0  partial limit per partition, tiny merge
```

The optimized version — same result, two fewer shuffles:

```python
users_b = F.broadcast(users)                       # small side broadcast: join costs no shuffle
a = df.groupBy("user_id", "region") \              # group by both keys ONCE
       .agg(F.sum("amount").alias("amount"))
result = a.join(users_b, "region").limit(100)      # broadcast join + narrow limit
```

**The Python-UDF cost cliff.** Same column, two ways:

```python
loud_udf = F.udf(lambda s: s.lower())              # Python UDF: separate worker + Arrow batches
df.select(loud_udf("name"))                        # ~8x slower; breaks codegen fusion (Ch 6.5)
df.select(F.lower("name"))                         # built-in: compiled into the stage's codegen
```

On a 100 M-row table expect roughly 90 s vs 11 s. Platforms lint for `F.udf(` for this reason.

**coalesce vs repartition.** `df.repartition(1)` on a 200 GB frame = one 200 GB shuffle into one task (minutes). `df.coalesce(8)` = no shuffle, merges existing partitions (seconds, but can't rebalance). On 3.2+ with AQE, `coalescePartitions` (Ch 5.3) does this per-query automatically — you rarely need either call.

## Self-check
1. `df.repartition(200, "user_id").groupBy("user_id").agg(...)` — how many shuffles, and what's the fix? *(Two: repartition then groupBy re-shuffle on the same key. Fix: drop the repartition (groupBy shuffles anyway) or use bucketing so both share the layout.)*
2. Why is `count(distinct col)` on a 10 B-row table disproportionately expensive vs `sum(col)`? *(Exact distinct materializes per-group distinct sets through the shuffle; sum uses a constant-size aggregator. Use approx_count_distinct or pre-aggregate.)*
3. Which operator ends a stage without moving data? *(None — by definition stage boundaries are shuffles; the trick question is `limit`, whose per-partition partial is narrow and whose global merge is a tiny shuffle.)*
4. A user wraps `lower()` in a Python UDF and the query slows 8×. Why? *(Python UDFs execute in a separate Python worker via per-batch Arrow serialization and can't fuse into JVM codegen; lower() is a built-in — use it.)*
5. What does `spark.sql.shuffle.partitions` control, and why is its default (200) wrong for a 5 TB shuffle? *(Number of reduce-side partitions per shuffle; 200 × ~25 GB/shuffle = 125 MB ideal per partition → ~40k partitions wanted. Too few → giant tasks spill; too many → overhead. AQE coalesces automatically in 3.x+.)*
