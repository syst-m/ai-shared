# Chapter 11 — Tertiary Platforms: Building on Top of Spark

**Scope:** the API surfaces a *platform built on Spark* uses — the History Server/REST (Ch. 10), the Thrift SQL Server, Spark Connect, the job-server pattern — plus the architecture patterns (multi-tenancy, session management, ingestion pipelines, lineage extraction) and the traps that only appear at platform scale. This is the synthesis chapter: everything from Ch. 1–10 in service of "we're building a product/platform whose substrate is Spark."

**Prerequisites:** all chapters; this one assumes you've read Ch. 10 (telemetry) and Ch. 5 (extensions).

---

## 11.1 What "tertiary platform" means here

- **Primary:** Spark itself (the engine).
- **Secondary:** the things you run Spark *on* — YARN, K8s, HDFS/S3, the container images (Ch. 9).
- **Tertiary:** the products you build *on top of* Spark's outputs and APIs — query-insight products, lineage tools, cost meters, job schedulers/orchestrators, notebook platforms, SQL gateways, data-quality frameworks, internal developer portals that surface Spark apps.

The tertiary platform's contract with Spark is: **consume its telemetry (Ch. 10), use its extension points (Ch. 5), respect its versioning (below), and never assume single-cluster topology.**

## 11.2 The API surfaces (the full menu)

| Surface | What it is | Use it for | Don't use it for |
|---|---|---|---|
| **Driver REST** (`:4040/api/v1`) | live app state | live app monitoring, effective-config audit | anything post-app (dies with app) |
| **History Server REST** (`:18080/api/v1`) | replayed app state | post-hoc app/query data, the reference schema | high-QPS serving (single-process, replay latency) |
| **Event log** (JSON-lines) | the durable record | ingestion pipelines (the pganalyze-collector pattern) | real-time (< flush interval latency) |
| **Thrift Server** (`spark-sql --thriftserver`, `thrift-server-port`) | Hive Thrift JDBC/ODBC front | SQL access for BI tools, gateway products | multi-tenant isolation (one session per connection, all sharing one SparkContext) |
| **Spark Connect** (4.x default; gRPC `spark-connect`) | remote client protocol | **the** modern embedding surface — embed Spark in a product without JVM-in-process; session isolation; polyglot clients | pre-3.x clusters (opt-in 3.2–3.x, default 4.0) |
| **SparkSessionExtensions** | in-process rule injection | RLS, masking, lineage tags, custom strategies | out-of-process products (it's in the driver JVM) |
| **QueryExecutionListeners** | in-process per-query hook | cost meters, query registries, plan capture | fleet-wide capture (per-driver only) |
| **SparkOperator CRD** (K8s) | declarative app lifecycle | platform app templates, scheduling, UI services | non-K8s clusters |

### Spark Connect — the one to study for new platforms
**4.x makes Connect the default client architecture** (the classic PySpark/Scala local path becomes "classic"). Architecture: client (Python/Scala/Java/R) → gRPC (`ConnectPlan` protocol) → **Connect Server** (runs inside the driver JVM) → normal SparkSession machinery. Platform consequences:
- **Session isolation:** Connect gives each client an isolated session (own temp views, own configs, own query cache) over one driver — the architectural fix for the Thrift Server's "everyone shares one SparkContext" problem. A gateway product built on Connect gets per-user sessions without per-user JVMs.
- **Embedding without a JVM:** a non-JVM product (Go/Rust/TS backend) can drive Spark via Connect's gRPC protocol directly — no JVM embedding, no shell-out to spark-submit. The wire protocol (`ConnectPlan` protobuf) is stable in 4.x; the *server* still requires a Spark deployment (it's not a standalone binary).
- **What moves:** UDF registration (`AddArtifact`), `SparkContext`-level APIs surface differently (some `sc.*` methods aren't in Connect — audit), streaming works, `toPandas` streams via Arrow. **Watch:** Connect adds a gRPC hop to every action — for interactive products, batch small actions (the `Collect` response size caps matter more).

## 11.3 Architecture patterns (the four products people build)

### Pattern A — The telemetry ingestion pipeline (the "Insights product")
```
drivers → event logs → (S3 notifications / Kafka topic / log shipper)
        → parser (EventLogReader or own) → store (Postgres/ClickHouse)
        → API + UI
```
- The pganalyze-collector pattern applied to Spark. Ingest `SparkListener*` events (Ch. 10.2), store the app→job→stage→task tree + SQL plans + metrics, serve query-style APIs.
- **Schema design:** the natural keys are `(app_id, job_id, stage_id, stage_attempt, task_id, task_attempt)` and `(app_id, execution_id)` for SQL. Everything else hangs off these. The 4.x log rotation (Ch. 10.2) forces `(app_id, part_file)` in the ingestion cursor.
- **Serving:** don't proxy the History Server at product scale (Ch. 10.3); serve from your store.

### Pattern B — The SQL gateway / query service
- Front: Thrift Server (BI tools) or Spark Connect (programmatic) or a custom gateway that *submits apps* (Pattern C).
- **The tenancy decision:** one SparkContext per tenant (isolation, cost) vs shared context + sessions (Connect) vs app-per-query (latency). The decision table: interactive BI → shared context + Connect sessions; batch jobs → app-per-job (Pattern C); mixed → Connect with per-team drivers.
- **Injection:** RLS/masking via `spark.sql.extensions` column rules (Ch. 5.4) — applied at the driver, so the gateway must control the driver's extension config, not the user's.

### Pattern C — The scheduler/orchestrator (the "Airflow-of-Spark" or job platform)
- Submits apps via spark-submit / SparkOperator CRD (Ch. 9.2), tracks them via driver REST (live) + event log (durable), builds queues/priorities via `spark.scheduler.mode=FAIR` pools (Ch. 2.2.2) or its own admission control.
- **The trap:** the orchestrator's view of "running" must reconcile three sources (submission success ≠ driver up ≠ executors registered ≠ tasks running — Ch. 2's sequence). Build the state machine on the *event log* + driver REST, not on the submit command's exit code.
- **Resource admission:** on YARN, queue capacity is the admission boundary (Ch. 9.1); on K8s, ResourceQuota + the operator's `SparkApplication` phase. A platform that submits without checking quota gets pending-pod pileups (Ch. 9.2).

