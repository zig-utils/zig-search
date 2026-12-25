# Design

This is the plan the engine is being built to. Parts that exist are marked in the README; the rest is intent, and the numbers in "Targets" are goals to be measured, not results.

## Goals

1. Keep the index on disk. Memory use is the operating system's page cache, so an index can be larger than RAM and starting the server does not rebuild anything.
2. Build a new version of a collection beside the live one and switch in one step.
3. Answer instant-search queries (a prefix on the last word, with typos) in a few milliseconds on tens of millions of documents, including one- and two-letter prefixes and very common words.
4. Be usable three ways: as a server, as a Zig or C library, and in-process from Bun.

## Storage

- A collection is a set of **immutable segments**, each a memory-mapped file, plus a write-ahead log and a small in-memory segment for writes that have not been flushed. Merges combine small segments. See [Collections](#collections).
- A **manifest** names the live segments. Replacing it is atomic, which is what makes snapshots (hard links), replicas (ship the new segments) and alias swaps cheap.
- Deletes are a bitmap per segment until a merge drops the documents.

## Text

- `src/analysis.zig` turns text into tokens: lower-cased, accents removed, invalid UTF-8 tolerated. The same code runs at index and query time.
- Two splitting modes: on any punctuation, or on whitespace only with punctuation removed (how Typesense reads text).
- Each ideograph is a token of its own. Thai, Lao, Khmer and Burmese, which are written without spaces, are split into syllables, and those of a query have to be next to each other. An emoji is a word.
- Forms of one letter are one: composed and decomposed accents, half-width kana, Arabic letters and their marks, polytonic Greek, ligatures, the digits of other scripts.
- **The rules have a version** (`analysis.Rules`), kept in every segment and in the manifest. Text has to be read for a search as it was for the index, so a collection goes on with the rules it was made with, and new ones are only for new collections. To move one to the new rules, index its documents again.
- With stemming, a word still being typed may be on its way to a stem that does not start with it ("happin", "happi"). For the last word of a query the stems of its likely endings are looked up as well.

## Term dictionary

One finite-state transducer (FST) per field per segment maps a term to its postings. Prefix search walks the FST from the prefix's node. Typo tolerance intersects the FST with a Levenshtein automaton, so only terms within the edit distance are ever visited.

## Postings

Document ids in blocks of 128, bit-packed, with the last id of each block kept apart so a reader can skip whole blocks: a common word beside a rarer one is unpacked only where the rarer one has documents. Each block also records the best score inside it, which lets a top-k query stop early. Filters, deletes and facets use compressed bitmaps.

Documents are numbered in the order of the collection's default ranking (for example `importance`), so the best documents for a term come first in its postings. One- and two-letter prefixes keep a ready top-k list.

## Ranking

One pipeline of rules (words matched, typos, proximity, field weight, exactness, custom sort) that both Typesense's `text_match` plus `sort_by` and Meilisearch's ranking rules map onto.

What is built so far, in order of importance:

1. **Words.** A document must match every word of the query. When none does, any one word may be left out; when that finds nothing either, words are dropped from the end of the query until some do. The number left out is reported. A word typed twice needs two places in the document.
2. **Typos.** Words of four characters or more may have one typo, words of seven or more two. A typo is a character added, removed or replaced, or two neighbours swapped. A wrong first character costs one typo more, which also keeps the search of the dictionary small. A missing space ("mainstreet") or an extra one ("main st reet") counts as one typo. Typos are only looked for when too few documents match as typed (by default: none).
3. **Proximity.** For each word and the next: how close together and in order they are, in a field that has both, up to four words apart.
4. **Exactness.** A word that matches a whole term beats one that only starts it.
5. **Place in the value.** A word that is a whole value beats one at the start or end of a value, which beats one in the middle. A field may hold several values, one to a line.
6. **Field.** Earlier in the list of searched fields is better.
7. **Document order.** Equal matches come back in the order they were indexed.

A query of one word is answered by merging its posting lists best class first, and stops when it has enough. A query of several words follows every matching document until it has enough, and from then on only narrower streams of documents that can still score better than the worst one kept. Both give exactly the result of scoring every document, which the fuzzer checks against a brute-force ranker.

The order of rules 2 to 6 is a setting. A sort may also come between them: by the first few of the rules, then by a column, then by the rest.

How rare a word is, for BM25, is counted over all segments, so scores do not depend on how the documents are spread. Removed documents count until a merge drops them.

A query of two common words is read as streams, best score first: the lists of each word that score one way, crossed with how near the two are. It stops at the first stream that cannot beat the worst document kept. For a common word followed by one or two letters still being typed ("vej s"), how near they are comes from **neighbour lists**: a term in 4,096 documents or more of a field keeps, for each one- and two-character start of a nearby word, the documents where the two are next to each other, one word apart, and two words apart.

The same lists answer a second word that repeats the first or starts it ("vej v", "rue rue"). The first word's own place is not a place for the second, and only the neighbour lists know where the second has one of its own, so the documents on them are read first and scored in full.

Streams pay off when many documents have both words. With few, or few that a filter lets through, every stream would be read to its end for nothing. So a short read of the documents with both words comes first, and the streams are used only if it finds as many as were asked for.

A query that matches nothing as typed is tried again with typos, with a space moved, and with words left out. Each word is looked up in the dictionary once for all of those.

## Columns and documents

A column holds one typed value per document, read in constant time: an integer (booleans are 0 and 1), a float, any number of keywords, or a geo point. Integers are stored as the difference from the least value in as few whole bytes as that takes. Keywords are stored once each, sorted, and a document holds their numbers; each keyword also has a posting list of its documents. A document may have no value in any column.

A column of numbers or points also has **buckets**: its documents cut into runs of about equally many by value (points: by place, along a curve that keeps near points together). A bucket knows its least and greatest value, or the box around its points, and has a posting list of its documents; every 64 buckets are a group with one list of them all. There are at most 4,096 buckets, of at least 256 documents. A search for all that is within a circle takes a bucket whose box is wholly inside it without reading its points.

Stored documents are gathered into blocks of about 8 KB, and each block is packed with LZ4. Returning a hit unpacks the one block it is in, and of that no more than up to the end of the document. A block that packing does not make smaller is kept as it is and read in place.

## Filters

```
country = dk AND population >= 10000
kind IN [street, square] OR NOT (rank < 3)
name = "Store Kongensgade" AND postcode EXISTS
geo_radius(location, 55.6761, 12.5683, 2000)
geo_box(location, 55.6, 12.4, 55.8, 12.7)
```

- Comparisons are `=`, `!=`, `<`, `<=`, `>`, `>=`; `IN [a, b]` is `= a OR = b`. `NOT` binds tightest, then `AND`, then `OR`.
- A keyword is compared as a whole string. A column with several keywords passes when any of them does.
- A document with no value passes no comparison. `!=` is exactly the opposite of `=`, so it does pass a document with no value.
- `geo_radius` takes metres. `geo_box` takes two corners, and its longitudes run eastwards from the first to the second, so a box may cross the date line.

The filter is applied inside the text search: the search goes as if the other documents were not in the index, so typos are allowed and words are left out by what is left after filtering. A test that every passing document must meet gives posting lists: a keyword's own list, or the lists of the buckets that can hold a number in the range or a point in the area (the groups' lists when that is more than 64 buckets, and none when it is more than a quarter of them). The search reads the smallest such set of lists beside the words when it is smaller than they are, and otherwise asks the filter about each document the words give. The text is parsed into a small tree that the Typesense and Meilisearch layers will build from their own syntax.

