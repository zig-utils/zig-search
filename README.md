# zig-search

A full-text and vector search engine written in Zig, in the same class as Typesense and Meilisearch. It is built to keep its index on disk rather than in memory, so an index can be larger than RAM and a new version of a collection can be built beside the live one.

> **Status: early development.** Nothing here is ready for production. The table below says what exists today; everything else is planned in [docs/DESIGN.md](docs/DESIGN.md).

| Part | State |
|---|---|
| Text analysis (tokenizer, case and accent folding) | Working, tested and fuzzed |
| Term dictionary (FST) and posting lists | Working, tested and fuzzed |
| Segments: write once, read in place, search by words and by a prefix on the last word | Working, tested and fuzzed |
| Typo tolerance (one or two typos, by word length) | Working, tested and fuzzed |
| Ranking by typos, proximity, exactness, place in the value, and field | Working, tested and fuzzed against a brute-force ranker |
| Ready lists for one- and two-letter prefixes | Working, tested and fuzzed |
| Filters, sort, facets, geo | Planned |
| Live writes, crash recovery | Planned |
| HTTP server, API keys, multi-tenancy | Planned |
| Typesense- and Meilisearch-compatible APIs | Planned |
| Vector and hybrid search | Planned |

## Try it

```sh
zig build -Doptimize=fast
# One JSON object per line; index the fields "name" and "city".
./zig-out/bin/zig-search index streets.jsonl streets.zseg name,city
./zig-out/bin/zig-search search streets.zseg "main st" 5
```

Results are ranked by how well they match (see [docs/DESIGN.md](docs/DESIGN.md#ranking)); equal matches come back in the order the documents were indexed, so index the most important documents first. There is no custom sort yet.

`zig-search bench streets.zseg queries.txt` runs a file of queries, one per line, and prints the time of each.

## First numbers

665,385 street documents from the Nordic and Baltic countries (five text fields), 1,190 instant-search queries (full addresses, typing prefixes, typos, common words followed by one letter), one thread on an Apple M-series laptop, no result cache on either side. Typesense is 30.2 with `num_typos=2`, timed by its own `search_time_ms`. zig-search is timed in process: it has no server yet, so these numbers leave out HTTP and JSON.

| | Typesense 30.2 | zig-search |
|---|---|---|
| Median | 1 ms | 0.007 ms |
| 95th percentile | 260 ms | 0.7 ms |
| 99th percentile | 620 ms | 1.5 ms |
| Slowest query | 1,152 ms | 10 ms |
| One-letter queries, slowest | 127 ms | 0.001 ms |
| Memory while serving | 516 MB | 58 MB |
| On disk | 609 MB | 319 MB, of which about 50 MB is the index and the rest the stored documents |
| Indexing | 44 s, 528 MB peak | 3.8 s, 1.3 GB peak |

The two engines return the same first result for 246 of the 250 full-address queries. They differ more often on short prefixes, where the ranking rules differ by design.

Two things in these numbers are not good enough yet: indexing holds the whole index in memory (bounded-memory indexing comes with live writes), and a very common word followed by one letter ("vej s") reads every document that has both, which is the 10 ms above and grows with the index.

## What it will be

- **One static binary** that serves a native HTTP API, plus Typesense-compatible and Meilisearch-compatible APIs, so existing clients keep working.
- **A library** for Zig (`@import("search")`), for C (`include/zig_search.h`) and for Bun (`ts/index.ts`), so an application can run the engine in its own process with no server.
- **Indexes on disk:** immutable, memory-mapped segments with a write-ahead log for new writes.

## Requirements

- Zig `0.17.0-dev.1857+3c46da14d`. `pantry install` provides it from `deps.yaml`.
- Bun 1.3.14 or newer, for the binding and its tests.

## Commands

```sh
zig build                       # library module and executable
zig build test                  # every Zig module plus the C smoke test
zig build test -Doptimize=safe  # the same with ReleaseSafe
zig build lib -Doptimize=fast   # zig-out/lib: static + shared library, zig-out/include: header
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -- zig-out/bench.json   # zig-bench benchmarks, JSON results
bun test ts                     # the Bun binding against zig-out
bun scripts/check-pin.ts        # the Zig pin agrees across zon, deps.yaml, CI and this README
```

## Dependencies

Zig dependencies are declared in `build.zig.zon` as pantry registry tarballs with a hash, never as relative paths, so a fresh clone builds without sibling checkouts.

## License

MIT
