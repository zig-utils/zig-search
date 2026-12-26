---
name: search-development
description: Develop zig-search — the disk-first mmap full-text, geo, and HNSW vector/hybrid search engine with native, Typesense, and Meilisearch HTTP APIs. Use when editing src/segment.zig, src/query.zig, src/server.zig, src/typesense.zig, src/meilisearch.zig, src/vector.zig, src/wal.zig, src/raft.zig, or running head-to-head benchmarks and crash-safety checks.
---

# zig-search engine and server development

`zig-search` is a disk-first, memory-mapped full-text + HNSW vector search
engine (Zig `0.17.1`, pinned across `build.zig.zon`, `deps.yaml`, CI, and
`README.md`) serving its native HTTP API alongside drop-in Typesense and
Meilisearch APIs. Read [`docs/DESIGN.md`](../../../docs/DESIGN.md) before
changing on-disk segment formats or ranking hot paths.

## 1. Architecture map

- Storage & durability: [`src/segment.zig`](../../../src/segment.zig), [`src/postings.zig`](../../../src/postings.zig), [`src/fst.zig`](../../../src/fst.zig), [`src/columns.zig`](../../../src/columns.zig), [`src/lz4.zig`](../../../src/lz4.zig), [`src/wal.zig`](../../../src/wal.zig), [`src/merge.zig`](../../../src/merge.zig), [`src/snapshot.zig`](../../../src/snapshot.zig), [`src/raft.zig`](../../../src/raft.zig)
- Indexing & query execution: [`src/collection.zig`](../../../src/collection.zig), [`src/document.zig`](../../../src/document.zig), [`src/bulk.zig`](../../../src/bulk.zig), [`src/analysis.zig`](../../../src/analysis.zig), [`src/stemmer.zig`](../../../src/stemmer.zig), [`src/levenshtein.zig`](../../../src/levenshtein.zig), [`src/filter.zig`](../../../src/filter.zig), [`src/query.zig`](../../../src/query.zig), [`src/vector.zig`](../../../src/vector.zig), [`src/whence.zig`](../../../src/whence.zig)
- HTTP API compatibility: [`src/server.zig`](../../../src/server.zig), [`src/typesense.zig`](../../../src/typesense.zig), [`src/meilisearch.zig`](../../../src/meilisearch.zig)
- Embedded surfaces: [`src/lib.zig`](../../../src/lib.zig), [`src/capi.zig`](../../../src/capi.zig), [`include/zig_search.h`](../../../include/zig_search.h), [`ts/index.ts`](../../../ts/index.ts)

## 2. Core invariants and pitfalls

- **Disk-first mmap design:** Immutable segments stay mmap'd on disk so indexes
  exceed RAM cleanly and cold start remains ~16 ms with no rebuild. Never load
  whole segments into heap memory.
- **Namespace / deferred-write isolation:** In `src/meilisearch.zig` and
  `src/collection.zig`, deferred/async writes for a deleted collection must
  never leak into a newly created collection of the same name.
- **Honest head-to-head benchmarking:** Request uncompressed replies from every
  engine, disable query caches (`--cache-mb 0`), and keep durable storage on
  when comparing against Typesense and Meilisearch (`bench/head-to-head.ts`).
- **Crash recovery:** Validate WAL/snapshot durability with `tools/crash_loop.py`
  when modifying `src/wal.zig`, `src/merge.zig`, or `src/segment.zig`.

## 3. Commands

```bash
zig build test --summary all
zig build test -Dtest-filter=<substr>
zig build test -Doptimize=safe
zig build load                         # load generator against running server
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -- zig-out/bench.json
bun run bench:h2h                      # Typesense & Meilisearch comparison
bun run bench:vec                      # hybrid vector benchmark
bun run bench:embedded
bun run check:pin                      # Zig & package version pin check
```

## 4. Commit conventions

- Push small conventional commits directly to `origin/main` as the human author
  (no PR branches, no `Co-Authored-By` trailers).