A filter that lists can say whole needs no document looked at. Each part of an `AND` that is about whole keyword values gives a group of lists a document must be in, or, under a `NOT`, lists it must not be in; `NOT (a OR b)` is `NOT a AND NOT b`. Where such a filter leaves too many documents to start from its shortest group, the lists are put together a window of 65,536 documents at a time, one bit each, and counts and pages are read from the bits.

Any other filter becomes bits too, once most of the documents would have to be asked (`Filter.bits`): when all that pass are wanted, or when the words of the query are in a good part of the index. A value's list gives its documents. A range or an area goes bucket by bucket: one wholly inside is taken without looking at a value, one outside is not opened, and only in those it cuts through is each document asked. When most buckets are inside, the few outside are read and the bits turned over, so `rank != 5` costs one bucket. `AND`, `OR` and `NOT` are then done a word of 64 documents at a time.

## When nothing has every word

A query that no document answers as typed is asked again with typos, with a space moved, and without each of its words: ten walks or so over the same lists. Two long lists that share nothing are the worst case for a walk, because every document of one is looked for in the other. So a walk that has turned down too many documents stops, puts each word's lists together as bits and goes on from where all of them agree (`Intersection.settle`). The bits are kept for the rest of the query, and the next way of asking starts from them.

## A whole query

