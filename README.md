# zig-search

A full-text and vector search engine written in Zig, in the same class as Typesense and Meilisearch. It is built to keep its index on disk rather than in memory, so an index can be larger than RAM and a new version of a collection can be built beside the live one.

> **Status: early development.** Nothing here is ready for production. The table below says what exists today; everything else is planned in [docs/DESIGN.md](docs/DESIGN.md).

| Part | State |
|---|---|
| Text analysis (tokenizer, case and accent folding) | Working, tested and fuzzed |
| Term dictionary (FST) and posting lists | Working, tested and fuzzed |
| Segments: write once, read in place, search by words and by a prefix on the last word | Working, tested and fuzzed |
| Typo tolerance, ranking, filters, facets, geo | Planned |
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

Results come back in the order the documents were indexed: there is no ranking yet.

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
