# Benchmarks

`zig-search` includes five benchmark harnesses covering end-to-end HTTP comparisons, vector/hybrid search, embedded Bun FFI, engine micro-benchmarks, and sustained load testing:

1. **Head-to-head HTTP comparison (`bench/head-to-head.ts`)** — compares `zig-search` (native HTTP, Typesense-compat HTTP, and Meilisearch-compat HTTP) against real **Typesense** and **Meilisearch** servers across 19 targeted query shapes (including geo radius, geo distance sort, negation, numeric range, low/high-cardinality facets, 1–2 typos, 1–2 letter prefixes, deep pagination), 200 distinct mixed queries, 8-client concurrent QPS, and live single-document upserts.
2. **Vector & Hybrid HTTP benchmark (`bench/vector-hybrid.ts`)** — measures `int8` and `binary` HNSW indexing throughput, RAM/disk footprint, pure kNN, 20%-selectivity filtered kNN, and hybrid lexical + vector RRF search over HTTP.
3. **Embedded Bun FFI benchmark (`bench/embedded.ts`)** — measures zero-network, in-process indexing, search latency, and hard-link point-in-time snapshots via `EmbeddedCollection`.
4. **Zig engine micro-benchmarks (`bench/main.zig`)** — 14 `zig-bench` inner-loop benchmarks covering tokenization, ASCII/UTF-8 folding, fast JSON document parsing, LZ4 compress/decompress, FST exact/prefix/Levenshtein-1/Levenshtein-2 walks, 1M posting scan/advance, and 10k × 128d `int8`/`binary`/filtered HNSW search.
5. **Sustained HTTP load generator (`tools/load.zig`)** — drives fixed-rate HTTP QPS with coordinated-omission-aware scheduled latency tracking.

## Running the Head-to-Head Benchmark

Build a release binary of `zig-search` first (never benchmark a Debug build):

```sh
zig build -Doptimize=fast
```

Make sure `typesense-server` and `meilisearch` are on your `PATH` (or pass `--typesense-bin` / `--meilisearch-bin`, or connect to running instances with `--typesense-url` / `--meilisearch-url`):

```sh
# Standard 100k-document 3-way run (zig-search vs Typesense vs Meilisearch)
bun run bench:h2h -- --docs 100000 --iters 40 --threads 4

# Include zig-search's drop-in Typesense & Meilisearch compatibility APIs
bun run bench/head-to-head.ts --docs 100000 --iters 40 --threads 4 \
  --engines zig-search,zig-search-typesense,zig-search-meilisearch,typesense,meilisearch \
  --out zig-out/head-to-head.json --markdown
```

### Head-to-Head Options

| Flag | Default | Description |
|---|---|---|
| `--docs <n>` | `100000` | Number of deterministic street + geo documents (~41,000 unique terms at 100k) |
| `--iters <n>` | `40` | Timed iterations per targeted query category (after 5 warmup iterations) |
| `--mixed <n>` | `200` | Number of distinct mixed queries sampled from real corpus documents |
| `--concurrency <n>` | `8` | Parallel HTTP clients for concurrent throughput test |
| `--concurrent-requests <n>` | `800` | Total requests executed across concurrent clients |
| `--live-upserts <n>` | `15` | Sequential single-document live upserts measured end-to-end |
| `--threads <n>` | `4` | Server worker/indexing threads passed to every engine |
| `--batch-size <n>` | `5000` | Documents per bulk-import HTTP batch |
| `--engines <csv>` | `zig-search,typesense,meilisearch` | Engines to run sequentially (`zig-search`, `zig-search-typesense`, `zig-search-meilisearch`, `typesense`, `meilisearch`) |
| `--no-sync` | off | Disable `F_FULLFSYNC` on `zig-search` (off by default so `zig-search` runs with full durability) |
| `--estimated-count` | off | Use `count: false` on `zig-search` native search (off by default so `zig-search` computes exact counts like Typesense) |
| `--out <path>` | none | Write full machine/config/percentile JSON report to file |
| `--markdown` | off | Print GitHub-Flavored Markdown tables to stdout |
| `--dataset <jsonl,...>` | none | Index a real street dataset instead of the synthetic corpus: MapsHQ release `streets-*.jsonl` files (decompressed), comma-separated. Streamed from disk; `--docs` caps the count, otherwise every document is used |
| `--dataset-name <name>` | `dataset` | Label recorded in the JSON report (for example the MapsHQ release id) |

### Real datasets (MapsHQ releases)

```sh
# Decompress a release's street files, then index all of them (15M+ documents)
zstd -d streets-*.jsonl.zst
bun run bench/head-to-head.ts --dataset streets-eu-central.jsonl,streets-eu-west.jsonl,... \
  --dataset-name mapshq-2026-12-13.2 --engines zig-search,typesense --threads 4 --out mapshq.json --markdown
```

Each street maps to the benchmark schema as `name` = `d_street`, `city` = `d_locality`, `country`, `importance` and `location`. The converted corpus is written once to a temporary NDJSON file and streamed to each engine, so the client never holds the corpus in memory. Duplicate ids and rows without a name or location are dropped and counted in the report. Targeted queries keep their shapes; expected hits are resolved from the dataset (for example the highest-importance "Hopeman Close" in GB), importance ranges are rescaled to the dataset's distribution, and a query the dataset cannot answer is reported as unverified instead of aborting the run.

### Fairness & Verification Guarantees

- **Isolated sequential execution:** Each engine runs alone in its own detached process group with a fresh temporary data directory, and is terminated (`SIGKILL` to the process group) and cleaned up before the next engine starts.
- **No query caching:** `zig-search` runs with `--cache-mb 0`, Typesense runs with `--cache-num-entries 0` and `use_cache=false`, and Meilisearch has no HTTP result cache.
- **Uncompressed replies:** Every engine is asked for `Accept-Encoding: identity`. On Linux, a compressed reply over a kept connection can wait 40 ms for the client's delayed ACK, which has nothing to do with the search.
- **End-to-end indexing completion:** Every engine is timed until all documents are searchable, and the harness asserts `indexedDocs === docs` via each engine's stats API before running queries.
- **Query & live-write verification:** Targeted exact/prefix/typo queries verify expected document IDs, the 200-query mixed workload verifies real document hits, and live upserts verify immediate search visibility.

## Vector/Hybrid, Embedded FFI, Micro-Benchmarks & Load Generator

```sh
# Vector kNN (int8 & binary), filtered kNN, and hybrid RRF over HTTP
bun run bench:vec -- --docs 10000 --dims 128 --iters 40

# Embedded Bun FFI benchmark (zero HTTP; requires `zig build lib -Doptimize=fast`)
bun run bench:embedded -- --docs 50000 --iters 100

# 14 Zig engine micro-benchmarks (ReleaseFast)
zig build bench -Doptimize=fast -- zig-out/bench.json

# Sustained fixed-rate HTTP load test against a running zig-search server
zig build load -Doptimize=fast -- 8108 streets queries.txt --key <admin-key> --rps 1000 --connections 8 --seconds 30
```