1. The filter decides which documents exist for the query.
2. The text is searched. Text with no words matches every document.
3. Facets are counted over every match: how many documents have each value, most common first, and for numbers also the least, the greatest and the sum.
4. The matches are sorted by each sort in turn (relevance, a column either way, or distance from a point), then by document id. A document with no value comes last whichever way the sort goes. Only the page asked for is put in order.
   - When the order does not look at relevance and enough documents match as typed, which documents match is read without working out how well each does; only the page is scored.
   - Facets and a count with the default order take the page from a search that stops early, and the facets from that plain read of every match.
   - With no text, the first documents by a number or by distance are read from the column's buckets, nearest bucket first, and the read stops when no later bucket can hold a document that belongs on the page.
   - With text in such an order, the same read asks each document whether it has the words as typed. It is tried when the rarest word is in at least one document in 64, and given up after `read_ahead` documents (4,096, and 256 more for each one wanted), when every match is read instead. It also goes on until as many match as typed as a search would settle for without looking for typos.
5. With grouping, documents with the same value gather behind the best of them.
6. A page is taken, of groups or of documents, with the number of matches. When the page can be had without reading every match, the count is a lower bound and says so.

## Collections

A segment never changes, so a collection (`src/collection.zig`) is several segments and the little that is not in one yet.

