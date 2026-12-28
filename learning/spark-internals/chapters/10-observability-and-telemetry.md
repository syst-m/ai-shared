# Chapter 10 — Observability and Event Telemetry

**Scope:** every data source a platform can mine for Spark observability — the event log (schema, lifecycle, rotation), the History Server (what it actually is internally), the REST APIs, the metrics system — and what each source can and cannot answer. This is the chapter a tertiary-platform team reads first (Ch. 11 builds on it).

**Prerequisites:** Chapters 1–2.

---

## 10.1 The four telemetry sources (and their contracts)

| Source | Producer | Latency | Retention | Answers |
|---|---|---|---|---|
| **Event log** (JSON-lines) | driver (EventLogWriter) | streaming (flush interval) | `spark.eventLog.logRetention` / platform policy | Everything about executed apps: stages, tasks, SQL queries, metrics |
| **Live UI / REST** (Jetty on driver, 4040) | driver StatusTracker | live | app lifetime only | Current state; dies with the app |
| **History Server UI / REST** (18080) | replays event logs | post-hoc (or streaming reads) | as long as logs exist | Everything the event log has |
| **Metrics system** (`.metrics.properties`) | driver + executors (sink-based) | per-sink (3s default) | sink-dependent (Prometheus/Graphite) | Time-series: JVM, executor, shuffle service metrics |

The architectural fact: **the event log is the single durable record.** The live UI is a view over StatusTracker (in-memory, gone at app exit); the History Server is a *reader* over event logs; the metrics system carries JVM/runtime counters but not application structure. A platform that doesn't capture event logs loses everything the moment a driver dies (Ch. 8).

## 10.2 The event log — schema and mechanics

**Enable:** `spark.eventLog.enabled=true` (default false on YARN/standalone, true on K8s operator defaults — check your platform). **Location:** `spark.eventLog.dir` (HDFS/object store; on K8s the operator sets it; the History Server reads the same dir). **Per-app file:** `local:///...` or `hdfs:///spark-logs/<app-id>[.eventlog]` — **3.x:** one file per app; **4.x** SPARK-49220 introduces **log rotation** (`spark.eventLog.logRollingEnabled=true`, 4.0): multiple part-files per app (`<app-id>_1.eventlog`, `_2`, ...) with a `SparkListenerLogRoll` marker — **any parser written for the one-file assumption breaks on 4.x rotated logs; this is the single biggest event-log parsing change to know.**

**Format:** newline-delimited JSON, one event per line, each `{"Event": "...", ...}`. The event types (the schema a platform ingests):

