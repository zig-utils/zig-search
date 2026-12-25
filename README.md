# zig-search

A fast, disk-first full-text and vector search engine written in Zig — built as a drop-in alternative to **Typesense** and **Meilisearch**, or as an embedded library in **Zig**, **C**, and **Bun**.

`zig-search` keeps its immutable segments memory-mapped on disk rather than pinning the entire index in RAM. That means indexes can grow larger than memory, cold starts take ~16 ms with zero index rebuilding, and a single **2.7 MB** native binary serves the native HTTP API, the Typesense API, and the Meilisearch API side by side.

> **Status: active development (`v0.1.1`).** Core full-text, typo tolerance, filters/facets/geo, live crash-safe collections, HNSW vector + hybrid RRF search, snapshots, C ABI/Bun FFI, and drop-in Typesense & Meilisearch HTTP APIs are all implemented and tested. See [Known limitations](#known-limitations) and [docs/DESIGN.md](docs/DESIGN.md) for architecture and remaining production hardening.

## Benchmarks: zig-search vs Typesense & Meilisearch

Reproducible head-to-head HTTP benchmark run sequentially on the same machine (**Apple M3 Pro**, 11 cores, 18 GB RAM, macOS `arm64`), identical **100,000-document** street + geo corpus (~41,000 unique terms), identical schema (`name`, `city` searchable; `country`, `city`, `importance`, `location`/`_geo` filterable/facetable; `importance`, `location`/`_geo` sortable), **4 server threads**, **query caches disabled** (`--cache-mb 0` on `zig-search`, `--cache-num-entries 0` + `use_cache=false` on Typesense), and **durable storage enabled** (`F_FULLFSYNC` per batch on `zig-search`).

### Highlights (100,000 documents + geo, uncached HTTP)

- **17.0×–25.1× higher concurrent QPS than Typesense** and **3.3×–4.8× higher than Meilisearch** (**17,132 – 25,228 QPS** vs 1,007 and 5,209 QPS with 8 concurrent clients across 200 mixed full-text, filter, range, sort, facet, and geo queries)
- **15×–18× lower median latency than Typesense** and **7.5×–9.0× lower than Meilisearch** on 200 distinct mixed queries (**0.10–0.12 ms** p50 / **0.53–0.85 ms** p95 vs 1.8 / 14.5 ms and 0.90 / 2.7 ms — with **0.60 ms p99** on the Typesense API vs 25.4 ms, **42× lower**)
- **Wins 19 out of 19 targeted query categories** against both Typesense 30.2 and Meilisearch 1.60.0 — including **175×–200× faster** numeric range (`0.07–0.08 ms` vs `14.0 ms`), **104×–162× faster** common-word trailing-letter (`"rue d"`), **77×–138× faster** common word (`"rue"`), **110×–128× faster** negation filter, **99×–121× faster** one-letter prefix (`"r"`), **88×–117× faster** deep pagination (`offset=200`), **89×–101× faster** low-cardinality faceting, and **48×–53× faster** geo distance sort (`0.10–0.11 ms` vs `5.3 ms` Typesense / `2.1 ms` Meilisearch)
- **5.1×–6.0× faster bulk indexing than Typesense** and **4.9×–5.7× faster than Meilisearch** (**154,097 docs/s** durable vs 25,839 and 27,218 docs/s)
- **850× faster durable live single-doc upserts than Meilisearch** (**2.9–3.0 ms** p50 vs 2,545 ms)
- **4.3×–5.4× less RAM than Typesense** and **5.7×–7.2× less RAM than Meilisearch** (**30.3–37.9 MB** RSS after queries vs 164.1 MB and 216.8 MB)
- **196×–206× faster cold start than Typesense** and **15.6×–16.4× faster than Meilisearch** (**16.4–17.2 ms** vs 3,377 ms and 269 ms)
- **46× smaller binary than Typesense** and **123× smaller than Meilisearch** (**2.7 MB** vs 123.9 MB and 332.6 MB)

### Footprint, Startup, Indexing & Live Writes (100,000 documents + geo)

| Metric | zig-search 0.1.1 (Native) | zig-search 0.1.1 (Typesense API) | zig-search 0.1.1 (Meilisearch API) | Typesense 30.2 | Meilisearch 1.60.0 |
|---|---:|---:|---:|---:|---:|
| **Binary size** | **2.7 MB** | 2.7 MB | 2.7 MB | 123.9 MB | 332.6 MB |
| **Cold start to `/health`** | 17.2 ms | **16.4 ms** | **16.4 ms** | 3,377.1 ms | 268.8 ms |
| **Bulk index (100k docs)** | **0.65 s (154,097 docs/s)** | 0.75 s (132,535 docs/s) | 0.75 s (133,751 docs/s) | 3.87 s (25,839 docs/s) | 3.67 s (27,218 docs/s) |
| **RAM (RSS after indexing)** | 40.9 MB | **27.6 MB** | 28.0 MB | 142.9 MB | 236.6 MB |
| **RAM (RSS after queries)** | **30.3 MB** | 37.0 MB | 37.9 MB | 164.1 MB | 216.8 MB |
| **Index size on disk** | 32.1 MB | 18.4 MB | **18.0 MB** | 30.9 MB | 92.7 MB |
| **Live 1-doc upsert (`p50 / p95`)** | 3.0 / 18.1 ms | 3.0 / 8.1 ms | 2.9 / 4.5 ms | **0.30 / 1.2 ms** | 2,544.7 / 3,352.4 ms |

### Uncached HTTP Search Latency & Throughput (19 Query Shapes + Mixed + Concurrent)

| Query (`p50 / p95`, end-to-end HTTP) | zig-search 0.1.1 (Native) | zig-search 0.1.1 (Typesense API) | zig-search 0.1.1 (Meilisearch API) | Typesense 30.2 | Meilisearch 1.60.0 |
|---|---:|---:|---:|---:|---:|
| Exact phrase (`"hopeman close"`) | 0.13 / 0.19 ms | **0.10 / 0.15 ms** | 0.12 / 0.14 ms | 0.33 / 0.40 ms | 0.50 / 0.72 ms |
| Prefix (`"hopeman"`) | 0.12 / 0.13 ms | **0.10 / 0.13 ms** | **0.10 / 0.11 ms** | 0.38 / 0.47 ms | 0.41 / 0.57 ms |
| One-letter prefix (`"r"`) | 0.11 / 0.13 ms | 0.11 / 0.15 ms | **0.09 / 0.12 ms** | 10.9 / 12.0 ms | 1.2 / 1.5 ms |
| Two-letter prefix (`"ru"`) | 0.10 / 0.12 ms | 0.10 / 0.14 ms | **0.08 / 0.09 ms** | 7.1 / 7.5 ms | 0.60 / 0.80 ms |
| Rare word + trailing letter (`"hopeman c"`) | 0.08 / 0.10 ms | 0.08 / 0.09 ms | **0.07 / 0.08 ms** | 1.6 / 2.3 ms | 0.42 / 0.48 ms |
| Common word + trailing letter (`"rue d"`) | 0.25 / 0.32 ms | **0.16 / 0.23 ms** | **0.16 / 0.20 ms** | 25.9 / 26.9 ms | 0.74 / 0.91 ms |
| Common word (~12.5% of corpus: `"rue"`) | 0.09 / 0.10 ms | 0.06 / 0.07 ms | **0.05 / 0.07 ms** | 6.9 / 7.2 ms | 0.59 / 0.69 ms |
| Two common words (`"rue street"`) | 0.33 / 0.40 ms | 0.26 / 0.34 ms | **0.25 / 0.30 ms** | 3.1 / 3.4 ms | 0.64 / 0.79 ms |
| 1-typo multi-word (`"hopman clse"`) | 0.09 / 0.10 ms | **0.05 / 0.06 ms** | **0.05 / 0.07 ms** | 0.31 / 0.40 ms | 0.40 / 0.46 ms |
| 2-typo long word (`"friedrychstrasze"`) | 0.10 / 0.14 ms | 0.06 / 0.09 ms | **0.05 / 0.07 ms** | 0.32 / 0.37 ms | 0.43 / 0.53 ms |
| Equality filter (`"rue"`, `country = FR`) | 0.08 / 0.10 ms | **0.07 / 0.08 ms** | **0.07 / 0.07 ms** | 3.7 / 4.1 ms | 0.67 / 0.76 ms |
| Numeric range (`"rue"`, `importance 500..800`) | 0.08 / 0.10 ms | **0.07 / 0.08 ms** | **0.07 / 0.08 ms** | 14.0 / 14.5 ms | 0.95 / 1.2 ms |
| Negation filter (`"rue"`, `country != FR`) | 0.07 / 0.07 ms | 0.07 / 0.11 ms | **0.06 / 0.07 ms** | 7.7 / 8.0 ms | 0.70 / 0.83 ms |
| Sorted (`"rue"`, `importance desc`) | **0.10 / 0.15 ms** | **0.10 / 0.10 ms** | 0.16 / 0.18 ms | 5.5 / 6.1 ms | 0.57 / 0.63 ms |
| Facet low-card (`"rue"`, `country`: 5 vals) | 0.08 / 0.09 ms | 0.08 / 0.10 ms | **0.07 / 0.09 ms** | 7.1 / 7.5 ms | 0.67 / 0.72 ms |
| Facet high-card (`"hopeman"`, `city`: ~36k vals) | **0.04 / 0.07 ms** | **0.04 / 0.06 ms** | 0.05 / 0.05 ms | 0.41 / 0.49 ms | 0.47 / 0.59 ms |
| Geo radius (15 km around Paris) | 0.07 / 0.08 ms | 0.06 / 0.06 ms | **0.05 / 0.06 ms** | 0.35 / 0.39 ms | 1.8 / 2.1 ms |
| Geo distance sort (nearest to Copenhagen) | 0.11 / 0.13 ms | **0.10 / 0.13 ms** | **0.10 / 0.16 ms** | 5.3 / 6.4 ms | 2.1 / 2.3 ms |
| Deep pagination (`"rue"`, `offset=200`) | 0.08 / 0.09 ms | 0.07 / 0.07 ms | **0.06 / 0.06 ms** | 7.0 / 7.4 ms | 3.0 / 3.4 ms |
| **Mixed (200 distinct queries, `p50 / p95 / p99`)** | **0.12 / 0.85 / 1.8 ms** | **0.11 / 0.53 / 0.60 ms** | **0.10 / 0.55 / 1.7 ms** | 1.8 / 14.5 / 25.4 ms | 0.90 / 2.7 / 2.9 ms |
| **Concurrent (8 clients, 800 mixed queries)** | **17,132 QPS** (p95 1.3 ms) | **25,228 QPS** (p95 0.70 ms) | **23,918 QPS** (p95 0.82 ms) | 1,007 QPS (p95 19.0 ms) | 5,209 QPS (p95 3.3 ms) |

### Vector/Hybrid HTTP, Embedded Bun FFI & Engine Micro-Benchmarks

#### Vector & Hybrid Search over HTTP (10,000 docs × 128 dims, `ef=96`, uncached)

| Quantization | Bulk Index | RSS | Disk | Pure kNN (`p50 / p95`) | Filtered kNN 20% (`p50 / p95`) | Hybrid RRF (`p50 / p95`) |
|---|---:|---:|---:|---:|---:|---:|
| `int8` (recall@10 = 0.964) | **1.54 s (6,505 docs/s)** | 68.5 MB | 10.9 MB | **0.153 / 0.199 ms** | **0.155 / 0.180 ms** | **0.169 / 0.189 ms** |
| `binary` | **1.38 s (7,237 docs/s)** | 64.6 MB | 9.8 MB | **0.161 / 0.210 ms** | **0.152 / 0.183 ms** | **0.164 / 0.185 ms** |

#### Embedded Bun FFI (50,000 docs + geo, `1.7 MB` `libzig-search.dylib`, zero HTTP)

- **Bulk index + commit:** **0.17 s** (**297,075 docs/s**) • **Hard-link snapshot:** **3.81 ms**
- **Prefix:** **3 µs** (`293,829 QPS`) • **Trailing letter:** **4 µs** (`265,634 QPS`) • **Typo tolerance:** **4 µs** (`231,393 QPS`) • **Exact phrase:** **3 µs** (`230,260 QPS`) • **Common word (`"rue"`):** **6 µs** (`154,939 QPS`) • **Geo radius (15 km):** **17 µs** (`57,087 QPS`) • **Filtered (`country = FR`):** **22 µs** (`43,574 QPS`) • **Faceted (`country`):** **26 µs** (`34,996 QPS`) • **Sorted (`importance desc`):** **40 µs** (`24,598 QPS` single-thread)

#### Zig Engine Micro-Benchmarks (`zig build bench -Doptimize=fast`)

| Kernel benchmark | Mean | Throughput |
|---|---:|---:|
| `foldInto` 16 KiB street text (SIMD ASCII + UTF-8) | **15.6 µs** | 1.05 GB/s |
| `tokenize` 64 KiB street text (ASCII LUT + UTF-8) | **126.4 µs** | 518 MB/s |
| `document`: fast JSON parse 1,000 docs | **229.8 µs** | 4.35M docs/s |
| `lz4`: compress 8 KiB document block | **2.68 µs** | 3.06 GB/s |
| `lz4`: decompress 8 KiB document block | **1.68 µs** | 4.89 GB/s |
| `dictionary`: 1,000 exact FST lookups (175k terms) | **110.8 µs** | 9.03M lookups/s |
| `dictionary`: Levenshtein 1-typo FST walk | **8.03 µs** | 124k walks/s |
| `dictionary`: Levenshtein 2-typo FST walk | **22.3 µs** | 44.9k walks/s |
| `postings`: scan 1,000,000 bit-packed documents | **1.19 ms** | 842M docs/s |
| `postings`: advance through 1,000,000 in steps of 300 | **1.01 ms** | 986M range/s |
| `vectors`: HNSW `int8` 10k × 128d top-10 (`ef=96`, ARM `SDOT`) | **13.6 µs** | 73.7k QPS |
| `vectors`: HNSW `binary` 10k × 128d top-10 (`ef=96`) | **14.6 µs** | 68.7k QPS |
| `vectors`: HNSW `int8` filtered 20% 10k × 128d | **30.0 µs** | 33.3k QPS |

#### Methodology & Reproducibility

- **Apples-to-apples setup:** Every engine is spawned sequentially into a fresh temporary data directory, given the same 4 threads, verified to have indexed all 100,000 documents, verified to return expected document IDs (`found = 1` on exact/typo, exact `found = 12,500` on `"rue"` for both `zig-search` and Typesense, `200/200` non-empty hits on the mixed workload, and immediate search visibility after live single-doc upserts), and torn down cleanly before the next engine starts.
- **Fair settings:** `zig-search` runs with **durable `F_FULLFSYNC` enabled** (which is why single-doc live upsert p50 is ~3 ms, matching macOS drive-flush latency, vs Typesense's buffered Raft/RocksDB write) and **exact hit counts (`count: true`)**; Typesense runs with `--cache-num-entries 0` and `use_cache=false`; Meilisearch configures settings before import and auto-batches all 5,000-doc NDJSON uploads into a single LMDB indexing pass with `estimatedTotalHits` (capped at 1,000 by default).
- **On-disk size:** When background segment merges are still completing right after rapid bulk ingest, temporary segment files may briefly double disk usage (~32 MB) before compacting to ~18 MB (`zig-search optimize` compacts to one segment on demand).

Run all benchmark suites yourself (see [bench/README.md](bench/README.md) for all flags):

```sh
zig build -Doptimize=fast
bun run bench:h2h -- --docs 100000 --iters 40 --threads 4
bun run bench:vec -- --docs 10000 --dims 128 --iters 40
zig build lib -Doptimize=fast && bun run bench:embedded -- --docs 50000 --iters 100
zig build bench -Doptimize=fast -- zig-out/bench.json
```

Two builds side by side, on imports, searches, and searches during an import: `python3 tools/compare_speed.py <old binary> <new binary>`, or the *Compare speed* workflow on GitHub.

<details>
<summary><strong>Larger-scale tests: 665,385 real Nordic/Baltic streets, load tests (macOS & Linux VM), and crash/power-cut durability</strong></summary>

#### 665,385 real streets — in-process engine vs Typesense 30.2

665,385 street documents from the Nordic and Baltic countries (five text fields, four columns: country, postcodes, `n_addr`, geo point), 1,190 instant-search queries (full addresses, typing prefixes, typos, common words followed by one letter), one thread on an Apple M-series laptop, no result cache on either side. Typesense 30.2 (`num_typos=2`) is timed by its own `search_time_ms`; `zig-search` is timed in-process.

| Metric | Typesense 30.2 | zig-search |
|---|---:|---:|
| Median | 1 ms | 0.008 ms |
| 95th percentile | 260 ms | 0.71 ms |
| 99th percentile | 620 ms | 1.0 ms |
| Slowest query | 1,152 ms | 2.0 ms |
| One-letter queries, slowest | 127 ms | 0.001 ms |
| Memory while serving | 516 MB (722 MB with columns) | 62 MB (with six columns) |
| On disk | 609 MB | 170 MB (with six columns, LZ4 doc store) |
| Indexing | 44 s, 528 MB peak | 4.3 s, 438 MB peak (with six columns) |

The two engines return the same first result for 246 of 250 full-address queries and 179 of 200 typo queries.

| Filtered / sorted / faceted query (665,385 streets) | Typesense 30.2 | zig-search |
|---|---|---|
| 1,190 queries filtered to one country (1/6 of index) | p50 8 ms / p95 332 ms / max 1,044 ms | p50 0.3 ms / p95 1.2 ms / max 2.9 ms |
| 1,190 queries filtered to one postcode | p50 8 ms / p95 333 ms / max 1,040 ms | p50 0.3 ms / p95 1.0 ms / max 2.6 ms |
| 1,190 queries filtered to numeric range (`n_addr > 200`) | p50 6 ms / p95 325 ms / max 1,051 ms | p50 0.3 ms / p95 1.1 ms / max 2.2 ms |
| 1,190 queries filtered to 5 km geo radius | p50 11 ms / p95 329 ms / max 1,105 ms | p50 0.5 ms / p95 1.4 ms / max 4.6 ms |
| All 665,385 streets sorted nearest to a point | 37 ms | 0.2 ms |
| `"vej"` (304,416 matches), largest first | 131 ms | 0.06 ms |
| `"vej"`, nearest to a point first | 169 ms | 1.0 ms |
| `"vej"` with a facet over every match | 142 ms | 3.4 ms |
| Common word + its own start (`"vej v"`) | 5 ms | 1.2 ms |
| Common word twice (`"vej vej"`) | 483 ms | 2.3 ms |

#### 665,385 streets over HTTP (Typesense API & sustained load)

Through `zig-search`'s Typesense API on the 665,385 streets (4 searched fields, 2 facets, uncached HTTP, 13 s load time, 258 MB RSS, 339 MB on disk):

| Query mode (1,190 queries) | Median | p95 | p99 | Max |
|---|---:|---:|---:|---:|
| Default Typesense order (`_text_match`, then `default_sorting_field`) | 0.3 ms | 3.8 ms | 14 ms | 35 ms |
| `sort_by=_text_match:desc` | 0.3 ms | 5.4 ms | 11 ms | 26 ms |
| Same with `count=false` | 0.3 ms | 3.5 ms | 5.9 ms | 8.8 ms |
| `filter_by=country:=DK` | 2.5 ms | 11 ms | 16 ms | 53 ms |
| `filter_by=locality:kobenhavn` (by words) | 1.8 ms | 6.0 ms | 8.5 ms | 18 ms |

Sustained load on Linux `aarch64` (kernel 6.8, 4-vCPU / 2 GB VM running both server and `zig build load`):

| Workload (665,385 streets, 6 columns) | Achieved | Sent latency (`p50 / p95 / p99`) | Scheduled latency (`p95 / p99`) |
|---|---|---|---|
| 1,000 QPS target, uncached, 8 connections | 1,000 QPS, 0 errors | 0.16 / 8.1 / 14 ms | 21 / 62 ms |
| 1,000 QPS target, cache enabled (92% hit rate) | 1,000 QPS, 0 errors | 0.05 / 0.34 / 3.3 ms | 0.43 / 6.0 ms |
| 5,000 QPS target, uncached, 32 connections | 3,978 QPS, 0 errors | 4.1 / 20 / 30 ms | behind |
| 500 QPS exact counts while replacing all 665,385 docs | 497 QPS, 0 errors | 0.65 / 30 / 56 ms | 157 / 277 ms |

#### Collections & Crash Durability (665,385 streets, durable `F_FULLFSYNC`)

- **Bulk put (synced):** 8.1 s (82,000 docs/s) committing every 1,000 docs; 6.5 s (101,000 docs/s) committing every 8,192 docs; 98 MB heap / 282 MB RSS with mmap.
- **Optimize (merge to 1 segment):** 0.9 s, 78 MB heap.
- **One-shot `index` of 4M synthetic streets (494 MB, two text fields, four columns):** 427 MB peak within the default `--memory-mb 512` (12.6 s, 318,000 docs/s), 261 MB with `--memory-mb 256` (13.9 s); 993 MB and 8.3 s in one pass before. The segment is the same, byte for byte.
- **2.66M documents (4× corpus):** 25 s ingest (107,000 docs/s, unsynced), 14 s `optimize`.
- **SIGKILL crash testing:** killed 600 times at random moments across 318,000 mutations with background merges active — zero committed updates lost, zero partial records.
- **Power-cut simulation:** fuzzed against `src/power.zig` across commits, flushes, and merges — every committed change survives and all 7 planted fault modes are caught.

</details>

## What Is Built Today

| Subsystem | Status |
|---|---|
| **Text analysis** — Unicode case/accent folding, CJK tokenization, configurable split modes | Working, tested & fuzzed |
| **Term dictionary (FST) & bit-packed posting lists** — block-skipping, ready 1–2 char prefix lists, neighbour lists | Working, tested & fuzzed |
| **Typo tolerance & ranking** — Levenshtein automaton (1–2 typos), split/joined words, proximity, exactness, field weights, tie-breaking | Working, tested & fuzzed against brute-force ranker |
| **Columns, filters, sorting, facets, grouping & geo** — int, float, keyword, geo point; value/spatial buckets; `geo_radius`, `geo_box`, distance sort | Working, tested & fuzzed against brute-force oracle |
| **Compressed document store** — 8 KB LZ4 blocks read in place | Working, tested & fuzzed |
| **Live collections** — WAL, background merges, atomic manifests, MVCC readers alongside writers, crash & power-cut recovery | Working, fuzzed against model, 600× SIGKILL verified |
| **Vector & hybrid search** — memory-mapped HNSW (`ZVEC0001`), `int8` & binary quantization, cosine/dot/L2 metrics, filtered kNN, Reciprocal Rank Fusion (RRF) | Working, tested & fuzzed |
| **Native HTTP server** — multi-tenant namespaces, hashed keys & roles, HMAC scoped keys, rate limits, aliases, LRU response cache, deadlines, Prometheus `/metrics`, cursor export | Working on macOS & Linux (`zig-http`) |
| **Typesense-compatible API** — collections, documents, import/export, search & multi-search, aliases, keys & scoped keys, synonym sets, curation sets, presets, stopwords, highlights | Working: Stacks' Typesense driver passes the same 27 live tests as Typesense 30.2 |
| **Meilisearch-compatible API** — schemaless indexes, async task receipts (`202`), filter/geo syntax, facets & facet-search, multi-search & federated union, settings, swap-indexes, keys & HS256 JWT tenant tokens | Working: live `meilisearch` JS SDK & Stacks' Meilisearch driver compat suite passes |
| **Snapshots & replication** — near-instant hard-link point-in-time snapshots, SHA-256 segment manifests for segment-shipping replication | Working & tested |
| **Embedded libraries** — Zig module (`@import("search")`), versioned C ABI (`include/zig_search.h`, `zig_search_*_v1`), and zero-daemon Bun FFI binding (`ts/index.ts`) | Working & tested |

## Quick Start

### 1. Build

```sh
pantry install              # installs pinned Zig & Bun from deps.yaml
zig build -Doptimize=fast   # builds zig-out/bin/zig-search (~2.1 MB stripped)
```

### 2. CLI: One-shot Segments & Live Collections

```sh
# Build a one-shot immutable segment from NDJSON and search it
./zig-out/bin/zig-search index streets.jsonl streets.zseg name,city country:keyword,population:int,location:geo
# (stays within --memory-mb, 512 by default, however many documents there are)
./zig-out/bin/zig-search search streets.zseg "main st" 5 \
  --filter "country = dk AND population >= 10000" \
  --sort "-population" --facet country

# Geo radius filter + nearest-first distance sort
./zig-out/bin/zig-search search streets.zseg "" 5 \
  --filter "geo_radius(location, 55.6761, 12.5683, 2000)" \
  --sort "location@55.6761:12.5683"

# Live mutable collection (WAL + background merges + crash recovery)
./zig-out/bin/zig-search create streets name,city country:keyword,population:int
./zig-out/bin/zig-search put streets streets.jsonl
./zig-out/bin/zig-search get streets 5678
./zig-out/bin/zig-search delete streets 1234
./zig-out/bin/zig-search search streets "main st" 5 --filter "country = dk"
./zig-out/bin/zig-search optimize streets
```

`put` commits every 1,000 documents (`--batch`) and waits for the drive (`F_FULLFSYNC` on macOS) unless `--no-sync` is passed. `zig-search bench streets.zseg queries.txt` benchmarks a query list directly against a segment or collection.

### 3. HTTP Server (Native API)

```sh
ZIG_SEARCH_ADMIN_KEY=super-secret-admin-key ./zig-out/bin/zig-search serve data --port 8108

K="Authorization: Bearer super-secret-admin-key"

# Create a collection
curl -X PUT -H "$K" localhost:8108/v1/collections/streets -d '{
  "fields": ["name", "city"],
  "columns": [
    {"name": "country", "type": "keyword"},
    {"name": "population", "type": "int"}
  ]
}'

# Bulk ingest NDJSON (immediately searchable & durable on return)
curl -X POST -H "$K" localhost:8108/v1/collections/streets/documents --data-binary @streets.jsonl

# Search (GET or POST JSON)
curl -X POST -H "$K" localhost:8108/v1/collections/streets/search \
  -d '{"q":"main st","limit":5,"filter":"country = dk","sort":"-population","facets":"country","count":true}'
```

A search takes `q`, `fields` (which to search, with commas between), `prefix`, `typos`, `filter`, `sort`, `facets`, `group_by`, `group_limit`, `limit`, `offset`, `count`, `bm25`, `infix`, `drop_words`, `split_join`, `explain`, `highlight`, `synonyms`, `curations` and `timeout_ms`; with a POST also `field_weights`, `vector` and `hybrid`.

`highlight=name,city` (or `*`, for the fields searched) gives each hit a `highlight` with a `snippet` of every field that has a word that was found, and the `matched_tokens`. The words are between `<mark>` and `</mark>`, or `highlight_start` and `highlight_end`. The rest of the text is as it was stored: escape it before it is shown as HTML.

The synonym and curation sets a collection names (`PATCH /collections/{name}` with `synonym_sets` and `curation_sets`, as in the Typesense API) count here as they do there; `synonyms=false` and `curations=false` leave them out. A document that is pinned has `"curated":true`. Curations are for searches by words, not for those with a `vector`; rules with `tags` do not apply, a rule's `filter_by` condition is compared with the `filter` as it is written, and a `sort_by` with parentheses is left out. Synonyms set by the Meilisearch API are for its own searches.

Key native server capabilities (full route table at the top of [src/server.zig](src/server.zig)):

- **Multi-tenant namespaces:** `PUT /v1/namespaces/acme` with per-tenant collection, document, and QPS limits. `DELETE /v1/namespaces/acme` takes its collections, its keys, and its snapshots and dumps along, so nothing of the tenant's documents stays in the data directory. If the node stops before that is done, drop it again: that also clears the snapshots of a namespace that is already gone, such as one dropped by an older version.
- **Usage by namespace:** `GET /v1/namespaces/acme` gives `usage` since the node started. `searches` counts the searches that were answered, by all three APIs and from the cache too; one that fails (a bad filter, a collection that is not there, a rate limit) is not counted. Each search of a multi-search counts as one. Where one failed search fails the whole request, as in a union and in Meilisearch's multi-search, none of them is counted.
- **Hashed API keys & offline scoped keys:** `POST /v1/keys` (`search`, `write`, `admin`); mint narrow filter/expiry tokens offline with `ZIG_SEARCH_KEY=<key> zig-search scope --filter 'tenant = 42' --expires-in 3600`.
- **Atomic aliases & zero-downtime swaps:** `PUT /v1/aliases/live` with `{"collection":"streets-v2"}`.
- **Point-in-time hard-link snapshots:** `POST /v1/collections/streets/snapshot` with `{"path":"streets-01"}` writes `.snapshots/<namespace>/streets-01/<collection>` in the data directory, so one path can hold every collection of a namespace, and a snapshot taken again by the same path takes the place of the last once it is whole. With the server stopped, `zig-search restore <snapshot> <collection>` puts it in place of what is there, once it is seen to be whole. Only the node's own key makes snapshots and dumps, by any of the three APIs, because the limits of a namespace do not count them. For a tenant, make one with that key and `X-Namespace: acme`.
- **One damaged collection does not stop the rest:** a collection that cannot be opened is logged, answered with `503`, listed under `unavailable` in `GET /v1/collections`, and never written over. A write-ahead log with a damaged place in it keeps what comes after that place, and is kept as it was beside it (`wal-N.log.damaged`). `serve --check` compares every segment with the checksum it was written with before it is opened, as `verify` and `restore` always do.
- **A key does what its actions say:** a key with `documents:create` cannot delete, one with `documents:search` cannot read the list of keys, and no key can make one that may do more than itself. That holds on the routes of all three APIs.
- **Names differ in more than their capitals:** `Books` is refused while there is a `books`, since on many drives both are one directory.
- **Every document has an address:** the ids `.` and `..` are refused by all three APIs. Browsers and HTTP clients take them for steps in a path, also as `%2e%2e`, so a request to delete the document `..` would reach the server as one to delete its collection.
- **Areas may cross the 180th meridian:** give a polygon longitudes that go on past it (`170` to `190`).
- **CORS is off until it is asked for:** `serve --cors-origins 'https://app.example.com,https://admin.example.com'` (or `'*'`) says which origins a browser may read answers from. Without it no `Access-Control-Allow-Origin` is sent.
- **A port for a proxy and one for you:** `serve --port 8108 --admin-port 8109` listens on both. On 8108 the admin key is no key, and `/v1/namespaces`, `/v1/keys`, `/v1/raft`, `/keys`, `/operations`, `/dumps`, `/snapshots`, `/metrics`, `/metrics.json` and `/debug` are `403` however the path is written (`//v1/keys`, `/v1/%6beys`), so it can be given to a proxy whole. On 8109 everything is as it was. It listens on 127.0.0.1 unless `--admin-host` says otherwise; in a cluster it has to be an address the other nodes reach, and `--raft-peers` names the admin ports. A tenant's own admin key cannot make or list keys on the proxy's port either.
- **When a key was last used:** `GET /v1/keys` and Typesense's `GET /keys` give `last_used_at`, in seconds since 1970, or `null`. What is signed with a key counts as a use of it, and a request from where it may not be used does not. It is written to disk at most every ten minutes and when the node stops, so a crash may lose the last of it, and in a cluster each node knows of the requests it answered itself.
- **A key can be for certain places:** `POST /v1/keys` and Typesense's `POST /keys` take `"allowed_ips": ["203.0.113.0/24", "2001:db8::/32"]` and `"allowed_origins": ["https://app.example.com", "https://*.example.com"]`, and answer with them. The key, and every scoped key and tenant token signed with it, is refused with `403` anywhere else, and the keys it makes are limited as it is. The address is that of whoever opened the connection. Behind a proxy, name the proxy: `serve --trusted-proxies 127.0.0.1` believes what that address adds to `X-Forwarded-For`, and no one else's (in a cluster, name the other nodes too, since they pass writes on). An origin is what a browser says of itself: it keeps a search key from being used by other websites, and any other program can claim one.
- **Stopping and starting:** on `SIGTERM` or `SIGINT` the node takes no more connections, answers what it has taken, writes included, and then closes. A node that starts listens once its collections are open, so its first search is answered like any other. Between the two, connections are refused: let the proxy in front try again for as long as a start takes. A second node on the same directory does not start.
- **What does not fit is said:** a parameter of a search there is no such thing as, in the address or in the body, is a `400` that names it, and so is a query vector of the wrong length. A document's value that does not fit its column (`"many"` in an `int`) is left out of the column, not of the document, and the answer to the write counts and lists such values under `mistyped`.
- **Searches go on during large imports:** a request of any size is taken in small parts with room for searches between them, and merges, their syncing and the closing of replaced files are the work of a thread of their own.
- **Deadlines, pagination & observability:** `timeout_ms` returns `"partial": true` on timeout; `GET /v1/collections/streets/documents?limit=10000` streams full exports via `X-Next`; `GET /metrics` exposes Prometheus metrics.

### 4. Vector & Hybrid Search (Memory-Mapped HNSW + RRF)

Collections can declare quantized HNSW vector fields (`int8` or `binary` quantization; `cosine`, `dot`, or `l2` distance) stored directly in memory-mapped segments (`src/vector.zig`) and combined with lexical search via Reciprocal Rank Fusion (RRF):

```sh
# Create a collection with both text fields and a 128-dim int8 HNSW vector field
curl -X PUT -H "$K" localhost:8108/v1/collections/articles -d '{
  "fields": ["title", "body"],
  "columns": [{"name": "category", "type": "keyword"}],
  "vectors": [{"name": "embedding", "dims": 128, "metric": "cosine", "quantization": "int8"}]
}'

# Pure filtered vector kNN search
curl -X POST -H "$K" localhost:8108/v1/collections/articles/search -d '{
  "filter": "category = systems",
  "vector": {"field": "embedding", "values": [0.12, -0.04, ...], "k": 10, "ef": 96}
}'

# Hybrid lexical + vector search with RRF
curl -X POST -H "$K" localhost:8108/v1/collections/articles/search -d '{
  "q": "memory mapped search engine",
  "vector": {"field": "embedding", "values": [0.12, -0.04, ...], "ef": 96},
  "hybrid": {"alpha": 0.5, "rrf_k": 60, "candidates": 64},
  "limit": 10
}'
```

Searches by vector and hybrid searches take `filter`, `facets` and `group_by` as others do. The pages of a hybrid search do not repeat a hit, however far they go.

### 5. Drop-in Typesense API

Point existing Typesense clients at `zig-search` with the same routes and `X-TYPESENSE-API-KEY` header:

```sh
K="X-TYPESENSE-API-KEY: super-secret-admin-key"

curl -X POST -H "$K" localhost:8108/collections -d '{
  "name": "books",
  "default_sorting_field": "year",
  "fields": [
    {"name": "title", "type": "string"},
    {"name": "author", "type": "string", "facet": true},
    {"name": "year", "type": "int32"}
  ]
}'
curl -X POST -H "$K" 'localhost:8108/collections/books/documents/import?action=upsert' --data-binary @books.jsonl
curl -H "$K" 'localhost:8108/collections/books/documents/search?q=hobit&query_by=title&filter_by=year:>1930&facet_by=author'
```

Supported: collections (`POST`, `GET`, `PATCH` with live rebuild-and-swap, `DELETE`), documents (`create`, `upsert`, `update`, `emplace`, delete by id/filter, `truncate`, import/export), `search` and `multi_search` (`query_by`, weights, `filter_by`, `sort_by`, `facet_by` including numeric range facets & `facet_query`, `group_by`, paging, `num_typos`, `prefix`, `include_fields`/`exclude_fields`, `highlight`/`highlights`), aliases, keys & scoped keys, synonym sets, curation sets, presets, stopwords, `/debug`, `/health`, `/metrics.json`, and `/stats.json`.

Verified by [compat/typesense/driver.test.ts](compat/typesense/driver.test.ts) — Stacks' Typesense driver, unchanged, passes the same 27 live tests against both Typesense 30.2 and `zig-search`:

```sh
STACKS_DIR=~/Code/stacks COMPAT_PORT=8108 COMPAT_KEY=<key> bun test compat/typesense
```

<details>
<summary>Notes on Typesense compatibility differences</summary>

- `field:value` on a string matches its words in any order (reading the words' own posting lists directly when it is the sole filter on a `q=*` query); `field:=value` matches the whole value (same as Typesense 30.2).
- Multi-word synonyms run up to 8 alternate wordings and merge pages; `found` may double-count beyond the requested page, facets count the first wording, and multi-word synonyms are skipped with `group_by`.
- Curations apply the first matching rule (`exact`/`contains`, tags, effective window, pins/hides via `Options.without` so `found` stays exact, `filter_curated_hits`, `filter_by`, `sort_by`, `replace_query`, `remove_matched_tokens`); a `contains` rule matches whole words.
- A string field is kept a second time, as a column, only when it is declared `facet: true` or `sort: true`. On any other string `field:=value` and `field:!=value` are answered from the search index: the value's words, in order, as the whole of one value (so it does not mind case or accents, like the field's search). 665,385 streets with three such fields take 198 MB on disk against 235 MB with a column for each; `locality:=helsinki` (4,353 streets) takes 0.14 ms and `name:=liepu g` (839) 0.35 ms; the query mix filtered that way is 1.7 ms at the median and 5.7 ms at the 95th percentile. `q=*&filter_by=name:vej` (303,187 streets) takes 4.8 ms, down from 24 ms.
- `text_match` preserves Typesense ordering semantics without mirroring Typesense's exact integer encoding.
- `num_typos` and `prefix` may be lists with a value for each field of `query_by`; a list of another length is a `400`, as it is there.
- A field with `store: false` is left out of every answer and export, but is still kept in the data directory: do not count on it to keep a secret from someone with the files.
- `_rand(seed)` in `sort_by` gives the same order for the same seed for as long as the collection's segments stay the same: a write or a merge may change it. Without a seed every search has another order, and none is answered from the cache.
- Not implemented on Typesense routes: the pre-v30 synonym/override routes.
- Dropping a collection also drops aliases pointing to it. Keys created through the Typesense API are stored verbatim in `node.json` (as Typesense does) so client-signed scoped keys can be verified; native API keys are stored as SHA-256 hashes.
- A scoped key says only the first four characters of the key it was made from. The first time one is used it is compared with every search key that begins with those four; after that it is known, and costs the same however many keys there are (the last 65,536 or so are remembered, until the node stops). Where many keys begin alike, put the key's `id` in the scoped parameters as `key_id`: `{"key_id":"<id>","filter_by":"tenant:=7"}`. It is then compared with that key only, the first time too. One that is not real is not remembered, and is compared with all of them each time unless it names its key. The `id` is in the answer of `POST /keys`, and is the first 12 hex digits of the SHA-256 of the key.

</details>

### 6. Drop-in Meilisearch API

The same `zig-search` binary also speaks Meilisearch's HTTP API (`src/meilisearch.zig`, reporting v1.12.0 compatibility) with `Authorization: Bearer <key>`, `202` async task receipts, schemaless field discovery, Meilisearch filter & `_geo` syntax, highlighting (`_formatted`, `_matchesPosition`, `_rankingScore`), federated `/multi-search`, `/swap-indexes`, settings, API keys, and HS256 JWT tenant tokens:

```sh
K="Authorization: Bearer super-secret-admin-key"

curl -X POST -H "$K" -H "Content-Type: application/json" localhost:8108/indexes \
  -d '{"uid":"books","primaryKey":"id"}'
curl -X POST -H "$K" -H "Content-Type: application/json" localhost:8108/indexes/books/documents \
  -d '[{"id":"1","title":"The Hobbit","author":"Tolkien","year":1937}]'
curl -X POST -H "$K" -H "Content-Type: application/json" localhost:8108/indexes/books/search \
  -d '{"q":"hobbti","filter":"year 1930 TO 1960","facets":["author"],"attributesToHighlight":["title"]}'
```

The order of `rankingRules` is kept, `sort` and rules such as `year:desc` among them. `matchingStrategy`, `rankingScoreThreshold`, `distinct` (in searches by vector too) and `disableOnAttributes` do as they say there. `IS NULL`, `IS EMPTY` and `EXISTS` are told apart; the first search that asks reads the documents without a value in each segment, and later ones do not. `_rankingScore` is on a scale of this engine's own, so a threshold tuned against Meilisearch has to be tuned again. With a threshold, hits past the first `maxTotalHits` are not looked at.

A write is done before it is answered, though the answer says `enqueued` as it does there. The exception is one that has to make an index of more than 10,000 documents again, because of a field that is new, a field that is now of another kind, or a setting such as `filterableAttributes`. That one is answered at once and done after, and later writes to the namespace wait their turn behind it. The index is searched as it was until then. `GET /tasks/{uid}` says when it is done, what waits can be canceled, and a node that stops goes on with it when it starts. Up to 1,000 writes may wait; one more is a `503`.

`POST /dumps` and `POST /snapshots` copy every index, with its settings, to `.snapshots/<namespace>/<uid>/<index>` in the data directory (the task's `details.path` says where), and the task is `failed` if any index could not be copied. Only the master key may ask for them: a key made with `POST /keys` is refused with `403`, also when its actions are `*` or `dumps.create`. They are not Meilisearch's own `.dump` files: put an index back with `zig-search restore <data>/<path>/<index> <data>/<namespace>/<index>` while the server is stopped. API keys and tasks are not in them.

Verified live against the official `meilisearch` JS SDK and Stacks' Meilisearch driver in [compat/meilisearch/driver.test.ts](compat/meilisearch/driver.test.ts):

```sh
NODE_PATH=~/.bun/install/global/node_modules STACKS_DIR=~/Code/stacks COMPAT_PORT=8108 COMPAT_KEY=<key> bun test compat/meilisearch
```

### 7. Embedded Mode (Bun FFI & C ABI — Zero Daemon, Zero Network)

Run `zig-search` in-process from **Bun/TypeScript** ([ts/index.ts](ts/index.ts)) or any C-compatible language via the versioned C ABI ([include/zig_search.h](include/zig_search.h)):

```ts
import { EmbeddedEngine } from 'zig-search'

const engine = new EmbeddedEngine('./data')
const books = engine.collection('books', {
  fields: ['title', 'author'],
  columns: [{ name: 'year', type: 'int' }, { name: 'genre', type: 'keyword' }],
})

books.put([
  { id: '1', title: 'The Hobbit', author: 'Tolkien', year: 1937, genre: 'fantasy' },
  { id: '2', title: 'Dune', author: 'Herbert', year: 1965, genre: 'scifi' },
])
books.commit()

const res = books.search({ q: 'hobbti', filter: 'year >= 1930', facets: ['genre'] })
books.snapshot('./backups/books-v1')
engine.close()
```

Build the native libraries (`libzig-search.a`, `libzig-search.dylib`/`.so`, and `zig_search.h`):

```sh
zig build lib -Doptimize=fast
bun test ts
```

## Known Limitations

- **No built-in TLS:** place behind a reverse proxy.
- **Clustering is an experiment, not for data you need:** `serve --raft-node-id … --raft-peers …` replicates what is written by the `/v1` API: collections, documents, aliases, namespaces and keys (`src/raft.zig`).
  - A write is answered with success once most nodes have it on disk and the leader has done it. A node that cannot do a write does not pass over it: it tries again, applies nothing after it, gives up leading, and says so in `/ready` (503), `/v1/raft/status` and `/metrics`. Until then its searches are of what it had.
  - A node that missed more than the log still holds (the last 64 to 320 writes, or 16 to 64 MB), or whose files are damaged, is sent every collection whole. It needs disk for a second copy meanwhile, and answers nothing while it takes that up.
  - **Not replicated, and refused with a 501:** writes by the Typesense and Meilisearch APIs. Their searches work.
  - One write is at most 32 MB less 64 KB. `503 unconfirmed` means a write may or may not have been kept.
  - Start a cluster on empty directories, with the same version, `ZIG_SEARCH_ADMIN_KEY` and `--raft-peers` on every node. `add-peer`, `promote-peer` and `remove-peer` change only the node they are sent to, until it is started again. Never empty the directory of a node that still has a vote: it forgets what it voted for and acknowledged.
  - **Tested,** with three nodes on one machine: a node that misses writes past what the log holds, one with a damaged collection, one stopped as it takes up what it was sent, a leader that cannot do a write, invalid and oversized writes, and a log cut short. The fuzzer covers elections, partitions and restarts of the protocol by itself.
  - **Not tested:** nodes on separate machines, networks that are slow or lose packets, power cuts, clusters with much data, adding and removing nodes under load, and starting from a `raft.bin` of an earlier version that is over 1 GiB. The limit that kept a node from starting then is gone, and the file is still read into memory whole.
  - Followers answer searches a little behind the leader; `consistency=linearizable` is for the leader. Rate limits are of one node. Nodes send each other the admin key, and all data, over plain HTTP: keep them on a private network.
- **Large-corpus validation:** tested heavily at 100k–2.66M documents, but not yet benchmarked on the full 15.5M street target in [docs/DESIGN.md](docs/DESIGN.md#targets).
- **What still reads every match:** facets, exact counts, and column sorts where top-sorted docs lack the query terms go through all matching documents. Filters do not: any combination of `AND`, `OR`, `NOT`, `!=`, ranges and areas is put together from posting lists, and only values in the buckets a range or an area cuts through are looked at.
- **Memory of merges:** `zig-search index --memory-mb` (512 by default) bounds what is held while documents are read. The merge at the end keeps one column, one term's posting list, or one vector field with its HNSW graph in memory at a time, which still grows with the number of documents.
- **`serve` is for Linux and macOS:** on Windows and FreeBSD the library, the C ABI and every other command work.
- **Power-cut test is a model:** `src/power.zig` verifies write/fsync ordering against a simulated disk rather than hardware power loss.

## Requirements

- Zig `0.17.1` (`pantry install` provides it from `deps.yaml`).
- Bun 1.3.14 or newer, for the TypeScript binding, compatibility suites, and head-to-head benchmarks.

## Commands

```sh
zig build                                    # library module and executable
zig build -Doptimize=fast                    # optimized release binary
zig build test                               # all Zig unit tests + C smoke test
zig build test -Dtest-filter=snapshot        # only the tests with this in their name
zig build test -Doptimize=safe               # same with ReleaseSafe checks
zig build lib -Doptimize=fast                # static + shared C ABI libs & header
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -Doptimize=fast -- zig-out/bench.json  # 14 Zig micro-benchmarks (SIMD, FST, postings, HNSW)
bun run bench:h2h                                      # 19-query head-to-head vs Typesense & Meilisearch
bun run bench:vec                                      # HTTP vector (int8/binary) & hybrid RRF benchmark
bun run bench:embedded                                 # zero-HTTP Bun FFI embedded benchmark
tools/crash_loop.py zig-out/bin/zig-search /tmp/crash 300
bun test ts                                  # Bun FFI binding tests
bun scripts/check-pin.ts                     # verify Zig version pin across repo
```

## Documentation & Dependencies

- [docs/DESIGN.md](docs/DESIGN.md) — storage layout, FST, bit-packed postings, ranking, HNSW vectors, and server internals
- [bench/README.md](bench/README.md) — head-to-head benchmark suite, flags, and methodology
- [docs/CONTRIBUTING.md](docs/CONTRIBUTING.md) — development guidelines and commit conventions
- [CHANGELOG.md](CHANGELOG.md) — release history

Zig dependencies are declared in `build.zig.zon` by content hash (pantry registry tarballs and [zig-http](https://github.com/zig-utils/zig-http)), so a fresh clone builds cleanly without sibling checkouts.

## License

MIT
