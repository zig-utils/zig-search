# Design

This is the plan the engine is being built to. Parts that exist are marked in the README; the rest is intent, and the numbers in "Targets" are goals to be measured, not results.

## Goals

1. Keep the index on disk. Memory use is the operating system's page cache, so an index can be larger than RAM and starting the server does not rebuild anything.
2. Build a new version of a collection beside the live one and switch in one step.
3. Answer instant-search queries (a prefix on the last word, with typos) in a few milliseconds on tens of millions of documents, including one- and two-letter prefixes and very common words.
4. Be usable three ways: as a server, as a Zig or C library, and in-process from Bun.

## Storage

- A collection is a set of **immutable segments**, each a memory-mapped file, plus a write-ahead log and a small in-memory segment for writes that have not been flushed. Background merges combine small segments.
- A **manifest** names the live segments. Replacing it is atomic, which is what makes snapshots (hard links), replicas (ship the new segments) and alias swaps cheap.
- Deletes are a bitmap per segment until a merge drops the documents.

## Text

- `src/analysis.zig` turns text into tokens: lower-cased, accents removed, invalid UTF-8 tolerated. The same code runs at index and query time.
- Two splitting modes: on any punctuation, or on whitespace only with punctuation removed (how Typesense reads text).
- Each ideograph is a token of its own.

## Term dictionary

One finite-state transducer (FST) per field per segment maps a term to its postings. Prefix search walks the FST from the prefix's node. Typo tolerance intersects the FST with a Levenshtein automaton, so only terms within the edit distance are ever visited.

## Postings

Document ids in blocks of 128, bit-packed, with the last id of each block kept apart so a reader can skip whole blocks. Each block also records the best score inside it, which lets a top-k query stop early. Filters, deletes and facets use compressed bitmaps.

Documents are numbered in the order of the collection's default ranking (for example `importance`), so the best documents for a term come first in its postings. One- and two-letter prefixes keep a ready top-k list.

## Ranking

One pipeline of rules (words matched, typos, proximity, field weight, exactness, custom sort) that both Typesense's `text_match` plus `sort_by` and Meilisearch's ranking rules map onto.

What is built so far, in order of importance:

1. **Words.** A document must match every word of the query. When none does, words are dropped from the end of the query until some do, and the number dropped is reported.
2. **Typos.** Words of four characters or more may have one typo, words of seven or more two. A typo is a character added, removed or replaced, or two neighbours swapped. A wrong first character costs one typo more, which also keeps the search of the dictionary small. Typos are only looked for when too few documents match as typed (by default: none).
3. **Proximity.** For each word and the next: how close together and in order they are, in a field that has both.
4. **Exactness.** A word that matches a whole term beats one that only starts it.
5. **Place in the value.** A word that is a whole value beats one at the start or end of a value, which beats one in the middle. A field may hold several values, one to a line.
6. **Field.** Earlier in the list of searched fields is better.
7. **Document order.** Equal matches come back in the order they were indexed.

A query of one word is answered by merging its posting lists best class first, and stops when it has enough. A query of several words follows every matching document until it has enough, and from then on only narrower streams of documents that can still score better than the worst one kept. Both give exactly the result of scoring every document, which the fuzzer checks against a brute-force ranker.

Still to come: the order of the rules as a setting, custom sort, a pair index so that a very common word followed by a short prefix does not have to read every document with both, and counting a repeated query word against two different occurrences.

## Columns and documents

Per-field columns for filtering, sorting, faceting, grouping and geo (radius, bounding box, distance sort). Stored documents are kept in compressed blocks.

## Vectors

An HNSW graph per segment with int8 (and optionally binary) quantization, memory-mapped. Filtered nearest-neighbour search uses the same bitmaps as text filters. Hybrid search fuses the text and vector rankings.

## Server

- One event loop per core, zero-copy request parsing, a result cache, and a bound on concurrent work.
- A request that reaches its deadline returns the best results found so far with a flag, never an empty timeout.
- Multi-tenancy inside the engine: a namespace per project, hashed API keys, scoped keys, per-key rate limits, per-tenant quotas and usage counters.
- Availability in the first version: one writer and read replicas fed by segment shipping. Multi-writer consensus is out of scope for now.

## Targets

Measured against Typesense 30.2 on a 15.5 million document street index on 4 vCPUs:

| | Typesense 30.2 | Target |
|---|---|---|
| Steady memory | 3.5 GB | 1 GB resident or less |
| Import | more than twice steady memory; 28,000 to 42,000 documents a second | 1 GB or less; 100,000 documents a second or more |
| One-letter last word | 300 to 1,300 ms | under 10 ms |
| A word with 900,000 matches, uncached | 400 ms | under 10 ms |
| Instant-search mix | p95 111 to 173 ms, about 80 to 140 queries a second | p95 under 20 ms at 50 queries a second; 1,000 queries a second or more |

## Milestones

| | Milestone |
|---|---|
| Z0 | Repository, CI, releases |
| Z1 | Analysis, FST, postings, segment writer and reader, exact and prefix search |
| Z2 | Typos, ranking pipeline, proximity, short-prefix lists |
| Z3 | Filters, sort, facets, group, geo, document store |
| Z4 | Write-ahead log, live writes, deletes, merges, crash recovery |
| Z5 | Server and native API, keys, namespaces, quotas, metrics, cache |
| Z6 | Typesense-compatible API |
| Z7 | Meilisearch-compatible API |
| Z8 | Vectors, filtered nearest-neighbour search, hybrid search |
| Z9 | Snapshots to object storage, replicas, C ABI and Bun binding for the whole engine, 1.0 |