- **App lifecycle:** `SparkListenerApplicationStart` / `SparkListenerApplicationEnd` (app id, attempt id, start/end times, user).
- **Job lifecycle:** `SparkListenerJobStart` / `SparkListenerJobEnd` (job id, stage ids, submission/completion, JobResult).
- **Stage lifecycle:** `SparkListenerStageSubmitted` / `SparkListenerStageCompleted` (StageInfo: submission, completion, failure reason, accumulator updates).
- **Task level:** `SparkListenerTaskEnd` — the richest record: task id, attempt, executor, host, status, and the full **TaskMetrics** object: `executorRunTime`, `executorCpuTime`, `jvmGcTime`, `resultSize`, `inputMetrics` (bytesRead, recordsRead), `outputMetrics`, `shuffleReadMetrics` (remote/local bytes, records, fetchWaitTime), `shuffleWriteMetrics` (bytes, records, writeTime), **`memoryBytesSpilled`/`diskBytesSpilled`** (Ch. 7's spill metrics), `peakExecutionMemory`, and per-stage `ExecutorMetricDistributions` (3.3+).
- **SQL level (the gold for query platforms):** `SparkListenerSQLExecutionStart` / `End` / `SparkListenerSQLAdaptiveExecutionUpdate` (AQE re-plans, Ch. 5) / `SparkListenerSQLAdaptiveSQLMetricUpdates` — carries the **physical plan string + SQLMetrics accumulators** (rows, bytes per operator) + the execution id ↔ job/stage mapping. **This is the event stream that query-insight products (the pgsql-insights pattern) ingest**: it gives you per-query plans, per-operator row/byte counts, and the job/stage/task tree in one stream.
- **Others:** `SparkListenerBlockManagerAdded`, `SparkListenerExecutorAdded/Removed`, `SparkListenerEnvironmentUpdate` (all configs — the config audit source), `SparkListenerClassListener`-family (3.5+), `SparkListenerResourceProfileAdded` (3.4+).

**Reading it:** `EventLogReader` (Scala, `spark-core` — the canonical parser; a platform ingesting logs should use it or port its schema, not hand-roll), or the History Server's REST API (10.4) which is the same data served over HTTP. **Watch:** event-log size scales with task count (a 100k-task app ≈ 100–500 MB of JSON); on object stores, the writer's flush batching (`spark.eventLog.logStageTaskMetrics` off in 4.x reduces size) and S3 list-after-write consistency affect History Server freshness.

## 10.3 The History Server — what it actually is

`org.apache.spark.deploy.history.HistoryServer`: a Jetty app that (a) **lists** `spark.eventLog.dir`, (b) **replays** logs into StatusTracker-equivalent structures on demand (cached in `spark.history.fs.cleaner.*`-managed cache), (c) serves the same UI/REST as the live driver. Mechanics platforms care about:
- **`spark.history.fs.logDirectory`** — the dir to list; **`spark.history.fs.update.interval`** (10 min default) — how often new logs appear; **`spark.history.fs.cleaner.enabled`** — retention GC (set it or the dir grows forever).
- **Replay cost:** large logs replay slowly (seconds–minutes); the **REST API** (`/api/v1/applications/<app-id>` etc.) is the programmatic surface — a platform building a query-insight product typically serves from the event log directly (10.2) rather than proxying the History Server's REST, because the HS adds latency and a single-process bottleneck.
- **Streaming ingestion pattern (the platform-native one):** tail `spark.eventLog.dir` (S3 event notifications / Kafka topic fed by log shippers) → parse `SparkListener*` events → store in your own schema. This is exactly the collector pattern pganalyze uses for Postgres, and the pattern for any "Spark Insights" product. The History Server is the *reference implementation* of this ingestion, not the only one.
- **Multiple clusters:** one History Server per `spark.history.fs.logDirectory`; multi-cluster platforms either mount all clusters' logs into one dir (namespace by path) or run one HS per cluster behind a router.

## 10.4 The REST APIs (the programmatic surfaces)

- **Driver live UI REST:** `http://<driver>:4040/api/v1/...` — `/applications/[<app>]/jobs`, `/stages`, `/stages/<stage>/<version>/taskSummary`, `/storage`, `/environment`, `/metrics/json`. Available only while the app runs. The `environment` endpoint is the fastest way to verify *effective* config (Ch. 1's precedence resolution).
- **History Server REST:** `http://<hs>:18080/api/v1/applications[/<app-id>[...]]` — same shape, post-hoc. Versioned API (v1 stable); the JSON schema mirrors StatusTracker.
- **Metrics system:** `.metrics.properties` (or `spark.metrics.conf`) defines sinks: `sink.prometheusServlet` (driver/executor `/metrics/executors/prometheus`), `sink.graphite`, `sink.csv`. Namespaced counters: `spark.app.<name>.<executor>.<metric>` — executor memory (on/off heap, execution/storage used), shuffle service metrics (fetch wait, open block count — the ESS health source), JVM metrics (heap, GC per Ch. 7). **What metrics can't answer:** anything about *which query* — metrics are per-executor aggregates; query attribution comes from the event log (10.2).

## 10.5 What each source can and cannot answer (the reference table)

| Question | Source |
|---|---|
| "Why was query X slow?" | Event log SQL events + task metrics (10.2); live REST if running |
| "Is executor pool healthy?" | Metrics system (memory, GC); ESS metrics (fetch wait) |
| "What config did app Y actually run with?" | `SparkListenerEnvironmentUpdate` / `/environment` |
| "How many tasks did stage Z have / task duration distribution?" | Event log `SparkListenerTaskEnd` / `/stages/<s>/<v>/taskSummary` |
| "What did app Y's physical plan look like?" | Event log SQL events (executed plan incl. AQE, Ch. 5) |
| "Which tables did query X read?" | Event log SQL plan (analyzed plan's CatalogTable locations, Ch. 1/5) |
| "Is the cluster queue full?" | YARN RM API / K8s metrics — **not** Spark |
| "Did the driver OOM?" | Driver logs (Ch. 2) + event log ApplicationEnd; metrics JVM heap |

## Hands-on

**The four queries every platform product starts with** (History Server REST, 10.3):

```bash
curl -s http://hs.acme.com:18080/api/v1/version | jq -r .spark.version
curl -s "http://hs.acme.com:18080/api/v1/applications?minDate=2026-12-01" | \
  jq '.[] | {id, name, startTime, attempts: (.attempts | length)}'
curl -s "http://hs.acme.com:18080/api/v1/applications/<APP>/sql?details=false" | \
  jq '.[] | {id, description: ((.description // "")[0:60]), duration}'
curl -s "http://hs.acme.com:18080/api/v1/applications/<APP>/stages?status=FAILED" | \
  jq '[.[].stageId]'
```

`/sql` is the query registry (one row per action, 10.2) — the join key for a query-insight product; `details=true` adds the physical plan per query.

**metrics.properties** (10.4) — the fleet-wide push:

```properties
# metrics.properties, mounted into every driver and executor
*.sink.prometheus.class=org.apache.spark.metrics.sink.PrometheusSink
*.sink.prometheus.properties=host 0.0.0.0 port 10000
*.sink.prometheus.level=INFO
```

**The 4.x ingestion check** (10.2):

```bash
hdfs dfs -ls s3a://spark-logs/ | head
# 3.5:  app-20261201.../0.eventlog                       (one file per app attempt)
# 4.0+: app-20261201.../0.eventlog, 1.eventlog, 2.eventlog  (rolling, spark.eventLog.rolling.maxFileSize)
# A collector that assumes one file per app silently stops ingesting after the first part on 4.x.
```

## Self-check
1. An app died 3 days ago; you need its task-level spill metrics. Which source, and what must have been true? *(Event log (or HS REST over it); `spark.eventLog.enabled=true` at runtime and the log retained.)*
2. What's the 4.x event-log change that breaks naive parsers? *(Log rotation → multiple part-files per app with a SparkListenerLogRoll marker.)*
3. Where do you get *effective* config for a running app, and why not from the submit script? *(Driver `/environment` REST or `SparkListenerEnvironmentUpdate` — config precedence (Ch. 1) means the submit script isn't the truth.)*
4. A query-insight product wants per-query plans + per-operator row counts. Which event types? *(SparkListenerSQLExecutionStart/End + SQLAdaptiveExecutionUpdate — the SQL event family.)*
5. Why do platforms ingest event logs directly instead of proxying the History Server REST? *(HS replay latency + single-process bottleneck; ingestion gives queryable storage and multi-cluster joins.)*