- **The log.** Every change is first a record in a write-ahead log (`src/wal.zig`): the length of its payload, a 32-bit hash of the rest, a kind, and the payload, which is a whole document or the id of one to remove. Records gather in memory and `commit` writes them; a change is done when `commit` returns. With `sync` (the default) that is when they are on disk; without, when the operating system has them, which outlasts the process but not a power cut.
- **A cut-off end.** A process killed part-way through a write leaves a record cut short. Reading a log stops at the first record that is not whole and right, and the file is cut there before anything is added.
- **Fresh documents** are kept in memory. A search builds a segment of them when it needs one, and a second small one for the few that have come since, so that a write followed by a search does not build everything again.
- **A flush** writes the fresh documents as a segment file, starts a new log, and then replaces the manifest: after 8,192 documents or 16 MB by default.
- **Finding a document by id.** Beside each segment is a table of 64-bit slots, at most two thirds full: half a hash of the id and the document's number. A put looks its id up in every segment, newest first; the half hash settles nearly every miss without reading a document, and a hit is checked against the stored document.
- **Removing.** Replacing or removing a document sets a bit for it in its segment. Searches leave those out (`query.Options.deleted`), and a merge drops them.
- **The manifest** names the segments in order, holds the removed bits of each, the schema with how its text is split into words, and which log goes with them. It is written to a new file and renamed over the old one, so it is always one state or the next. Files that no manifest names are cleared away when the collection is opened. It also has a checksum of each segment's two files, as they were written: `verify`, `restore` and `serve --check` read them whole and compare. Segments from before there were any have none, until a merge writes them again.
- **Opening** reads the manifest and plays the log back. Playing a record twice does no harm: a put first removes whatever has its id, and a delete of something gone does nothing. So the log may be older than the manifest beside it, which is what a merge leaves; and a merge commits the log first, so the removed bits it writes down are never ahead of it. A log that ends in a bad record was cut short, and is cut there. One with whole records after a bad one was damaged: those are played too, the log is written again from what was read, and as it was found it stays beside it as `wal-N.log.damaged`.
- **One writer.** Whoever opens a collection to write holds a lock on its `LOCK` file until it is closed or the process ends; another gets `CollectionInUse`. Opening clears away files no manifest names and cuts a half-written record off the log, which would destroy the work of a writer still at it. `openReadOnly` takes no lock and changes nothing on disk, so the commands that only read (`get`, `stats`, `inspect`, `verify`, `export`, `search`) can be used beside a running server; they see what was committed when they opened it.
- **Restoring** never writes to a file of the destination, since a snapshot's segments are hard links to the same bytes. The snapshot is copied beside it, opened to see that it is whole, and exchanged with it by renaming.
- **Merging.** Segments are of a size by how many documents they hold: up to 8,192, up to eight times that, and so on. Eight neighbours of one size are merged into one of the next, as is any segment more than half removed. Merging only neighbours keeps documents in the order they were last put, which is the order equal matches come back in. A merge runs on a thread of its own, from the segments, which never change, and a copy of which documents were removed when it began. A later commit takes it up: whatever was removed or replaced meanwhile is removed from the segment it made, and the manifest is replaced.
- **What a merge writes** (`src/merge.zig`) comes from what the segments hold, without reading a document as text again. Blocks of stored documents with nothing removed are copied as they are. The term dictionaries are walked together and the posting lists of a term joined, with documents renumbered. The ready lists for short prefixes and the neighbour lists are joined from the old ones; for a word that only now is common enough to have neighbour lists, they are made from a part of each segment that keeps, for every document, the words of each field in order. Columns are written again one at a time. Asked to pack the stored documents again, a merge writes byte for byte the segment that indexing the same documents would, which is what its test and its fuzzer check.
- **A segment larger than memory** (`src/bulk.zig`). A builder holds every posting until its last document, so `zig-search index` gives it a limit: when what it has taken from the system reaches half of `--memory-mb` (writing a part takes about as much again), it is written out as a part and begun again, and at the end the parts are merged with their stored documents packed again. That is byte for byte what one builder would have written, which the tests check, so the limit is only about memory and time. A part has its own pages and gives all of them back; a general allocator kept some tens of megabytes of every part. The segment is renamed into place once whole.
- **Power cuts.** A file is synced before anything names it: a segment and its table of ids before the manifest, the manifest before it is renamed, a new log before the manifest that goes with it, and the directory after the renaming; an old log or segment is removed only after that. `src/power.zig` is a model of a disk losing power (a file keeps what was synced and some part, or rubbish, of the rest; a directory keeps its last synced state and the first few changes since), and the fuzzer cuts the power at every kind of step and opens what is left. On macOS a sync asks the drive to write out its own memory as well (`F_FULLFSYNC`).
- **Reading a document** (`src/document.zig`). An ordinary document (one object, plain strings and numbers) is read by a small reader of its own that falls back to the general JSON parser for anything unusual; a fuzzer holds the two to the same answer.

### Searching several segments

