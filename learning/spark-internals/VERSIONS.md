# Version Reference — Spark 3.5.x vs 4.x

**Purpose:** the consolidated version matrix behind the inline **4.x** markers in every chapter. The chapters describe 3.5.x behavior as the baseline and mark 4.x deltas inline; this file is the single place to audit "what changes when we upgrade" — the question every platform team asks, because fleets run 3.3–4.3 simultaneously and every behavior is version-gated.

**Release lines (verified on spark.apache.org, 2026-12-14):**

| Line | Latest | Status | What it is |
|---|---|---|---|
| 3.5.x | 3.5.10 | maintenance (last 3.x line) | the baseline this primer describes |
| 4.0.x | 4.0.5 | maintained | **the breaking release** — platform contract changed (JVM, Scala, parser, Connect, RDD status) |
| 4.1.x | 4.1.4 | maintained | the engine-internals release — Liquid Shuffles, new UI default |
| 4.2.x | 4.2.1 | maintained | incremental |
| 4.3.x | 4.3.0 | current | incremental |

**The rule of thumb:** **4.0** changed the *platform contract* (what you build on), **4.1+** changed the *engine internals* (how shuffle and the UI work). A 3.5 → 4.0 upgrade breaks tooling; a 4.0 → 4.1 upgrade changes performance characteristics.

---

## The matrix

| Area | 3.5.x | 4.x | Chapter |
|---|---|---|---|
| **Java** | 8 / 11 / 17 | **17+ required** (8/11 dropped); Java 21 supported from 4.1 | 7 |
| **Scala** | 2.12 / 2.13 | **2.13 only** (2.12 dropped) | 1 |
| **Python** | 3.8+ | 3.9+ | 1 |
| **RDD API** | fully supported | **deprecated → maintenance mode**; DataFrame/Dataset is *the* API | 1, 3 |
| **Spark Connect** | opt-in client (3.2+) | **default client architecture** — classic local PySpark/Scala is the legacy path | 11 |
| **SQL parser** | ANTLR `SqlBase.g4` | **new parser** (SparkSqlParser2); `spark.sql.parser.legacy.enabled=true` reverts; extensions that matched parser ASTs stop firing | 5 |
| **CSV/JSON sources** | V1 implementations | **V2-based implementations by default**; `spark.sql.sources.useV1SourceList=csv,json` reverts | 8 |
| **Legacy flags** | many `spark.sql.legacy.*` exist as opt-ins | a batch of them **flipped to the new behavior as default** (timestamp parsing, etc.) — SQL results can differ after upgrade | 5 |
| **Hive metastore** | 2.3.x default (+ 3.x via flag) | **2.3.x dropped** — Hive 3.x/4.x metastore only | 8.3 |
| **Event log** | one file per app attempt | **rolling multi-part logs** (`spark.eventLog.rolling.maxFileSize`) — collectors that assume one file per app break | 10 |
| **Web UI** | legacy Bootstrap UI | **new React UI** (opt-in in 4.0 via `spark.ui.newUI.enabled`, default in 4.1) — never scrape either | 10 |
| **Shuffle** | sort-based + consolidated files; ESS since 3.2 | **+ Liquid Shuffles (4.1)** — shuffle state in storage, fetch-failure class disappears | 4 |
| **Structured Streaming** | preview 7.x | preview numbering tracks releases: 8.x (4.0), 9.x (4.1), 10.x (4.2), 11.x (4.3) | 3 |
| **SparkR** | deprecated | **removed** (use PySpark / sparklyr) | 1 |
| **Pandas API on Spark** | — (Koalas lived at Databricks) | **ships in core** | 3 |
| **VARIANT type** | — | **preview** (semi-structured without parsing) | 6 |
| **Table formats** | Delta 3.x / Iceberg ≤ 1.6 | Delta 4.0 / Iceberg 1.7+ (format↔engine compat matrices matter more than the Spark version) | 8.3 |
| **REST APIs** | `/api/v1` (stable) | `/api/v1` unchanged — the stable contract across the boundary | 10 |
| **AQE** | default on (since 3.2) | on, with additional rules per release | 5 |

---

## The 4.0 breaking changes in detail (the tooling-breakers)

Ranked by how much they break tertiary platforms:

1. **Event-log rolling** (Ch 10.2) — every one-file-per-app ingestion assumption breaks. Fix: ingest all `N.eventlog` part files; the HS and `EventLogReader` handle the directory, custom parsers usually don't.
2. **Parser rewrite** (Ch 5.1) — extensions that injected rules matching parser-AST shapes stop firing; extensions on the *analyzed* plan are fine. Audit `SparkSessionExtensions` injectRule implementations for parser-AST matching.
3. **Java 17 requirement** (Ch 7) — rebuild every base image; Java 8/11 jars and `--add-opens` flag sets change.
4. **RDD deprecation** (Ch 1/3) — audit product surface for RDD-only APIs (`SparkContext.*`, `binaryFiles`, GraphX); the DataFrame equivalents exist for most.
5. **SparkR removal** — R users move to PySpark or sparklyr.
6. **Hive 2.3 dropped** (Ch 8.3) — metastore upgrade to 3.x/4.x is a prerequisite, not a side effect.
7. **Legacy-flag flips** (Ch 5) — SQL that ran on 3.5 can return different results on 4.0 (timestamp parsing, CSV/JSON handling). Regression-test SQL text, not just job success.
8. **Spark Connect default** (Ch 11.2) — PySpark sessions change architecture; some `SparkContext` methods aren't in Connect; audit client code.

## The 4.1+ engine changes

- **Liquid Shuffles** (Ch 4) — shuffle data in storage instead of executor-local files; fetch failures and the DA↔shuffle coupling disappear; MapStatus shrinks. Check `spark.shuffle.provider` before diagnosing 4.1+ shuffles with 3.x instincts.
- **New web UI default** (Ch 10) — the React UI replaces the Bootstrap UI as default; the REST API is unchanged (the reason this primer says never parse UI HTML).
- **Columnar shuffle + AQE improvements** — per-release performance deltas; re-benchmark before/after upgrades rather than assuming.

## Migration checklist (platform team, 3.5 → 4.x)

- [ ] Rebuild base images on Java 17 (pin digests)
- [ ] Recompile extensions/jobs against Scala 2.13 + 4.x APIs
- [ ] Audit `SparkSessionExtensions` for parser-AST rules (rewrite to analyzed-plan rules)
- [ ] Update event-log ingestion for multi-part logs (test on a 4.0 app dir)
- [ ] Audit RDD usage; migrate product surface to DataFrame APIs
- [ ] Upgrade Hive metastore to 3.x/4.x (or move to a V2 catalog)
- [ ] Regression-test SQL results (legacy-flag flips), not just job status
- [ ] Check Delta/Iceberg compat (Delta 4.0 / Iceberg 1.7+ for Spark 4.x)
- [ ] Decide the Connect adoption plan (client migration, session model)
- [ ] Re-run the config audit — defaults moved (Ch 1's precedence model applies to the new defaults)

## Feature detection (the pattern that survives version skew)

```python
v = spark.version                       # "3.5.10", "4.0.5", "4.1.4", "4.2.1", "4.3.0"
major, minor = int(v.split(".")[0]), int(v.split(".")[1])

if major >= 4 and minor >= 1:
    check_liquid_shuffle_provider()     # Ch 4
if major >= 4:
    ingest_rolled_event_log(app_dir)    # Ch 10.2
```

Via REST (no code in the driver): `GET /api/v1/applications/<APP>/environment` → `sparkProperties` includes `spark.version` and every effective config — the audit source for a whole fleet (Ch 10.1).

## Where the markers live, by chapter

| Chapter | 4.x content |
|---|---|
| 1 | RDD deprecation, Connect default, Scala 2.13 |
| 2 | (submission path stable; event-log format delta noted) |
| 3 | preview numbering, Pandas API on Spark |
| 4 | Liquid Shuffles, MapStatus shrink |
| 5 | parser rewrite, legacy-flag flips, `spark.sql.parser.legacy.enabled` |
| 6 | VARIANT type |
| 7 | Java 17, off-heap defaults |
| 8 | V2 CSV/JSON, directory allocation protocol, V2 sources |
| 9 | (K8s improvements; ESS→liquid for DA) |
| 10 | event-log rolling, new UI, REST unchanged |
| 11 | Connect as the embedding surface; version-skew trap |
