# Chapter 5 — Catalyst and Query Optimization

**Scope:** how SQL/DataFrame text becomes an executable plan — the four transformations, the rule-based and cost-based optimizers, Adaptive Query Execution (AQE), and the extension points platforms use to inject their own rules.

**Prerequisites:** Chapters 1, 3, 6 (physical operators are what the optimizer chooses).

---

## 5.1 The four transformations

Every SQL/DataFrame query passes through a fixed pipeline, each stage producing a `LogicalPlan` (or physical plan) variant memoized on `QueryExecution` (Ch. 1):

```
SQL string / DataFrame ops
   → Unresolved LogicalPlan        (names as written; tables not looked up)
   → [Parser]                       SQL → Unresolved LogicalPlan (SparkSqlParser, ANTLR grammar)
   → [Analyzer]                     resolve names via SessionCatalog → Analyzed LogicalPlan
   → [Optimizer (RBO)]              rewrite rules → Optimized LogicalPlan
   → [SparkPlanner (CBO)]           strategy selection → SparkPlan (physical)
   → [Preparations + AQE]           final physical tweaks → executed plan
```

`df.explain()` prints each stage (`df.explain(True)` shows all); `df.explain(mode="EXTENDED")` adds the physical plan and the "Strategy" and "Optimized Plan" sections. The explain output *is* the QueryExecution state — there is no separate compiler.

### Parser
ANTLR-based (`SparkSqlParser`); produces `UnresolvedLogicalPlan` nodes with `UnresolvedRelation("db.table")`. **4.x:** the SQL parser grammar moved to a **W3C-standard-aligned parser** (SPARK-50893 replaced the ANTLR grammar with a new parser in 4.0) — SQL extensions that pattern-matched on parser internals need re-auditing; dialect compatibility (e.g., `TRY_CAST`, `QUALIFY`) is now parser-feature-flagged.

### Analyzer
Resolves names against the `SessionCatalog`: temp views → `SubqueryAlias`, cached-dataframe lookups, `CatalogTable` resolution (provider, location, serde, stats), function resolution (built-in + registered UDFs). Unresolved column references error here ("Column 'x' does not exist"). Column resolution includes the **resolution of `*`** (star expansion happens at analysis — a platform generating column lists from the metastore is duplicating work the analyzer does natively).

### Optimizer (RBO)
A fixed batch of rule sets applied to fixpoint (repeat until no rule changes the plan):
- **Simplification rules:** constant folding (`1+2` → `3`), `If` simplification, `SimplifyCasts` (3.2+), boolean simplification.
- **Projection pushdown:** push `Project` below `Filter`/`Aggregate`/`Join` so scans read only needed columns (the mechanism behind Parquet column pruning — Ch. 6).
- **Predicate pushdown:** push `Filter` below joins/aggregates where valid (inner joins: both sides; outer joins: only the preserved side pre-3.4 rules; **4.x** improved null-safe pushdown), and **into data sources** (`Filter` pushed into the scan → Parquet min/max row-group skipping, JDBC `WHERE` generation).
- **Combiners:** `CombineSimilarScans` (3.5+, merges duplicate scans of the same table into one scan + filters), `CollapseProject`, `CollapseJoin` (3.2+, merges multi-way joins into n-ary `Join` nodes so the planner picks join *orders*, not just pairwise strategies).
- **Rewrites:** `ConvertLocalJoinToBroadcastJoin` (3.5+, local tables → broadcast), `RewriteDistinctAggregates` (multiple `count(distinct)` on different columns → one shuffle via `RewriteDistinctAggregates`), `RewriteLeftSemiLeftAntiToInnerJoin` (3.5+), `EliminateDistinct` (3.5+).
- **Subquery handling:** decorrelation of `IN`/`EXISTS` subqueries into joins (`RewriteSubquery`); correlated scalar subqueries become `Generate`+join rewrites. Subquery execution is a separate *inner* job whose result is broadcast to the outer query — a classic "why is there a tiny job inside my big job" answer.

RBO rules are **deterministic and statistics-free** — they rewrite by pattern, not cost. The full rule list is `spark.sql.optimizer.excludedRules` (you can disable individual rules by class name — a platform escape hatch when a rewrite misbehaves) and `spark.sql.optimizer.extraOptimizationRules` (3.4+, inject custom rules without a full extension class).

