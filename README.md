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
| Columns (integer, float, keyword, geo point) | Working, tested and fuzzed |
| Filters, sorting, facets, grouping, geo radius and box, distance sort, paging | Working, tested and fuzzed against a brute-force check |
| Buckets by value and by place, for range and area filters and for sorted reads | Working, tested and fuzzed |
| Compressed document store (LZ4 blocks) | Working, tested and fuzzed |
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

# With columns, which filters, sorting, facets and grouping read.
./zig-out/bin/zig-search index streets.jsonl streets.zseg name,city country:keyword,population:int,location:geo
./zig-out/bin/zig-search search streets.zseg "main st" 5 \
  --filter "country = dk AND population >= 10000" \
  --sort "-population" --facet country
./zig-out/bin/zig-search search streets.zseg "" 5 \
  --filter "geo_radius(location, 55.6761, 12.5683, 2000)" \
  --sort "location@55.6761:12.5683"
```

Results are ranked by how well they match (see [docs/DESIGN.md](docs/DESIGN.md#ranking)); equal matches come back in the order the documents were indexed, so index the most important documents first. `--sort` puts them in another order, `--group` gathers them by a column, and `--offset` pages. The filter language is described in [docs/DESIGN.md](docs/DESIGN.md#filters).

`zig-search bench streets.zseg queries.txt` runs a file of queries, one per line, and prints the time of each.

## First numbers

665,385 street documents from the Nordic and Baltic countries (five text fields), 1,190 instant-search queries (full addresses, typing prefixes, typos, common words followed by one letter), one thread on an Apple M-series laptop, no result cache on either side. Typesense is 30.2 with `num_typos=2`, timed by its own `search_time_ms`. zig-search is timed in process: it has no server yet, so these numbers leave out HTTP and JSON.

| | Typesense 30.2 | zig-search |
|---|---|---|
| Median | 1 ms | 0.008 ms |
| 95th percentile | 260 ms | 0.71 ms |
| 99th percentile | 620 ms | 1.0 ms |
| Slowest query | 1,152 ms | 2.0 ms |
| One-letter queries, slowest | 127 ms | 0.001 ms |
| Memory while serving | 516 MB | 62 MB, with six columns |
| On disk | 609 MB | 170 MB with six columns: the stored documents are packed to about a third |
| Indexing | 44 s, 528 MB peak | 4.3 s, 438 MB peak, with six columns |

The two engines return the same first result for 246 of the 250 full-address queries and 179 of the 200 with typos. They differ more often on short prefixes, where the ranking rules differ by design.

With columns on the same index, both engines given the same four columns (country, postcodes, a number, a point). Typesense used 722 MB with them, zig-search 62 MB.

| Query | Typesense 30.2 | zig-search |
|---|---|---|
| The 1,190 queries filtered to one country (a sixth of the index) | median 8 ms, 95th percentile 332 ms, slowest 1,044 ms | median 0.3 ms, 95th percentile 1.2 ms, slowest 2.9 ms |
| The same filtered to one postcode | median 8 ms, 95th percentile 333 ms, slowest 1,040 ms | median 0.3 ms, 95th percentile 1.0 ms, slowest 2.6 ms |
| The same filtered to a range of a number (`n_addr > 200`) | median 6 ms, 95th percentile 325 ms, slowest 1,051 ms | median 0.3 ms, 95th percentile 1.1 ms, slowest 2.2 ms |
| The same filtered to 5 km around a point | median 11 ms, 95th percentile 329 ms, slowest 1,105 ms | median 0.5 ms, 95th percentile 1.4 ms, slowest 4.6 ms |
| Every street of one postcode, grouped by country | 1 ms | under 0.01 ms |
| The streets of one country, largest first | 6 ms | 0.03 ms |
| All 665,385 streets, nearest to a point first | 37 ms | 0.2 ms |
| "vej" (304,416 matches), largest first | 131 ms | 0.06 ms |
| "vej", nearest to a point first | 169 ms | 1.0 ms |
| "vej" with a facet over every match | 142 ms | 3.4 ms |
| "vej" by a number whose lowest values are all elsewhere (`n_addr` rising) | not run | 4.7 ms |
| A common word and its own start ("vej v") | 5 ms | 1.2 ms |
| A common word twice ("vej vej") | 483 ms | 2.3 ms |

Typesense's times are the search time it reports, in whole milliseconds; zig-search's are measured in process, with no HTTP or JSON. The machine was busy with other work during these runs, so both are on the slow side.

Not good enough yet:

- A facet or a count over a text query reads every match, though it no longer scores them: the time grows with the number of matches. So does a sort by a column when the documents that come first in that order do not have the words.
- A filter that says what a document must not be (`NOT`, `!=`) is asked about each document.
- Indexing memory still grows with the index; a fixed bound comes with live writes.
- None of this has been measured on the full 15.5 million streets yet.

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
