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
| Collections: live writes, replacing and removing documents, a write-ahead log, merges in the background, crash recovery | Working, tested, fuzzed against a model, killed 600 times without losing a reported change, and fuzzed against a model of a power cut |
| Search over several segments that returns what one segment would | Working, tested and fuzzed |
| Searches from many threads beside the one that writes, each seeing every document as it was or as it is | Working, tested from several threads |
| HTTP server with a native API: namespaces for tenants, hashed keys with roles, scoped keys, limits, aliases, a cache of answers, deadlines, metrics, every document read back in pages | Working, tested against a model and from several threads, on macOS and Linux; held 1,000 searches a second on a laptop and in a Linux VM |
| Typesense-compatible API: collections, documents, import and export, search and multi-search, aliases, keys and scoped keys, synonym sets, curation sets, presets | Working: Stacks' Typesense driver, unchanged, passes the same 27 live tests against zig-search as against Typesense 30.2 |
| Meilisearch-compatible API | Planned |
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

A segment file is written once. A **collection** is a directory that documents can be put into, replaced in and removed from while it is searched:

```sh
./zig-out/bin/zig-search create streets name,city country:keyword,population:int   # documents are told apart by "id"
./zig-out/bin/zig-search put streets streets.jsonl      # adds, or replaces by id
./zig-out/bin/zig-search delete streets 1234
./zig-out/bin/zig-search get streets 5678
./zig-out/bin/zig-search search streets "main st" 5 --filter "country = dk"
./zig-out/bin/zig-search optimize streets               # one segment, removed documents dropped
```

