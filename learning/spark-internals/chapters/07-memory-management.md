# Chapter 7 — Memory Management

**Scope:** how Spark manages JVM and off-heap memory on the executor — the unified memory model, the on/off-heap split, execution vs storage pools, spilling mechanics, GC selection, and the sizing arithmetic platforms use to right-size fleets.

**Prerequisites:** Chapters 1, 4, 6.

---

## 7.1 The three memory regions of an executor JVM

```
Executor JVM (-Xmx = spark.executor.memory)
├─ Reserved (300 MB, hardcoded)          ← Spark internals: UI, netty buffers
├─ User memory                           ← user code: UDF objects, Python worker buffers
└─ Unified memory (the rest)             ← MemoryManager's domain
   ├─ Execution memory                   ← shuffle buffers, joins, sorts, aggregations, Python/UDF exec
   └─ Storage memory                     ← cached blocks (cache()/broadcast), shuffle files (on-heap mode)
```

The **unified** model (SPARK-11750, since 1.6; the only model now) means the execution/storage boundary is *soft*: storage can evict to make room for execution, and execution can spill to make room for storage. The hard boundary is `spark.memory.fraction` (default **0.6** of heap after the 300 MB reserve) and `spark.memory.storageFraction` (default 0.5 of unified — the floor below which storage won't shrink).

The practical consequence platforms hit constantly: **the default 0.6 fraction means a 10 GB executor has ~5.8 GB of usable unified memory, and raising `-Xmx` past ~31 GB triggers compressed-OOP loss** (see 7.4). The sizing arithmetic in 7.5 is the job.

## 7.2 On-heap vs off-heap

- **On-heap (default):** everything lives in the JVM heap; cached blocks are JVM objects (or serialized bytes with `MEMORY_AND_DISK_SER`); GC scans them all.
- **Off-heap (`spark.memory.offHeap.enabled=true`, `spark.memory.offHeap.size=N`):** a native memory pool (allocated via `sun.misc.Unsafe`, managed by Spark's `MemoryManager`) *outside* the GC's view. Execution memory can be satisfied off-heap, so shuffle/join/sort buffers don't bloat the heap → **GC pauses shrink** and memory usage becomes predictable (no JVM object overhead — a 10-byte string is not 48 bytes).
- **The catch:** off-heap memory is *not* covered by `-Xmx`; it must fit in the container's memory limit alongside the heap. On YARN/K8s, `spark.executor.memoryOverhead` (or `spark.kubernetes.executor.*`) must cover off-heap + native (netty, Python workers, glibc arenas) or the container is killed at the *OS* level while the JVM looks healthy. The canonical formula: `container = Xmx + offHeap.size + max(384 MB, 10% × Xmx)` — and `spark.executor.memoryOverhead` is the knob for the non-heap part.
- **4.x:** off-heap is the direction of travel (Tungsten-native), and the **managed memory** APIs (`MemoryAllocator`) are the only supported path; `spark.memory.offHeap.enabled` remains opt-in but is the recommended production setting for large-executor fleets.

## 7.3 Spilling — the mechanics

When an operator's memory request can't be satisfied (and can't evict enough storage), it **spills**: writes its in-memory state to local disk as a sorted run (shuffle: Ch. 4's spill files; sort: external merge sort runs; agg: sorted spill files), then merges at read time. Mechanics that show up in metrics:

- **Spill files** go to `spark.local.dir` (comma-separated disks; on K8s, the emptyDir/hostPath volume). Spill I/O is synchronous — a spilling task's wall time includes its disk writes.
- **Metrics:** `memoryBytesSpilled` / `diskBytesSpilled` per task (the UI's Spill columns; event-log `TaskMetrics`, Ch. 10). The diagnostic pattern: high spill + high GC time → memory-bound task; fix by *more memory per core* (fewer cores or bigger executor), not more cores.
- **Spill compression:** shuffle spills use `spark.io.compression.codec` (Ch. 4); `spark.sql.shuffle.spillCompression` (4.x) decouples spill codec from shuffle codec.
- **Watch:** "task spills 40 GB" usually = one giant partition (skew, Ch. 4) or `collect_list`-class unbounded state (Ch. 6.3) — not a memory-sizing problem. Fix the partition, not the heap.

## 7.4 GC selection — the platform-level decision

- **Serial vs Parallel vs G1 vs ZGC:** Spark defaults to the JVM default (ParallelGC on Java 8-11 era, G1 on 17+). **G1ZGC** (`-XX:+UseZGC -XX:+ZGenerational`) is the modern choice for large-executor fleets: sub-ms pauses at 32 GB+ heaps, at a CPU-throughput cost (~5-10%). For latency-sensitive fleets (query serving), ZGC on off-heap-heavy executors is the standard recipe; for throughput batch fleets, G1 usually wins on $/TB-processed.
- **The 31 GB cliff:** above ~31 GB heap, the JVM loses **compressed ordinary object pointers** — every reference becomes 8 bytes instead of 4, so effective capacity *drops* (a 40 GB heap holds less data than two 20 GB executors). The rule: **executors ≤ ~31 GB heap; scale out, not up.** (Exception: with ZGC/compressedOops tuning it's measurable but still real.)
- **GC metrics:** `spark.executor.metrics.*` and the event-log `TaskMetrics` include `jvmGcTime`; the UI shows GC time per task. Rule of thumb: GC > 10% of task time = resize (more memory per core, smaller partitions, or off-heap).
- **Java version gating:** Spark 3.5 supports 8/11/17; **4.x requires Java 17+** (8/11 dropped). Platform fleets on Java 8 are pinned to 3.x; the Java 17 move changes GC defaults and module-access rules (`--add-opens` lists in `spark-env.sh`/`spark-defaults.conf` — check the 4.x migration doc's JVM-flag table).

## 7.5 The sizing arithmetic (the platform job)

The standard right-sizing loop for a fleet:

1. **Start from cores:** `spark.executor.cores` 4–5 (more cores per executor = more shared-memory contention + bigger blast radius per executor loss; the 5-core default exists because >5 makes the scheduler's locality math worse and one OOM kills more tasks).
2. **Memory per core:** 4–8 GB/core for typical SQL (Tungsten is dense; 2 GB/core under-provisions, 16 GB/core wastes).
3. **Heap ≤ 31 GB** → with 5 cores: 20–25 GB heap is the sweet spot.
4. **Overhead:** `memoryOverhead = max(384 MB, 10% × heap)` + off-heap size + Python worker memory (`spark.sql.execution.pyspark.worker.memory` if PySpark-heavy).
5. **Container count from cluster math:** nodes × (node RAM − system reserve) ÷ container size; on YARN set `nodemanager.resource.memory-mb` to match, on K8s set pod requests = container size exactly (requests ≠ limits = throttling surprises).
6. **Validate with metrics:** task-time distribution (stragglers?), spill bytes, GC %, executor CPU (cgroup throttling via `container_cpu_cfs_throttled_periods_total` on K8s).

**Watch:** the "executor OOMKilled but JVM fine" pattern = container limit < heap + native (7.2 formula). The "executor exits with exit code 137" = same thing. The "executor exits with exit code 52/54" = JVM OOM (heap) — different fix (7.5 step 2).

## Hands-on

**The sizing arithmetic** (7.4) for `--executor-memory 16g` with default overhead:

```text
overhead       = max(384m, 0.1 × 16384m) = 1638m   # off-heap adds max(384m, 10%) MORE
JVM heap       = 16384m − 1638m           = 14746m
reserved       = 300m                                 # never available to Spark
unified        = 14746m − 300m            = 14446m
user           = 14446m − 300m            = 14146m
storage pool   = 0.5 × 14146m             = 7073m    # spark.memory.fraction=0.5 (3.x default)
execution pool = 14146m − 7073m           = 7073m
```

**Read the real numbers off a running app:**

```bash
curl -s localhost:4040/api/v1/applications/<APP>/stages/1/0/taskMetrics | \
  jq '.[0].memoryMetrics'
# {"peakExecutionMemory": 3221225472, "spillSize": 1073741824}
# 3.0 GB peak + 1.0 GB spilled on a 7.07 GB execution pool: the stage fits but spilled.
# Check skew (one task at 3 GB vs a 200 MB median) BEFORE resizing — Ch 7.3's Watch box.
```

**Off-heap execution** (the 4.x-relevant config block):

```properties
spark.memory.offHeap.enabled=true
spark.memory.offHeap.size=4g        # execution moves off-heap; storage stays on-heap
spark.executor.memoryOverhead=1g    # off-heap size is NOT carved from executor.memory —
                                    # size the container/pod for memory + overhead + off-heap
```

## Self-check
1. A 10 GB executor's usable unified memory is ~5.8 GB. Derive it. *(10 GB − 300 MB reserved = 9.7 GB × 0.6 fraction ≈ 5.8 GB; storage floor = 0.5 of that.)*
2. Why does a 40 GB single executor hold less than two 20 GB executors? *(Compressed-OOP loss above ~31 GB doubles reference size — ~10-30% capacity loss.)*
3. Off-heap enabled, container killed at OS level, JVM logs clean. What's missing? *(memoryOverhead not covering off-heap.size + native; container = Xmx + offHeap + overhead.)*
4. A task shows 40 GB spill and normal GC. Fix the heap or the data? *(The data — skew or unbounded agg state; heap is fine.)*
5. Which event-log field tells you GC pressure per task, and what's the threshold? *(TaskMetrics.jvmGcTime; >10% of task time = resize.)*
