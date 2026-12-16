# Spark Internals — A Training Set

**Audience:** platform/infrastructure engineers and senior data engineers who already know how to submit a Spark job and tune `spark.sql.shuffle.partitions`, and want the layer beneath that: what the engine actually does with an operator, how the pieces interact, and what a team building *tertiary* platforms (history servers, schedulers, lineage tools, query-insight products, orchestration built on top of Spark) needs to know that application guides never cover.

**Style:** a training set. Each chapter is a self-contained lesson with a stated scope, the mechanism explained at the level of data structures and protocols, "what to watch" boxes for operators, and self-check questions. Chapters build on each other but can be read standalone by someone who already has the prerequisite.

**Version baseline:** written against Spark 3.5.x behavior with Spark 4.x deltas called out inline (marked **4.x**). Where behavior changed between 3.0 and 3.5, the chapter says which version introduced what — platform teams always run a version skew and need to know which behaviors are version-gated. The consolidated **3.5.x vs 4.0/4.1/4.2/4.3 matrix** lives in [VERSIONS.md](VERSIONS.md): every area (Java, Scala, parser, RDD status, Connect, event log, UI, shuffle, table formats) side by side, the 4.0 breaking-change ranking, and the migration checklist.

**Hands-on:** every chapter has a **Hands-on** section with runnable material — `spark-submit` invocations, `EXPLAIN` outputs to read, REST curls with sample JSON, config blocks, sizing arithmetic — sized for a 15-minute lab on any cluster.

## How to read this

- **Chapters 1–3** are the execution model: the object hierarchy, the lifecycle of a job, and the operator taxonomy. Everything else assumes these.
- **Chapters 4–6** are the engine core: shuffle, Catalyst/optimizer, physical operators. This is the "internals" most people mean when they say Spark internals.
- **Chapters 7–8** are the runtime substrate: memory and fault tolerance/write paths.
- **Chapters 9–11** are the platform view: deployment and Kubernetes, observability, and the API surfaces that tertiary platforms build on.

## Chapters

| # | Chapter | Covers |
|---|---------|--------|
| 1 | [Architecture and Object Model](chapters/01-architecture-and-object-model.md) | SparkSession → DataFrame → logical plan → RDD → Task; driver/executor/cluster-manager roles; the object hierarchy and who owns what |
| 2 | [The Lifecycle of a Job](chapters/02-lifecycle-of-a-job.md) | From `spark-submit` to FINISHED: submission modes, DAGScheduler stage splitting, TaskSchedulerImpl, scheduler backend, task launch, status reporting |
| 3 | [Operator Taxonomy](chapters/03-operator-taxonomy.md) | Transformations vs actions, narrow vs wide dependencies, the full DataFrame/Dataset operator surface, RDD-level operators, streaming operators |
| 4 | [Shuffle](chapters/04-shuffle.md) | Hash → sort-based → consolidated shuffle, MapOutputTracker, fetch protocol, shuffle services, **4.x** Liquid Shuffles, skew and the compression/format stack |
| 5 | [Catalyst and Query Optimization](chapters/05-catalyst-and-optimization.md) | The four transformations, RBO rules, CBO and statistics, AQE (runtime replanning), and what optimizer changes mean for platform teams |
| 6 | [Physical Operators and Execution](chapters/06-physical-operators.md) | Scans and file pruning, the three join implementations, aggregate operators, Tungsten, whole-stage codegen, `EXPLAIN` anatomy |
| 7 | [Memory Management](chapters/07-memory-management.md) | Unified memory model, on/off-heap, execution vs storage pools, spilling mechanics, GC selection, the sizing arithmetic |
| 8 | [Fault Tolerance and the Write Path](chapters/08-fault-tolerance-and-write-path.md) | Lineage and checkpointing, task/stage retry semantics, the FileSource V1 write protocol and the S3 two-phase-commit problem, V2 Data Sources, output committers |
| 9 | [Deployment, Kubernetes, and Sizing](chapters/09-deployment-kubernetes-sizing.md) | Deploy modes, resource scheduling math, Kubernetes specifics (pods-per-executor, ephemeral volumes, sidecars), dynamic allocation and its interaction with shuffle |
| 10 | [Observability and Event Telemetry](chapters/10-observability-and-telemetry.md) | Event log schema and lifecycle, the History Server internals, REST API, metrics system, and what each source can and cannot answer |
| 11 | [Tertiary Platforms — Building on Top of Spark](chapters/11-tertiary-platforms.md) | The API surfaces (History Server, SQL/Thrift Server, Spark Connect, REST), multi-tenancy patterns, integration architecture patterns, and the traps |

## Suggested learning paths

- **New platform engineer, week 1:** 1 → 2 → 3 → 9
- **Query/perf engineer:** 3 → 4 → 5 → 6 → 7
- **Building a tool on top of Spark:** 2 → 10 → 11 (+ 8 if the tool ingests query results)
- **SRE/oncall for a Spark fleet:** 2 → 7 → 9 → 10

## Conventions used

- `spark.*` config keys are written in code font; every config mentioned is real and its default is stated where it matters.
- **≤3.5** / **4.0+** markers flag behavior that differs across the version boundary; [VERSIONS.md](VERSIONS.md) is the consolidated reference behind every marker.
- **Hands-on** sections contain runnable commands/snippets (spark-submit, SQL + EXPLAIN, REST curls, YAML, config blocks) — not pseudocode; each is verified against the syntax the chapter describes.
- "Watch" boxes list the observable symptoms that indicate the mechanism is misbehaving — the things that show up in dashboards and postmortems.
- Self-check questions at the end of each chapter have answers inline (collapsed under the questions) so the chapter doubles as review material.