A change is done when its commit returns: `put` commits every 1,000 documents (`--batch`), and waits for the disk each time unless told `--no-sync`. A process that is killed loses nothing it had committed, and nor does a power cut when commits wait for the disk (on macOS that means the drive itself, which costs about 3 ms a commit). How this works is in [docs/DESIGN.md](docs/DESIGN.md#collections).

## Serve it

```sh
ZIG_SEARCH_ADMIN_KEY=<a long secret> ./zig-out/bin/zig-search serve data --port 8108

K="Authorization: Bearer <the same secret>"
curl -X PUT -H "$K" localhost:8108/v1/collections/streets \
  -d '{"fields":["name","city"],"columns":[{"name":"country","type":"keyword"},{"name":"population","type":"int"}]}'
curl -X POST -H "$K" localhost:8108/v1/collections/streets/documents --data-binary @streets.jsonl
curl -H "$K" 'localhost:8108/v1/collections/streets/search?q=main+st&limit=5&filter=country+%3D+dk&sort=-population&facets=country'
curl -X POST -H "$K" localhost:8108/v1/collections/streets/search -d '{"q":"main st","limit":5,"count":true}'
```

- **Documents** are sent one JSON object a line. They are on disk and can be searched for when the answer comes back; a search never sees a document gone between its removal and what replaced it.
- **Searches** take `q`, `limit`, `offset`, `typos`, `filter`, `sort`, `facets`, `group_by`, `group_limit`, `count` and `timeout_ms`, in the address or as a JSON object. A search that runs out of time returns what it has with `"partial": true`.
- **Namespaces** keep tenants apart: `PUT /v1/namespaces/acme` with limits on collections, documents and searches a second. The same collection name in two namespaces is two collections.
- **Keys** are made with `POST /v1/keys` for one namespace, with a role (`search`, `write` or `admin`), the collections they reach (`*`, names, or `prefix*`) and their own searches a second. A key is shown once; the node keeps its hash.
- **Aliases** (`PUT /v1/aliases/live` with `{"collection":"streets-v2"}`) move a name to another collection in one step.
- **Scoped keys** narrow a search key to a filter, to collections and to a time, and are made by whoever holds the key without asking the node: `ZIG_SEARCH_KEY=<search key> zig-search scope --filter 'tenant = 42' --expires-in 3600`. A scoped key searches and does nothing else; its filter is added to whatever a search asks for.
- **Every document** is read back with `GET /v1/collections/streets/documents?limit=10000`, one a line; the `X-Next` header of a page is the `after` of the next. When the collection's segments change between pages the answer is 410 and the reading starts again.
- **`GET /metrics`** gives Prometheus numbers, and `GET /v1/namespaces/acme` what a tenant has used.

The whole list of paths is at the top of [src/server.zig](src/server.zig). The server is [zig-http](https://github.com/zig-utils/zig-http): a thread per core, each answering searches itself with no hand-off.

### As Typesense

The node also speaks Typesense's API, at the same paths and with the same `X-TYPESENSE-API-KEY` header, so a client made for Typesense is pointed at it and goes on working:

```sh
K="X-TYPESENSE-API-KEY: <the admin secret, or a key of a namespace>"
curl -X POST -H "$K" localhost:8108/collections -d '{"name":"books","default_sorting_field":"year",
  "fields":[{"name":"title","type":"string"},{"name":"author","type":"string","facet":true},{"name":"year","type":"int32"}]}'
curl -X POST -H "$K" 'localhost:8108/collections/books/documents/import?action=upsert' --data-binary @books.jsonl
curl -H "$K" 'localhost:8108/collections/books/documents/search?q=hobit&query_by=title&filter_by=year:>1930&facet_by=author'
```

What is there: collections (made, listed, changed with `PATCH`, dropped), documents (`create`, `upsert`, `update`, `emplace`, by id, by filter, `truncate`, import and export), `search` and `multi_search` with `query_by` and weights, `filter_by`, `sort_by` (text match, numbers, strings declared `sort`, distance from a point), `facet_by`, `group_by`, paging, `num_typos`, `prefix`, `include_fields` and `exclude_fields`, aliases, keys with actions and collections, scoped keys made by the client with no word to the node, synonym sets, curation sets and presets, `/debug`, `/health`, `/metrics.json` and `/stats.json`. A collection made this way is a collection of the node like any other, in the key's namespace, and the node's own API reads it too.

It is checked by [compat/typesense](compat/typesense/driver.test.ts): Stacks' Typesense driver, as it is in Stacks, run against a live server. The same 27 tests pass against Typesense 30.2 and against zig-search, which is how the expectations in them are known to be Typesense's.

```sh
STACKS_DIR=~/Code/stacks COMPAT_PORT=8108 COMPAT_KEY=<key> bun test compat/typesense
```

The 665,385 streets through this API, on the same busy laptop, times as a client sees them over HTTP, with four searched fields, two of them facets, and nothing kept between searches. Loading took 13 s. The 1,190 queries of the mix:

| | Median | 95th | 99th | Slowest |
|---|---|---|---|---|
| As Typesense orders by default (text match, then `default_sorting_field`) | 0.3 ms | 3.8 ms | 14 ms | 35 ms |
| `sort_by=_text_match:desc` | 0.3 ms | 5.4 ms | 11 ms | 26 ms |
| The same with `count=false` | 0.3 ms | 3.5 ms | 5.9 ms | 8.8 ms |
| `filter_by=country:=DK` | 2.5 ms | 11 ms | 16 ms | 53 ms |
| `filter_by=locality:kobenhavn` (by words) | 1.8 ms | 6.0 ms | 8.5 ms | 18 ms |

190 MB of memory were in use after loading and 258 MB after these runs; the collection took 339 MB on disk. Typesense's own search time for this mix, measured earlier on this laptop and not in the same run, had a 99th percentile of 620 ms and a slowest query of 1,152 ms.

Where it is not Typesense:

- `field:value` on a string asks for its words, each as a whole word, anywhere in the field and in any order; `field:=value` asks for the whole value. Typesense 30.2 does the same, over the values of a list as well.
- A synonym of more than one word, or with a root of more than one, is read by asking again with the other wordings and putting the pages in one order (at most 8 wordings). `found` then counts a document twice when two wordings find it further down than the page asked for, and facets count the first wording only. With `group_by` such synonyms are not read.
- Of a curation, the query (`exact` or `contains`), tags, the time it holds from and to, pins, hides, `filter_by`, `sort_by`, `replace_query` and `remove_matched_tokens` are read, of the first rule a search meets. What a curation pins or hides is taken out of the search itself (`Options.without`), so `found` is exact on every page; with `filter_curated_hits`, of the curation or of the search, a pin is put in only when it passes `filter_by`. `{field}` placeholders are not read.
- `highlight` and `highlights` mark the words asked for, the start of a word for the last one, words with a typo and one-word synonyms, in the fields searched or named by `highlight_fields`, with `highlight_full_fields`, the two tags, `snippet_threshold` and `highlight_affix_num_tokens`. A word is marked wherever it could have matched, also where a closer match made a typo unnecessary. `text_match` orders hits as Typesense's does without being its number.
- `facet_query` searches the 10,000 most frequent values of the facet, by the starts of their words.
- A number that is a facet is counted by ranges (`facet_by=year(old:[1900,1960], new:[1960,])`), each range by asking again with it as one more filter. Facets come in the order asked for, and a ranged one carries the field's `avg`, `min`, `max` and `sum` over everything found: "vej" (304,416 streets) with three ranges takes 19 ms.
- Stopword sets (`/stopwords`) are kept, and a search that names one with `stopwords=` leaves those words out.
- Not there: a `union` of searches, infix search, stemming and `locale`, nested fields, grouping by more than one field, analytics, vector search, and the routes Typesense had for synonyms and overrides before version 30.
- An alias may name a collection that is not there yet, and finds nothing until it is. Dropping a collection drops the aliases that name it, which Typesense keeps.
- A `PATCH` that changes what is indexed makes the collection again from its own documents and exchanges the two in one step. Searches go on meanwhile; writes to it wait.
- Every string field is kept twice, as words and as whole values, because any field can be filtered by its whole value with `:=`.
- With a `default_sorting_field` a search orders by text match and then by that number. The search is told that order, so it keeps the best page by both and does not read the other matches for it: "vej s" (75,849 matches) takes 18 ms with an exact count and 11 ms without, against 7.7 ms by text match alone. Over the mix that is 0.3 ms at the median, 3.8 ms at the 95th percentile, 14 ms at the 99th and 35 ms at most.
- A filter by words with no query (`q=*&filter_by=name:vej`) starts from the words' own lists, and when the words are the whole filter their documents are the answer with nothing asked of any other. A word in few documents is quick ("gamle vej", 646 streets: 0.25 ms). "vej" (303,187 streets) took 24 ms before the second of those; it has not been timed since.
- Keys made through this API are kept in `node.json` as they are, as Typesense keeps its own, because its scoped keys are signed with the key itself. Keys made through the node's own API are kept as hashes.

### The server under load

665,385 streets with six columns, on a laptop whose other programs kept its load average at 14 to 18 on 11 cores throughout, so every time here is longer than the server's own. `zig build load` asks at a fixed rate and times each search from when it was due, so a late answer is charged in full. The 1,190 queries of the mix are asked in turn.

| | Answered | From when sent: median / 95th / 99th | From when due: 95th / 99th |
|---|---|---|---|
| 1,000 a second, nothing kept (`--cache-mb 0`), 8 connections | 1,000 a second, none failed | 0.30 / 9.2 / 18 ms | 27 / 51 ms |
| 1,000 a second, answers kept | 1,000 a second, none failed, 81% from what was kept | 0.09 / 1.2 / 7.6 ms | 2.9 / 14 ms |
| 5,000 a second asked, nothing kept, 32 connections | 4,127 a second, none failed | 1.8 / 33 / 64 ms | behind |
| 500 a second with exact counts while all 665,385 documents are put again | 484 a second, none failed | 0.93 / 45 / 114 ms | 451 / 555 ms |

- **Memory:** 147 MB resident while serving, 454 MB at the most while every document was replaced.
- **Loading over HTTP** in requests of 5,000 documents: 14.5 s (46,000 a second), each request synced to the drive; 25.9 s when it replaced every document while the collection was searched.

Those runs were before writes had threads of their own. The same on Linux afterwards (aarch64, kernel 6.8, a VM of 4 CPUs and 2 GB on the same busy laptop, with the load tool on the same 4 CPUs as the server):

| | Answered | From when sent: median / 95th / 99th | From when due: 95th / 99th |
|---|---|---|---|
| 1,000 a second, nothing kept, 8 connections | 1,000 a second, none failed | 0.16 / 8.1 / 14 ms | 21 / 62 ms |
| 1,000 a second, answers kept | 1,000 a second, none failed, 92% from what was kept | 0.05 / 0.34 / 3.3 ms | 0.43 / 6.0 ms |
| 5,000 a second asked, nothing kept, 32 connections | 3,978 a second, none failed | 4.1 / 20 / 30 ms | behind |
| 500 a second with exact counts while all 665,385 documents are put again | 497 a second, none failed | 0.65 / 30 / 56 ms | 157 / 277 ms |

- **Memory:** 174 to 268 MB resident while serving, 491 MB at the most while every document was replaced.
- **Loading over HTTP:** 15.9 s (42,000 a second) synced, 18.8 s when it replaced every document while the collection was searched. The slowest request of 5,000 documents took a second.
- **Reading every document back:** 665,385 in 67 pages, 2.1 s.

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

Collections, on the same 665,385 streets (macOS, where every sync now waits for the drive itself):

| Measure | Result |
|---|---|
| Putting them all, committing every 1,000, segments of 8,192 merged in the background | 8.1 s (82,000 a second); 6.5 s (101,000 a second) committing every 8,192 |
| The same when a sync stopped at the drive's memory, as it did before | 4.5 s (147,000 a second); it was 20 s when a merge indexed its documents again |
| Memory while putting them | 98 MB of its own, 282 MB resident with the mapped files |
| The slowest commit | about 100 to 170 ms; 985 ms with merges inside the commit |
| Writing to the log and memory alone, before any segment is built | 1.1 s (600,000 a second) |
| The first search after a write | 0.2 to 0.3 ms after 1 or 10 documents, 0.9 ms after 100, 6.6 ms after 1,000, 28 ms after 5,000 |
| One document, a commit and a search, 2,000 times | median 0.5 ms, 95th percentile 1.9 ms, slowest 11 ms |
| The 1,190 queries over the two segments that leaves | median 0.06 ms, 95th percentile 1.0 ms, slowest 3.9 ms; the same first result and count as one segment for every query, filtered or not |
| Memory while serving those | 8 MB of its own, 99 MB resident with the mapped files |
| Merging everything into one segment (`optimize`) | 0.9 s, 78 MB of its own (was 6.8 s and 544 MB) |
| Four copies, 2.66 million documents: putting them, then `optimize` | 25 s (107,000 a second, before syncs waited for the drive) with 154 MB of its own; 14 s with 353 MB of its own |
| Killed with SIGKILL at a random moment, 600 times over 318,000 changes, merges running in the background | every change reported done was there afterwards, and nothing half done |
| The power cut at a random step of a commit, a flush or a merge, in a model of what a disk then holds | everything committed is there, and of the rest only the first few changes; seven planted faults are each caught |

Not good enough yet:

- The server's times above are from a laptop that was busy with other work, and on Linux from a small VM on it that the load tool shared: they say little about its tail. They have to be taken again on a quiet machine.
- While documents are loaded, one search in a hundred still takes 56 ms or more, and one request of 5,000 documents took a second on Linux. Why has not been looked into.
- The threads that write are four for the node, and a write waiting for its collection keeps one: four waiting on one collection hold up the writes to the others.
- A deadline stops the loops that read lists, not the looking up of words with typos, nor the counting and sorting of matches already read.
- A reading of every document starts again when the collection's segments change under it.
- Whoever can read `node.json` can make scoped keys of the keys in it, though not use the keys themselves: the hash kept there is what a scoped key is signed with.
- The server has no TLS of its own, and limits are kept by each node for itself.
- A merge builds the table of ids of its segment in memory, 16 bytes or more for each document, and `optimize` of 2.66 million documents took 353 MB. Segments made by a merge are capped at a million documents unless `optimize` is asked for.
- Loading 100,000 documents a second is reached on this laptop only when commits are 8,192 documents or the log is not synced. It has not been measured on Linux, or on the 15.5 million streets.
- The power-cut test is a model of a disk. It checks the order of writes and syncs, not the drive or the operating system.
- A facet or a count over a text query reads every match, though it no longer scores them: the time grows with the number of matches. So does a sort by a column when the documents that come first in that order do not have the words.
- A filter that says what a document must not be (`NOT`, `!=`) is asked about each document.
- Building one segment file with `index` still takes memory that grows with it.
- None of this has been measured on the full 15.5 million streets yet.

## What it will be

- **One static binary** that serves the native HTTP API it has now, plus Typesense-compatible and Meilisearch-compatible APIs, so existing clients keep working.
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
tools/crash_loop.py zig-out/bin/zig-search /tmp/crash 300   # kill a writer 300 times; nothing reported may be lost
zig build bench -- zig-out/bench.json   # zig-bench benchmarks, JSON results
bun test ts                     # the Bun binding against zig-out
bun scripts/check-pin.ts        # the Zig pin agrees across zon, deps.yaml, CI and this README
```

## Dependencies

Zig dependencies are declared in `build.zig.zon` with a hash, never as relative paths, so a fresh clone builds without sibling checkouts: pantry registry tarballs, and [zig-http](https://github.com/zig-utils/zig-http) by commit until it has its first release there.

## License

MIT