### Pattern D — The lineage / catalog enrichment
- Sources: analyzed plans (Ch. 1/5 — `CatalogTable.location` per query), `SparkListenerSQLExecutionStart` (execution → SQL text → plan), table metadata from the metastore(s) (Hive + V2 catalogs, Ch. 8.3).
- **The join key problem:** linking a lineage edge to *which app* ran it requires the app_id (event log) ↔ query (SQL events) ↔ table (plan) chain — all three exist in the event log; the metastore alone can't give you "who read this table."
- **4.x:** the parser change (Ch. 5.1) breaks SQL-text→plan assumptions for extensions that matched parser ASTs; use the analyzed plan, not the parser output.

## 11.4 The traps (platform-scale only)

1. **Version skew is permanent.** Fleets run 3.3–4.1 simultaneously; every behavior in this primer is version-gated (the **4.x** markers are the audit checklist). A platform feature must declare its minimum version or feature-detect (via `spark.version` from the environment event).
2. **The driver is the bottleneck and the single point of loss** (Ch. 1/2/8). Every platform feature that adds driver work (listeners, extensions, big broadcasts, collects) must be measured against driver memory/CPU budgets.
3. **Event log volume scales with task count** (Ch. 10.2) — a 10k-app/month fleet needs log retention policy, compression, and a store sized for task-level rows (millions/month).
4. **Config precedence** (Ch. 1) means the platform's `spark-defaults.conf` is policy, `--conf` is app override, and runtime `spark.conf.set` is user override — a platform that needs *enforced* config (not defaults) must use extensions (Ch. 5.4) or the operator's CRD validation, because defaults are overridable by design.
5. **Table formats are the real storage contract** (Ch. 8.3): on S3/ADLS, Delta/Iceberg are the de facto commit layer; a platform's table metadata strategy (which catalogs, which format) is a bigger architecture decision than the Spark version.
6. **Don't parse the UI HTML.** The REST APIs and event log are the stable contracts; the UI markup changes.
7. **Kubernetes networking** (Ch. 9.2): NetworkPolicies, mesh exclusion, port ranges — the #1 "works here, fails there" source.

