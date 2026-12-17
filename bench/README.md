# Benchmarks

`zig-search` includes three benchmark harnesses:

1. **Head-to-head HTTP comparison (`bench/head-to-head.ts`)** — compares `zig-search` (native HTTP, Typesense-compat HTTP, and Meilisearch-compat HTTP) against real **Typesense** and **Meilisearch** servers on identical hardware, corpus, schema, and uncached HTTP queries.
2. **Engine micro-benchmarks (`bench/main.zig`)** — uses `zig-bench` to measure raw tokenization, FST dictionary lookups/prefix walks, bit-packed posting scans/skips, and 128-dim int8 HNSW recall@10 and search latency.
3. **Sustained HTTP load generator (`tools/load.zig`)** — drives fixed-rate HTTP QPS with coordinated-omission-aware scheduled latency tracking.

## Running the Head-to-Head Benchmark

Build a release binary of `zig-search` first (never benchmark a Debug build):

```sh
zig build -Doptimize=fast
```

Make sure `typesense-server` and `meilisearch` are on your `PATH` (or pass `--typesense-bin` / `--meilisearch-bin`, or connect to running instances with `--typesense-url` / `--meilisearch-url`):

```sh
# Standard 100k-document 3-way run (zig-search vs Typesense vs Meilisearch)
bun run bench/head-to-head.ts --docs 100000 --iters 50 --threads 4 --markdown

# Include zig-search's drop-in Typesense & Meilisearch compatibility APIs
bun run bench/head-to-head.ts --docs 100000 --iters 50 --threads 4 \
  --engines zig-search,zig-search-typesense,zig-search-meilisearch,typesense,meilisearch \
  --out zig-out/head-to-head.json --markdown
```

### Options

| Flag | Default | Description |
|---|---|---|
| `--docs <n>` | `100000` | Number of deterministic street documents (~41,000 unique terms at 100k) |
| `--iters <n>` | `50` | Timed iterations per targeted query category (after 5 warmup iterations) |
| `--mixed <n>` | `200` | Number of distinct mixed queries sampled from real corpus documents |
| `--concurrency <n>` | `8` | Parallel HTTP clients for concurrent throughput test |
| `--concurrent-requests <n>` | `800` | Total requests executed across concurrent clients |
| `--threads <n>` | `4` | Server worker/indexing threads passed to every engine |
| `--batch-size <n>` | `5000` | Documents per bulk-import HTTP batch |
| `--engines <csv>` | `zig-search,typesense,meilisearch` | Engines to run sequentially (`zig-search`, `zig-search-typesense`, `zig-search-meilisearch`, `typesense`, `meilisearch`) |
| `--no-sync` | off | Disable `F_FULLFSYNC` on `zig-search` (off by default so `zig-search` runs with full durability) |
| `--estimated-count` | off | Use `count: false` on `zig-search` native search (off by default so `zig-search` computes exact counts like Typesense) |
| `--out <path>` | none | Write full machine/config/percentile JSON report to file |
| `--markdown` | off | Print GitHub-Flavored Markdown tables to stdout |

### Fairness & Verification Guarantees

- **Isolated sequential execution:** Each engine runs alone in its own process group with a fresh temporary data directory, and is terminated (`SIGKILL` to the process group) and cleaned up before the next engine starts.
- **No query caching:** `zig-search` runs with `--cache-mb 0`, Typesense runs with `--cache-num-entries 0` and `use_cache=false`, and Meilisearch has no HTTP result cache.
- **End-to-end indexing completion:** Every engine is timed until all documents are searchable, and the harness asserts `indexedDocs === docs` via each engine's stats API before running queries.
- **Query result verification:** Targeted exact/prefix/typo queries verify that expected document IDs appear in the top hits, and the 200-query mixed workload verifies that real documents are returned.

## Engine Micro-Benchmarks & Load Generator

```sh
# Raw Zig engine micro-benchmarks (tokenization, FST, postings, int8 HNSW)
zig build bench -- zig-out/bench.json

# Sustained fixed-rate HTTP load test against a running zig-search server
zig build load -Doptimize=fast -- 8108 <admin-key> streets queries.txt 1000 8 30
```