### SparkPlanner (CBO)
The planner turns the optimized logical plan into a `SparkPlan` by running **strategies** in priority order (each strategy either matches and produces plans, or falls through): `SpecialLimits` → `SpecialProjections` → `PythonOptimize` → `SparkStrategies` (the big one: joins, aggregates, sorts, windows) → `DataSourceStrategy` (V2) → `AppliesStrategy` → `HiveConversion` → `InMemoryStrategy` (cached DataFrames — a cached plan is a *strategy match*: if the current plan matches a cached RDD, the planner uses the cache and skips re-execution — this is how `df.cache()` actually short-circuits work).

Within `SparkStrategies`, choices are cost-based (below) and pattern-based (join strategy per join type).

## 5.2 Cost-based optimization (CBO)

Enabled by `spark.sql.cbo.enabled=true` (default **false** — a platform decision, not a user one). Mechanics:
- **Statistics sources:** table-level stats in the metastore (`numRows`, `sizeInBytes`, `dataSize`), populated by `ANALYZE TABLE ... COMPUTE STATISTICS` (full scan or `SAMPLE n PERCENT` → `spark.sql.statistics.fallBackToHdfs` uses file sizes when analyze is absent). Column-level stats (`CMF` — Column Statistics, `ANALYZE TABLE ... FOR COLUMNS a,b`) enable NDV (number of distinct values), min/max, null counts, histograms (`spark.sql.statistics.numBins`).
- **What costs drive:** join strategy selection (broadcast vs sort-merge vs shuffle-hash via size thresholds `spark.sql.autoBroadcastJoinThreshold` default 10 MB — the single most-tuned CBO config), join order (with `CollapseJoin`, n-ary join trees are ordered by cost), join build-side selection (smaller side builds the hash table), and aggregation strategy (hash vs sort).
- **The classic failure:** a table without stats reports `sizeInBytes=0` (or HDFS size only), so the planner broadcasts a 2 TB table and dies ("Cannot broadcast table larger than..." or OOM in the broadcast join). Fixes: run ANALYZE (automate it in the platform — this is a *platform* job, not a user job), set `spark.sql.autoBroadcastJoinThreshold=-1` to disable broadcasting fleet-wide, or enable `spark.sql.broadcastForceOptimize` selectively.
- **4.x:** CBO defaults unchanged (still opt-in), but the planner's cost model gained n-ary join ordering and the `spark.sql.optimizer.excludedRules` surface expanded; check per-version notes before enabling CBO fleet-wide — rule behavior changes between 3.4/3.5/4.0 are the usual source of "the plan changed after upgrade."

## 5.3 Adaptive Query Execution (AQE) — the runtime optimizer

`spark.sql.adaptive.enabled=true` (default **on since 3.2**). AQE re-plans *mid-execution* using real shuffle statistics, because static estimates are wrong (filters shrink data, joins inflate it). Three headline features, each independently toggleable:

1. **Dynamic coalescing of shuffle partitions** (`spark.sql.adaptive.coalescePartitions.enabled`, default on): after a shuffle's map side completes, merge the 200 (or whatever) static partitions into ~`targetFileSize`-sized (default 64 MB) reduce partitions. This is why `spark.sql.shuffle.partitions` stopped mattering on 3.2+ clusters — AQE sizes partitions per-query. `minPartitionNumber`/`maxPartitionNumber` bound it.
2. **Dynamic join selection** (`spark.sql.adaptive.autoBroadcastJoinThreshold`): a sort-merge join planned statically becomes a **broadcast** join at runtime when the measured side is small enough — including converting *both* sides' shuffles away (the "shuffle-free join from measured sizes" path). Also converts broadcast→SMJ when the broadcast side grew.
3. **Skew join handling** (`spark.sql.adaptive.skewJoin.enabled`, default on): detect partitions > `skewedPartitionThresholdInBytes` (256 MB) and > `skewedPartitionFactor` (5×) the median, split the hot partition into `numSkewedPartitionSplits`-ish chunks and join them separately from the balanced remainder. The modern answer to key skew (replaces manual salting for most cases).

**How it works internally:** after each shuffle stage completes, AQE collects real `MapOutputStatistics` (per-partition byte sizes) from MapOutputTracker and re-optimizes the *remaining* plan from the shuffle boundary forward. Consequences: the physical plan you see in the UI is the *final* plan, not the planned one (`EXPLAIN` before execution ≠ executed plan — platforms that cache EXPLAIN output must know this); **4.x** adds **query-level result caching** (`spark.sql.adaptive.cacheQueryResults` / the new `spark.sql.adaptive.resultCache.*` in 4.1) letting repeated queries reuse materialized results, and **adaptive execution for streaming** (4.1+).

