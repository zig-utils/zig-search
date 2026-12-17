# Changelog

## ✨ Features

- **bench**: add reproducible head-to-head benchmark script ([f419bf9](https://github.com/zig-utils/zig-search/commit/f419bf9)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **z9**: add hard-link snapshots, segment-shipping replication, full _v1 C ABI, and Bun FFI binding ([59fc4ba](https://github.com/zig-utils/zig-search/commit/59fc4ba)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **vector**: add memory-mapped HNSW with int8/binary quantization, filtered kNN, and hybrid RRF ([e66ce52](https://github.com/zig-utils/zig-search/commit/e66ce52)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **meilisearch**: add Meilisearch API layer, async tasks, tenant tokens, and live driver compat suite ([cabb25f](https://github.com/zig-utils/zig-search/commit/cabb25f)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **typesense**: exact counts with curation, filter_curated_hits, and facets in the order asked ([e0d52b9](https://github.com/zig-utils/zig-search/commit/e0d52b9)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **typesense**: count a number by ranges, and start a word filter from the words' lists ([15e8e82](https://github.com/zig-utils/zig-search/commit/15e8e82)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **typesense**: filter strings by words, mark matches, and read more of Typesense ([a98ad7a](https://github.com/zig-utils/zig-search/commit/a98ad7a)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **server**: speak Typesense's API beside the node's own ([fe61b14](https://github.com/zig-utils/zig-search/commit/fe61b14)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- scoped keys, and every document read back a page at a time ([0f2d3bd](https://github.com/zig-utils/zig-search/commit/0f2d3bd)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- a search out of time stops in the middle of a step, with what it had found ([e8153b2](https://github.com/zig-utils/zig-search/commit/e8153b2)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- four places for each row of kept answers, the one asked for longest ago goes first ([eff94ee](https://github.com/zig-utils/zig-search/commit/eff94ee)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- writes on threads of their own, so a worker is never held up by one ([9eeefe9](https://github.com/zig-utils/zig-search/commit/9eeefe9)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- a load tool, a larger answer cache, and the server in the docs ([c786597](https://github.com/zig-utils/zig-search/commit/c786597)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- a server with a native API, namespaces, keys, limits, a cache and metrics ([fbeaf30](https://github.com/zig-utils/zig-search/commit/fbeaf30)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- searches from many threads beside the one that writes ([ef2b68e](https://github.com/zig-utils/zig-search/commit/ef2b68e)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- merges run on a thread of their own, so a commit does not wait for one ([e42e598](https://github.com/zig-utils/zig-search/commit/e42e598)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- a collection keeps how its text is split ([72cdd6b](https://github.com/zig-utils/zig-search/commit/72cdd6b)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- collections with live writes, deletes, merges and crash recovery ([bd37f9d](https://github.com/zig-utils/zig-search/commit/bd37f9d)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- buckets for range, area and sorted reads, packed stored documents, and matches without scores ([e4663ba](https://github.com/zig-utils/zig-search/commit/e4663ba)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- **cli**: columns when indexing, and filter, sort, facet and group when searching ([a632682](https://github.com/zig-utils/zig-search/commit/a632682)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- columns, filters, sorting, facets, grouping and geo search ([a137215](https://github.com/zig-utils/zig-search/commit/a137215)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- the order of the ranking rules is a setting ([0e46890](https://github.com/zig-utils/zig-search/commit/0e46890)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- repeated words, split and joined words, and leaving out any one word ([eefb638](https://github.com/zig-utils/zig-search/commit/eefb638)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- rank exact words and whole-value matches first ([b284039](https://github.com/zig-utils/zig-search/commit/b284039)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- count proximity per neighbouring pair, and drop words when nothing has them all ([9dbcf46](https://github.com/zig-utils/zig-search/commit/9dbcf46)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- rank results by typos, proximity, field and exactness ([6fe6024](https://github.com/zig-utils/zig-search/commit/6fe6024)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- add segments, search by words and prefix, and an index/search CLI ([7e27156](https://github.com/zig-utils/zig-search/commit/7e27156)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- add the term dictionary (FST) and posting lists ([fa2c49c](https://github.com/zig-utils/zig-search/commit/fa2c49c)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- start zig-search from zig-starter with text analysis ([b2b034b](https://github.com/zig-utils/zig-search/commit/b2b034b)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## ⚡ Performance Improvements

- **query**: pass secondary sort tie-breaker into segment search ([574b2ed](https://github.com/zig-utils/zig-search/commit/574b2ed)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- read ordinary documents without the general JSON parser, and a quicker check in the log ([917efbd](https://github.com/zig-utils/zig-search/commit/917efbd)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- merge segments from what they hold, without indexing their documents again ([8497d72](https://github.com/zig-utils/zig-search/commit/8497d72)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- merge only neighbours of one size, and build a small segment for documents put since the last search ([e890f62](https://github.com/zig-utils/zig-search/commit/e890f62)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- read a common word's first matches by a number or by distance from the buckets ([aa0a906](https://github.com/zig-utils/zig-search/commit/aa0a906)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- look each word up once per query, and answer repeated and filtered two-word queries from the neighbour lists ([0112a9a](https://github.com/zig-utils/zig-search/commit/0112a9a)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- start a filtered search from the filter's keyword lists, and sort only the page ([efd3bf3](https://github.com/zig-utils/zig-search/commit/efd3bf3)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- index with a third of the memory ([25d8de9](https://github.com/zig-utils/zig-search/commit/25d8de9)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- answer two common words from streams and neighbour lists ([c0bc24d](https://github.com/zig-utils/zig-search/commit/c0bc24d)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- faster block decoding, close-by skipping, and a cheaper typo walk ([b4d3cb4](https://github.com/zig-utils/zig-search/commit/b4d3cb4)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## 📝 Documentation

- text match and then a column, without reading every match ([7b1eaa7](https://github.com/zig-utils/zig-search/commit/7b1eaa7)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- writer threads, scoped keys, reading everything back, and the server on Linux ([aec2cb7](https://github.com/zig-utils/zig-search/commit/aec2cb7)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- direct merges, background merges, power cuts and the numbers after them ([c94ee04](https://github.com/zig-utils/zig-search/commit/c94ee04)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## ✅ Tests

- what a power cut leaves, and three faults it found ([22865e2](https://github.com/zig-utils/zig-search/commit/22865e2)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## 💚 Continuous Integration

- allow CI to be started by hand ([3637a23](https://github.com/zig-utils/zig-search/commit/3637a23)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## Contributors

- [Chris Breuer](https://github.com/chrisbbreuer) (@chrisbbreuer)