## 11.5 The capstone checklist (what a Spark platform team ships)

- [ ] Base images per Spark version (pinned digests) + user-code mount strategy (Ch. 9.4)
- [ ] `spark-defaults.conf` policy set: shuffle partitions (or AQE-on), compression codec, static→dynamic partition overwrite, locality.wait for object stores, GC flags (Ch. 1/4/7/8)
- [ ] Event log enabled everywhere + retention policy + ingestion pipeline (Ch. 10)
- [ ] History Server (or your ingestion store) serving post-hoc queries (Ch. 10.3)
- [ ] Metrics exported (Prometheus) from driver + executors + ESS (Ch. 10.4)
- [ ] Extension injection for governance (RLS/masking/tags) (Ch. 5.4)
- [ ] App submission path: operator CRD templates (K8s) or queue policy (YARN) (Ch. 9)
- [ ] DA policy: on batch / off streaming; ESS or liquid shuffles (Ch. 4/9.3)
- [ ] Version upgrade process with the **4.x** audit list (parser, log rotation, RDD deprecation, Java 17) (Ch. 5/10/1/7)
- [ ] Runbook: the Watch boxes from every chapter as the triage tree (queued jobs → Ch. 2; stragglers → Ch. 4; OOMs → Ch. 7; fetch failures → Ch. 4; plan regressions → Ch. 5; pod evictions → Ch. 9)

## Hands-on

**Version feature-detection** (11.4's trap in three lines):

```python
v = spark.version                       # "3.5.10" or "4.1.4" — gate every version-gated feature on this
if int(v.split(".")[0]) >= 4:
    ingest_rolled_event_log(app_dir)    # multi-part event logs (Ch 10.2) — a one-file parser stalls silently
```

**The Connect session** (11.2) — embedding without a JVM:

```python
spark = SparkSession.builder.remote("sc://gateway.acme.com:15002").getOrCreate()
spark.sql("SELECT 1").collect()         # gRPC ConnectPlan -> Connect Server inside the driver JVM
```

**The orchestrator's state-machine inputs** (Pattern C, 11.3):

```bash
curl -s localhost:4040/api/v1/applications/<APP> | \
  jq '.attempts[0] | {startTime, endTime}'   # live: driver REST; durable: History Server REST —
# a submit exit code of 0 is not proof of a running app (11.3's trap)
```

## Self-check
1. You're building a query-insight product for a 4.x fleet. Name the ingestion source and the schema keys. *(Event log SQL event family; keys (app_id, execution_id) for queries, (app_id, job, stage, attempt, task, attempt) for tasks; handle 4.x rotated part-files.)*
2. Why does a Thrift Server give worse tenant isolation than Spark Connect? *(Thrift: all connections share one SparkContext (temp views, configs, cache collide); Connect: isolated sessions per client over one driver.)*
3. Your platform needs to *enforce* a config, not default it. Why aren't defaults enough, and what do you use? *(Config precedence (Ch. 1) lets users override defaults; enforce via extensions (Ch. 5.4) or operator CRD validation.)*
4. An orchestrator marks apps "failed" that are actually running. What's the likely bug? *(Building state on submit-command exit code instead of driver REST + event log (Ch. 2's sequence / Pattern C trap).)*
5. What single 4.x change breaks the most platform tooling, and why? *(Event-log rotation (multi-part files) — every one-file parser assumption breaks; Ch. 10.2.)*