**Watch:** AQE adds a driver-side planning cost per shuffle boundary (small, but on 1000-stage jobs it's measurable); `spark.sql.adaptive.advisoryPartitionSizeInBytes` tuning is the knob when coalescing produces too-few giant partitions; AQE + bucketed tables interact (AQE historically ignored bucketing — check version).

## 5.4 Extension points (the platform's lever)

- **`spark.sql.extensions`** — comma-separated `SparkSessionExtensions` classes; inject analyzer rules (`injectResolutionRule`), optimizer rules (`injectOptimizerRule`), planners (`injectPlannerStrategy`), check constraints, column rules (masking!), parser extensions. This is how a platform injects row-level security, data masking, lineage tagging, or custom scan strategies *without users changing code*.
- **`spark.sql.optimizer.extraOptimizationRules`** (3.4+) — inject a rule list without a full extension class.
- **Catalog providers** (`spark.sql.catalog.*`) — V2 catalogs (Delta, Iceberg, JDBC) replace the Hive metastore per-catalog; extensions can register catalogs that *are* the platform's governance layer.
- **Query tags / listeners:** `spark.sql.queryExecutionListeners` — in-process listeners receiving `QueryExecution` per query (lineage tools, cost meters, and query-insight products are built here — this is the pgsql-insights-class product surface for Spark).

## Hands-on

**See all four transformations in one command:**

```sql
EXPLAIN EXTENDED
SELECT region, SUM(amount)
FROM sales JOIN users ON sales.user_id = users.id
WHERE status = 'open'
GROUP BY region;
```

The output is labeled `parsed plan` → `analyzed plan` → `optimized plan` → `physical plan` (Ch 5.1). On 3.x this is the ANTLR parser's output; on **4.0+** the parsed plan comes from the new parser (Ch 5.1) — same four sections, different parser internals, and some extension rules that matched parser ASTs on 3.5 stop firing.

**Turn on CBO and watch a join flip:**

```sql
ANALYZE TABLE sales COMPUTE STATISTICS FOR ALL COLUMNS;
SET spark.sql.cbo.enabled=true;                    -- default false on 3.x
SET spark.sql.cbo.joinDerivation.enabled=true;     -- infer join output rows
EXPLAIN SELECT ... -- sizeEstimate now appears on scan nodes; SMJ may flip to SHJ if a side is small
```

**AQE inspection** (default on in 4.0, opt-in 3.2–3.5):

```sql
SET spark.sql.adaptive.enabled=true;
EXPLAIN SELECT ...   -- physical plan root becomes AdaptiveSparkPlan (3.x) / AdaptiveSparkPlanExec
-- after the query runs, the SQL tab shows the *final* plan per stage boundary —
-- coalesced partition counts and merged map stages appear only here, not in EXPLAIN.
```

**Extension smoke test** (the Ch 5.4 pattern, end to end):

```bash
spark-submit --conf spark.sql.extensions=com.acme.InlineUdfExtension,... app.py
```

```python
spark.sql("SELECT acme.inline_udf_probe(1)").show()  # resolves only if the extension registered
```

## Self-check
1. Where does `SELECT *` expansion happen, and why does that matter for a platform that generates column lists from the metastore? *(Analysis phase; generated lists duplicate analyzer work and break when the table schema drifts between generation and execution.)*
2. A query plan broadcasts a 2 TB table and OOMs. Two root causes, two fixes. *(No table stats (sizeInBytes=0/HDFS-only) → run ANALYZE or automate it; threshold misconfig → `spark.sql.autoBroadcastJoinThreshold`. With AQE on, also check measured-size conversion.)*
3. Why does the UI's physical plan differ from `df.explain()` output on a 3.5 cluster? *(AQE re-plans at runtime from shuffle stats; explain() shows the pre-execution plan, the UI shows the executed plan.)*
4. What is the mechanism by which `df.cache()` makes a later query skip work? *(The InMemoryStrategy planner match: if the current plan matches a cached RDD, the planner uses it instead of re-executing.)*
5. You need to apply column masking to every query without touching user code. Name the mechanism. *(SparkSessionExtensions column rules via `spark.sql.extensions`.)*