Every segment is asked, and the answers are put together: pages merged by the same keys a segment sorts by (a keyword by its text, since a segment's own numbering of its strings means nothing outside it), counts added, facet values added up by value, groups joined by value.

What comes back does not depend on how the documents are spread over segments. A search of one segment decides for itself how far to go: the query as typed if enough match that way, otherwise with typos and moved spaces; and when nothing has every word, without any one of them, then with fewer and fewer from the start. Left to themselves, two segments would decide differently, and a document with a typo in one would be returned although enough matched as typed in the other. So the collection decides for all of them: it asks how many match one step as typed, across segments, stopping as soon as there are enough, and then asks each segment for exactly that step (`segment.Stage`). The fuzzer checks that a collection, whatever its segments, answers as one segment built from the same documents does.

## Vectors

An HNSW graph per segment with int8 (and optionally binary) quantization, memory-mapped. A segment indexed in parts has only the vectors in its parts; the merge makes the graph once, in document order, so it is the graph that indexing in one go makes. Filtered nearest-neighbour search uses the same bitmaps as text filters. Hybrid search fuses the text and vector rankings. It takes so many of the best of each, and more for a later page; what was put in place from the first so many keeps its place, so pages do not repeat a document.

## Server

`zig-search serve <directory>` is the node: [src/server.zig](../src/server.zig) over [zig-http](https://github.com/zig-utils/zig-http).

- **Threads.** One event loop per core. A search is answered by the worker that read it: a shared lock on the node to find the collection, the collection's own shared lock to read it, and no hand-off. On Linux every worker has its own `SO_REUSEPORT` listener; macOS would give every connection to one of them, so there one thread accepts and gives each worker its turn.
- **Searches beside writes.** A collection keeps two answers to "which documents are removed": the truth, which the writer changes as it goes, and what searches have been shown. `refresh` builds the segments of fresh documents outside the lock, then under it puts them in place and shows the removals. So a search sees each document as it was or as it is, never neither, and is held up only for that swap. A flush and a merge swap their segments in the same way.
- **Writes.** Everything that changes something is handed to a few threads kept for that (`zig-http`'s `ctx.later()`): the worker goes on with its other connections and sends the answer when a writer has it, so no worker waits for a drive or for a write's turn. The request's body is read where the worker has it; nothing is copied but its head. Writes to one collection take turns. A request's documents are logged, committed, refreshed and only then answered. A collection that is dropped is closed when the last search of it ends.
- **Room for searches.** The lock lets a writer that has just let go take it again before the searches that wait. So a large write is done in small parts, and before each it waits a little while searches are waiting. Merges are taken up, their files synced and dropped collections closed by one thread for such chores, never by a search.
- **Namespaces** are tenants: a directory each, with limits on collections, documents and searches a second (a bucket that holds a second's worth), and counters of what was used. Nothing of one can be named from another. Snapshots and dumps are in no limit, so only the node's own key makes them; they go when their namespace is dropped.
- **Keys.** The node's own key comes from the environment and may do anything. Other keys are random, shown once and kept as SHA-256 hashes in `node.json` beside the namespaces and aliases, which is written whole and renamed into place. A key has a namespace, a role, the collections it reaches and its own rate.
- **Scoped keys.** `zss_<key id>.<scope>.<mac>`: the scope is base64url of a JSON object (`filter`, `collections`, `expires`), the mac is HMAC-SHA256 of that text under the SHA-256 of the key, which is what the node keeps of a key. So the holder of a search key makes one without asking, and the node checks it without a table. It has its key's namespace, collections and rate, searches only, and its filter is put before the search's own with `AND`. It goes when its key goes.
- **Filters put together** (a scope's, a tenant token's, a curation's and the search's own) are each read to their end alone before they are joined as text, so none can close a parenthesis it did not open. Pinned documents have to pass a scoped key's filter too.
- **Keys made by keys** reach no further than the key that makes them, and a key sees and changes only keys within its own reach.
- **Aliases** are a name for a collection, changed under the node's lock: the step that moves a release.
- **Answers kept.** Each collection keeps answers by the question's bytes (with a scoped key's filter before them), with the collection's generation, which every write raises. A question may be in any of the four places of its row; a new one takes the place of the same question, else an empty place, else an answer from before the last change, else the one asked for longest ago. One budget of memory is shared by the node.
- **Deadlines.** A search has a time by which it stops looking further. It is asked between the steps of a search (all words, one left out, fewer) and, every 256 documents, by the loops that read lists: once it has passed, every list is at its end, and what was found by then is returned marked `partial`, with a count that is a lower bound. Only what leads a loop is stopped, so a document is never scored from half its lists.
- **Reading everything back.** A page of documents is read from the segments in their order, skipping what searches no longer see, and its cursor is a segment's id and a place in it. A flush or a merge changes the segments, and a cursor from before goes on after the document it names, wherever that is now; when that document is gone it is refused (410) and not guessed at.
- **Stopping.** The server finishes the requests it has taken before the node closes, and the node opens every collection before the server listens. Each collection's `LOCK` keeps a second process from opening it.
- **Two ports.** With `--admin-port` the node has two listeners and each request knows by which it came. One that came by the other port finds the node's own key to be no key, and the paths about the whole node are refused after the path is decoded, so `/%6beys` is `/keys`. It does not go by a header, which a proxy may forget to send.
- **Where a key may be used** (`src/whence.zig`) is asked wherever a key is found, also for what is signed with it. The address is the connection's; only when that is one of `--trusted-proxies` is `X-Forwarded-For` read, from its end, up to the first address that is no such proxy. An origin is what a browser says of a page. Anything else can say what it likes, so it keeps other sites from using a key and nobody from copying one.
- **When a key was last used** is a number in memory that a request sets when it is let in. It is written to `key-use.json` by the thread for chores and at the end, never by a request, and is no part of `node.json` or of what a cluster agrees on.
- **Metrics.** Prometheus text at `/metrics`: requests, errors, rate limits, documents, cache, and a histogram of search times.
- **Not yet:** TLS, replicas fed by segment shipping, limits shared between nodes. Multi-writer consensus is out of scope for now.

### The Typesense API

`src/typesense.zig` answers Typesense's paths on the same node. It keeps nothing of its own kind: a Typesense collection is a collection of the node made from the declared fields, and the declaration is written beside it in `typesense.json`. Every string field is searched text, in the order declared, and every field is a column. `filter_by` is rewritten into the node's filter language and parsed by the same parser; `sort_by`, `facet_by` and `group_by` become the same options the node's own search takes.

- **Changing fields.** What is indexed cannot change in place, so a `PATCH` that changes it builds a second collection from the stored documents in `.rebuild-<name>`, renames the old one to `.aside-<name>` and the new one to the name, and lets the old one go when its last reader does. A node that stops between the two renames finds `.aside-<name>` with nothing under the name and puts it back; anything else with those prefixes is cleared away when the node opens. A `PATCH` that only names `synonym_sets` or `curation_sets` writes the declaration and builds nothing. A declaration does not say all of a collection made by the node's own API, such as its vectors, its `id` or how its text is split. So the second collection is not made from the declaration: it is made from the schema there is, with what differs between the declaration before the `PATCH` and after it (`Schema.changed`). The settings of the Meilisearch API are taken up the same way, and each of the two APIs carries along what the other keeps beside the collection.
- **Documents by id.** One segment does not know ids; a collection does. `Options.without` names documents that are not there for one query and `Options.only` the only ones that are: a collection finds each in its segments and gives the search a copy of that segment's removed documents with them added (or with all but them). Counts, facets and pages then need nothing more. A curation's pins and hides, and the question whether a pin passes a filter, go this way.
- **Text match, then a column.** Typesense's default order is by text match and then by `default_sorting_field`. A search keeps only the best `limit` documents, and of two that match equally it kept the one added first, so the page by another second order needed every match read and sorted. `SearchOptions.tie` gives the search that second order: of equal matches it keeps the one that comes first by it. A class of posting lists that all score the same is read whole and its first few taken; the walk over several words follows a stream as long as a document in it can match as well as the worst kept, not only better; the two-word shortcut, which stops by the order of adding, is not used.
- **A whole value, from the search index.** `field IS "value"` passes a document that has a value of the field made of those words and no others, in order. For one word that is the first of the word's three posting lists, which holds the documents where it is a whole value. For more it is the documents with every word, kept when the words stand one after the other (their positions) and the words before and after are in other values (the field's forward record, where a value's end leaves a gap). So a string needs no column to be asked for a value, and the Typesense layer keeps one only for a facet or a sorted field.
- **Words in filters.** `field:value` on a string becomes `field HAS "value"` in the node's filter language. A filter is tied to one segment before it is used, and that is when `HAS` is answered: the segment is asked for every document with all the words in that field, as typed, and the test is a search in that sorted list. Nothing is read per document afterwards, and a word no document has makes the test one that nothing passes.
- **Synonyms of more than one word** cannot be a function from a word to words. The query is written again with each other member in place of the one it has, each wording is searched from the first hit up to the end of the page asked for, and the hits are put in one order by the same keys the search was ordered by, read from the documents. No wording leaves a word out unless none of them finds anything.
- **Rules for both.** The node's own searches read the same synonym and curation sets, through `typesense.Rules`, and make their highlights with the same `Marks`.
- **Highlights** are made from the documents of the page alone: each field's text is cut into words as it was when indexed, and a word is marked when it is one asked for, starts with the last one, is within the typos its length allows, or is a synonym.
- **Keys.** `POST /keys` makes a key of the caller's namespace; its actions become a role (search, write or admin). A scoped key is base64 of an HMAC-SHA256 of its parameters under the parent key, the key's first four characters, and the parameters. The node finds the parent by those characters and the signature, which it has to try with each key that begins so. It remembers by their hashes which key a real one was made from, so it does that once, and not at all for one that names its key (`key_id`); one that is not real is not remembered. It then lays the parameters over every search: a `filter_by` is added to the search's own with `&&`, anything else replaces what the search says. Only a key that can do no more than search makes scoped keys, and a scoped key is no key on the node's own paths, where its parameters would not be read.
- **Synonym sets, curation sets and presets** are kept per namespace in `typesense-extras.json` and held in memory as one value that never changes: a change builds another and exchanges them, and a search holds the one it started with. Synonyms reach the engine as a function from a word to the words that count as it (`SearchOptions.synonyms`), asked when a word's posting lists are looked up. Curation is done around the search: it is asked for enough from the start to fill the page without the hidden documents, and the pins are put in their places.
- **Orders by chance and by a rounded distance.** `_rand(seed)` orders by a hash of the seed, the document's number and a salt taken from its segment, so nothing is kept or drawn. The distance of `exclude_radius` counts as none within the radius, and that of `precision` is rounded up to a multiple; the distance shown is the true one. Neither can be read in the order of a column.

### The Meilisearch API

`src/meilisearch.zig` answers Meilisearch's paths, with what an index was told and has found out about its fields beside it in `meilisearch.json`.

- **Writes done after they are answered.** A field that is new makes the index again, which holds its writer for as long as it takes. When the index has more than `Options.rebuild_at_once` documents the request is put off before it has changed anything: it is written to `<namespace>/.meili-queue/<task>`, recorded as an `enqueued` task and answered. One thread does what was put off, a namespace's writes in the order of their tasks, by the same code that answers a request. While a namespace has any waiting, its other writes wait too, or a delete could overtake the document it deletes.
- **Stopping in the middle.** The file goes only after the task's end is written down. At the start each file without an ended task is done, from its beginning if it had begun, which for every write but a swap comes to the same. A swap that had begun is recorded as failed, for doing it twice would undo it. A swap moves the first index to `.trade-<a>.<b>` meanwhile, so that a node that stopped between its renames finds both names there and gives back whichever has no index.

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
