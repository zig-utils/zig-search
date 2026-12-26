//! A segment: an immutable piece of an index, written once and then only read.
//!
//! A segment holds a set of documents, and for each indexed field a term dictionary and the
//! posting lists it points at. It is one contiguous run of bytes that is read in place, so a
//! segment file can be memory-mapped and searched without loading it.
//!
//! Layout:
//!
//!     magic
//!     stored documents, in packed blocks
//!     for each block the id of its first document, and where each block starts
//!     for each field: its posting entries, its term dictionary, its short-prefix dictionary,
//!     its neighbour dictionary, and the starts of each document's words
//!     footer: how text was split, the document count, and where each part above lives
//!     footer length (u32), magic
//!
//! Stored documents are gathered into blocks of a few thousand bytes, and each block is packed
//! with LZ4. A block starts with a byte that says whether it is packed, how many documents it
//! has, and the length of each. Returning a hit unpacks the one block it is in.
//!
//! Document ids are positions: the first document added is 0. When two documents match a query
//! equally well the lower id comes first, so documents should be added best first.
//!
//! A dictionary points at a posting entry: three posting lists, for the documents where the
//! term is a whole value, where it is at one end of a value, and where it is in the middle. A
//! document is in the first of the three it qualifies for.
//!
//! The short-prefix dictionary maps every one- and two-character start of a term to one ready
//! posting list of all the documents that have a term starting that way. Someone who has typed
//! a single letter is answered from that one list instead of from every term under the letter.
//!
//! The neighbour dictionary is kept for the terms that are in very many documents. For such a
//! term and every one- and two-character start of a word near it, it has the documents where
//! the two are next to each other, one word apart, and two words apart. A query like "vej s" is
//! answered from those lists and never reads every document that has both.
//!
//! The starts of a document's words are kept so that segments can be merged without reading
//! their documents again: a term that is in very many documents only once segments are put
//! together needs neighbour lists that none of them had, and those are made from this. For
//! each document it is the words of the field in order, each as its first two characters and
//! whether it ends a value. See `merge.zig`.
//!
//! ## How results are ranked
//!
//! A document matches when every word of the query matches one of its terms in a searched
//! field. When no document has every word, the query is tried with any one word left out, and
//! after that with more and more words dropped from its end, until some document matches. A word that is in the query several times needs as many places in the document:
//! each one it lacks counts as a dropped word. The same goes for a last word that is the start
//! of an earlier one ("kotimaki koti"). A term matches a word exactly, as a longer term the word starts (last word only, when
//! prefix search is on), or within the typos allowed for the word's length (a term that starts
//! with another character than the word is charged one typo more). For each word only
//! the document's matches with the fewest typos count. Matching documents are then ordered by:
//!
//! 1. words: how many words of the query had to be dropped, fewer first;
//! 2. typos: the total over the words, fewer first;
//! 3. proximity: how close together and in order each word and the next are, in a field that
//!    has both (1 when adjacent and in order, at most 4; 4 when no field has both), summed;
//! 4. exactness: how many words match a term exactly, more first;
//! 5. edges: whether each word sits at the start and at the end of a value. A word that is a
//!    whole value counts 0, one at either end 1, one in the middle 2, summed. This is what puts
//!    a street called "Dal" before "Dal Vej" for the query "dal";
//! 6. attribute: how early in the list of searched fields each word is found, summed;
//! 7. document id, lower first.
//!
//! Exactness, edges and attribute are taken from one match per word: the one that is best by
//! those three in that order.
//!
//! The order of rules 2 to 6 is a setting (`SearchOptions.rules`); the above is the default.
//!
//! A field can hold several values (the names of a street, say): separate them with a line
//! break. Words in different values are never close to one another.
//!
//! Typos are only looked for when the query has too few matches without them: by default, none.
//! A missing or extra space is looked for at the same time: two neighbouring words of the query
//! written as one, or one word written as two. Either counts as one typo, and the words it
//! makes are then matched as typed.
const std = @import("std");
const analysis = @import("analysis.zig");
const stemmer = @import("stemmer.zig");
const document_mod = @import("document.zig");
const fst = @import("fst.zig");
const levenshtein = @import("levenshtein.zig");
const postings = @import("postings.zig");
const columns = @import("columns.zig");
const vector = @import("vector.zig");
const lz4 = @import("lz4.zig");

const Allocator = std.mem.Allocator;

pub const magic = "ZSEG0007";

pub const Error = error{InvalidSegment};

/// Most words of a query that are searched; the rest are ignored.
/// At most this many groups of a filter's lists are used to narrow a search.
const max_required = 4;
pub const max_query_words = 32;
/// Most fields one search can cover.
pub const max_search_fields = 64;
/// The most one pair of neighbouring words adds to the proximity of a document.
pub const max_pair_distance = 4;

/// Collects documents in memory and writes them out as one segment.
pub const Builder = struct {
    allocator: Allocator,
    /// Owns field names and term strings.
    arena: std.heap.ArenaAllocator,
    config: analysis.Config,
    fields: []Field,
    stored: std.ArrayList(u8) = .empty,
    docs: u32 = 0,
    /// The documents of the block that is still open, back to back, and the length of each.
    pending: std.ArrayList(u8) = .empty,
    pending_lens: std.ArrayList(u32) = .empty,
    /// For each closed block: its first document, and where it starts among the stored bytes.
    block_firsts: std.ArrayList(u32) = .empty,
    block_starts: std.ArrayList(u64) = .empty,
    /// A block is closed and packed once it holds this many bytes of documents.
    store_block: u32 = 8192,
    /// A term in at least this many documents of a field gets neighbour lists there.
    pair_min_docs: u32 = 4096,
    /// About how many bytes finding the neighbours may take. Terms that need more are done a
    /// few at a time, each time reading the words of every document again.
    pair_memory: usize = 64 * 1024 * 1024,
    /// Documents in one bucket of a column of numbers or points, and buckets in a group: 0
    /// leaves it to the column. See `columns`.
    bucket_docs: u32 = 0,
    bucket_fan: u32 = 0,
    /// Where the segment is written as it is built, when it is not kept in memory.
    sink: ?*std.Io.Writer = null,
    /// How many bytes of stored documents there are so far.
    stored_len: u64 = 0,
    column_names: [][]const u8 = &.{},
    column_writers: []columns.Writer = &.{},
    vector_names: [][]const u8 = &.{},
    vector_builders: []vector.Builder = &.{},
    /// Reusable scratch buffers across `closeBlock` and `writeEntry`, avoiding per-block/per-term heap churn.
    block_scratch: std.ArrayList(u8) = .empty,
    entry_parts: [3]Lists = .{ .{}, .{}, .{} },
    entry_lists: std.ArrayList(u8) = .empty,

    const Field = struct {
        name: []const u8,
        terms: std.StringHashMapUnmanaged(Term) = .empty,
        /// The text of each term, by its id.
        texts: std.ArrayList([]const u8) = .empty,
        /// The term id of every word in the order it was added, with `ends_word_value` set on
        /// the last word of a value, and `end_of_doc` after each document.
        forward: std.ArrayList(u32) = .empty,
    };

    const ends_word_value: u32 = 1 << 31;
    const end_of_doc: u32 = std.math.maxInt(u32);

    /// Where a term appears, packed small while the segment is being built: for each time the
    /// term is in a document, how many documents on from the last time, and the position. A
    /// position carries two flags in its low bits: whether the word starts its value, and
    /// whether it ends it.
    const Term = struct {
        id: u32 = 0,
        last_doc: u32 = 0,
        /// How many documents have the term.
        docs: u32 = 0,
        /// Inline small buffer for 1..4 occurrences (~85% of unique terms never allocate on the heap).
        inline_len: u8 = 0,
        inline_buf: [8]u8 = undefined,
        bytes: std.ArrayList(u8) = .empty,

        fn deinit(self: *Term, allocator: Allocator) void {
            self.bytes.deinit(allocator);
        }

        inline fn data(self: *const Term) []const u8 {
            return if (self.bytes.items.len > 0) self.bytes.items else self.inline_buf[0..self.inline_len];
        }

        inline fn encodeVarint(buf: *[10]u8, value: u64) usize {
            if (value < 0x80) {
                buf[0] = @truncate(value);
                return 1;
            }
            var n: usize = 0;
            var rest = value;
            while (rest >= 0x80) : (rest >>= 7) {
                buf[n] = @as(u8, @truncate(rest)) | 0x80;
                n += 1;
            }
            buf[n] = @truncate(rest);
            return n + 1;
        }

        inline fn appendPair(self: *Term, allocator: Allocator, on: u32, position: u32) !void {
            // Hot path for single-byte deltas & positions (~95% of postings): handles both
            // inline buffer and spilled heap without building `tmp[20]`.
            if (on < 0x80 and position < 0x80) {
                if (self.bytes.items.len > 0) {
                    try self.bytes.ensureUnusedCapacity(allocator, 2);
                    self.bytes.appendAssumeCapacity(@truncate(on));
                    self.bytes.appendAssumeCapacity(@truncate(position));
                    return;
                }
                if (self.inline_len <= self.inline_buf.len - 2) {
                    self.inline_buf[self.inline_len] = @truncate(on);
                    self.inline_buf[self.inline_len + 1] = @truncate(position);
                    self.inline_len += 2;
                    return;
                }
                try self.bytes.ensureTotalCapacity(allocator, 32);
                self.bytes.appendSliceAssumeCapacity(self.inline_buf[0..self.inline_len]);
                self.inline_len = 0;
                self.bytes.appendAssumeCapacity(@truncate(on));
                self.bytes.appendAssumeCapacity(@truncate(position));
                return;
            }
            var tmp: [20]u8 = undefined;
            const n1 = encodeVarint(tmp[0..10], on);
            const n2 = encodeVarint(tmp[n1..][0..10], position);
            const slice = tmp[0 .. n1 + n2];
            if (self.bytes.items.len == 0) {
                if (@as(usize, self.inline_len) + slice.len <= self.inline_buf.len) {
                    @memcpy(self.inline_buf[self.inline_len..][0..slice.len], slice);
                    self.inline_len += @intCast(slice.len);
                    return;
                }
                try self.bytes.ensureTotalCapacity(allocator, 32);
                self.bytes.appendSliceAssumeCapacity(self.inline_buf[0..self.inline_len]);
                self.inline_len = 0;
            }
            try self.bytes.appendSlice(allocator, slice);
        }

        /// Unpacks into `lists`.
        fn expand(self: *const Term, allocator: Allocator, lists: *Lists) !void {
            lists.clear();
            const raw = self.data();
            var pos: usize = 0;
            var doc: u32 = 0;
            while (pos < raw.len) {
                const on: u32 = @intCast(takeVarint(raw, &pos));
                const position: u32 = @intCast(takeVarint(raw, &pos));
                if (lists.docs.items.len == 0 or on != 0) {
                    doc += on;
                    try lists.docs.append(allocator, doc);
                    try lists.counts.append(allocator, 0);
                }
                lists.counts.items[lists.counts.items.len - 1] += 1;
                try lists.positions.append(allocator, position);
            }
        }
    };

    /// Where a term appears: its documents, how often in each, and the positions in order.
    const Lists = struct {
        docs: std.ArrayList(u32) = .empty,
        counts: std.ArrayList(u32) = .empty,
        positions: std.ArrayList(u32) = .empty,

        fn deinit(self: *Lists, allocator: Allocator) void {
            self.docs.deinit(allocator);
            self.counts.deinit(allocator);
            self.positions.deinit(allocator);
        }

        fn clear(self: *Lists) void {
            self.docs.clearRetainingCapacity();
            self.counts.clearRetainingCapacity();
            self.positions.clearRetainingCapacity();
        }
    };

    const starts_value: u32 = 2;
    const ends_value: u32 = 1;

    /// `field_names` are the indexed text fields, in the order `add` takes their values.
    pub fn init(allocator: Allocator, field_names: []const []const u8, config: analysis.Config) !Builder {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const fields = try a.alloc(Field, field_names.len);
        for (fields, field_names) |*field, name| field.* = .{ .name = try a.dupe(u8, name) };
        const kept = analysis.Config{
            .split = config.split,
            .separators = try a.dupe(u8, config.separators),
            .index_symbols = try a.dupe(u8, config.index_symbols),
            .stem = config.stem,
            .cjk_bigrams = config.cjk_bigrams,
            .rules = config.rules,
        };
        // The arena is copied into the result last, once nothing more is allocated through `a`.
        return .{ .allocator = allocator, .arena = arena, .config = kept, .fields = fields };
    }

    /// Like `init`, for a segment that is written to `sink` as it is built instead of being
    /// kept in memory: stored documents go straight out, and `finishTo` writes the rest. The
    /// caller flushes `sink` afterwards.
    pub fn initTo(allocator: Allocator, field_names: []const []const u8, config: analysis.Config, sink: *std.Io.Writer) !Builder {
        var self = try init(allocator, field_names, config);
        errdefer self.deinit();
        self.sink = sink;
        try sink.writeAll(magic);
        return self;
    }

    /// Declares the columns: typed values that filters, sorting, facets, grouping and geo search
    /// read. Call once, before the first document.
    pub fn setColumns(self: *Builder, specs: []const columns.Spec) !void {
        std.debug.assert(self.count() == 0 and self.column_writers.len == 0);
        const a = self.arena.allocator();
        const names = try a.alloc([]const u8, specs.len);
        const writers = try a.alloc(columns.Writer, specs.len);
        for (specs, names, writers, 0..) |spec, *name, *writer, i| {
            for (specs[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, spec.name)) return error.DuplicateColumn;
            }
            name.* = try a.dupe(u8, spec.name);
            writer.* = columns.Writer.init(self.allocator, spec.kind);
        }
        self.column_names = names;
        self.column_writers = writers;
    }

    /// Declares optional dense vector fields indexed with HNSW. Call once, before the first document.
    pub fn setVectors(self: *Builder, specs: []const vector.Spec) !void {
        std.debug.assert(self.count() == 0 and self.vector_builders.len == 0);
        if (specs.len == 0) return;
        const a = self.arena.allocator();
        const names = try a.alloc([]const u8, specs.len);
        const builders = try a.alloc(vector.Builder, specs.len);
        for (specs, names, builders, 0..) |spec, *name, *builder, i| {
            for (specs[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, spec.name)) return error.DuplicateColumn;
            }
            name.* = try a.dupe(u8, spec.name);
            builder.* = vector.Builder.init(self.allocator, spec);
        }
        self.vector_names = names;
        self.vector_builders = builders;
    }

    /// Only keeps the vectors that are added, until `connectVectors` makes their graphs: see
    /// `vector.Builder.deferred`. Call after `setVectors`, before the first document.
    pub fn deferVectors(self: *Builder) void {
        std.debug.assert(self.count() == 0);
        for (self.vector_builders) |*vb| vb.deferred = true;
    }

    pub fn connectVectors(self: *Builder) !void {
        for (self.vector_builders) |*vb| try vb.connect();
    }

    pub fn deinit(self: *Builder) void {
        for (self.vector_builders) |*vb| vb.deinit();
        for (self.column_writers) |*writer| writer.deinit();
        for (self.fields) |*field| {
            var terms = field.terms.valueIterator();
            while (terms.next()) |term| term.deinit(self.allocator);
            field.terms.deinit(self.allocator);
            field.texts.deinit(self.allocator);
            field.forward.deinit(self.allocator);
        }
        self.stored.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.pending_lens.deinit(self.allocator);
        self.block_firsts.deinit(self.allocator);
        self.block_starts.deinit(self.allocator);
        self.block_scratch.deinit(self.allocator);
        for (&self.entry_parts) |*entry_part| entry_part.deinit(self.allocator);
        self.entry_lists.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn count(self: *const Builder) u32 {
        return self.docs;
    }

    /// Packs the open block of stored documents and writes it out.
    fn closeBlock(self: *Builder) !void {
        if (self.pending_lens.items.len == 0) return;
        const allocator = self.allocator;
        const block = &self.block_scratch;
        block.clearRetainingCapacity();
        try block.append(allocator, 1);
        try putVarint(allocator, block, self.pending_lens.items.len);
        for (self.pending_lens.items) |len| try putVarint(allocator, block, len);
        const head = block.items.len;
        try lz4.compress(allocator, self.pending.items, block);
        if (block.items.len - head >= self.pending.items.len) {
            // Packing did not help: kept as it is, and read in place.
            block.items.len = head;
            block.items[0] = 0;
            try block.appendSlice(allocator, self.pending.items);
        }
        try self.block_firsts.append(allocator, self.docs - @as(u32, @intCast(self.pending_lens.items.len)));
        try self.block_starts.append(allocator, self.stored_len);
        if (self.sink) |sink| try sink.writeAll(block.items) else try self.stored.appendSlice(allocator, block.items);
        self.stored_len += block.items.len;
        self.pending.clearRetainingCapacity();
        self.pending_lens.clearRetainingCapacity();
    }

    /// Adds a document and returns its id. `stored` is kept as it is and handed back for a hit;
    /// `values[i]` is the text of field `i` (empty when the document has none).
    pub fn add(self: *Builder, stored: []const u8, values: []const []const u8) !u32 {
        return self.addWith(stored, values, &.{});
    }

    /// Like `add`, with the document's value in each column, in the order they were declared.
    /// No `column_values` at all means the document has none.
    pub fn addWith(self: *Builder, stored: []const u8, values: []const []const u8, column_values: []const columns.Value) !u32 {
        return self.addFull(stored, values, column_values, &.{});
    }

    /// Like `addWith`, also adding optional vectors for declared vector fields.
    pub fn addFull(self: *Builder, stored: []const u8, values: []const []const u8, column_values: []const columns.Value, vector_values: []const ?[]const f32) !u32 {
        std.debug.assert(values.len == self.fields.len);
        std.debug.assert(column_values.len == 0 or column_values.len == self.column_writers.len);
        std.debug.assert(vector_values.len == 0 or vector_values.len == self.vector_builders.len);
        if (self.docs >= postings.no_more) return error.TooManyDocuments;
        if (stored.len > std.math.maxInt(u32)) return error.DocumentTooLong;
        // Checked before anything is added, so that a refused document leaves no trace.
        for (column_values, 0..) |value, i| try self.column_writers[i].check(value);
        for (self.column_writers, 0..) |*writer, i| try writer.addUnchecked(if (column_values.len == 0) .none else column_values[i]);
        const doc: u32 = self.docs;
        for (self.vector_builders, 0..) |*vb, i| {
            if (i < vector_values.len) {
                if (vector_values[i]) |vals| try vb.add(doc, vals);
            }
        }
        try self.pending.appendSlice(self.allocator, stored);
        try self.pending_lens.append(self.allocator, @intCast(stored.len));
        self.docs += 1;
        if (self.pending.items.len >= self.store_block) try self.closeBlock();

        var bufs: [2][analysis.max_token_len]u8 = undefined;
        for (self.fields, values) |*field, value| {
            var tokenizer = analysis.Tokenizer.init(value, self.config);
            // Ping-pong two stack buffers to avoid copying every token `buf -> held`.
            var cur: usize = 0;
            var held_len: ?usize = null;
            var position: u32 = 0;
            var flags: u32 = starts_value;
            var prev_end: usize = 0;
            while (tokenizer.next(&bufs[cur])) |token| {
                if (held_len) |len| {
                    const new_value = if (token.start <= prev_end)
                        false
                    else if (token.start == prev_end + 1 and value[prev_end] == ' ')
                        false
                    else
                        std.mem.indexOfScalar(u8, value[prev_end..token.start], '\n') != null;
                    try self.record(field, doc, bufs[1 - cur][0..len], position << 2 | flags | (if (new_value) ends_value else 0));
                    // Far enough on that words of different values are never neighbours.
                    position += if (new_value) 1 + max_pair_distance else 1;
                    flags = if (new_value) starts_value else 0;
                }
                held_len = token.text.len;
                prev_end = token.end;
                cur = 1 - cur;
            }
            if (held_len) |len| try self.record(field, doc, bufs[1 - cur][0..len], position << 2 | flags | ends_value);
            try field.forward.append(self.allocator, end_of_doc);
        }
        return doc;
    }

    fn record(self: *Builder, field: *Field, doc: u32, text: []const u8, position: u32) !void {
        const entry = try field.terms.getOrPut(self.allocator, text);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.arena.allocator().dupe(u8, text);
            entry.value_ptr.* = .{ .id = @intCast(field.texts.items.len) };
            if (entry.value_ptr.id >= ends_word_value) return error.TooManyTerms;
            try field.texts.append(self.allocator, entry.key_ptr.*);
        }
        const term = entry.value_ptr;
        try field.forward.append(self.allocator, term.id | (if (position & ends_value != 0) ends_word_value else 0));
        const on = if (term.docs == 0) doc else doc - term.last_doc;
        if (term.docs == 0 or on != 0) term.docs += 1;
        term.last_doc = doc;
        try term.appendPair(self.allocator, on, position);
    }

    /// Fused decode + split + encode directly from `term.data()` into `entry_parts[0..3]`,
    /// avoiding the intermediate `Lists` copy on every term during segment finish.
    fn writeTermEntry(self: *Builder, term: *const Term, out: *std.ArrayList(u8)) !void {
        for (&self.entry_parts) |*piece| piece.clear();
        const raw = term.data();
        var pos: usize = 0;
        var doc: u32 = 0;
        var has_doc = false;
        var edges: u32 = 2;
        var pos_stack: [64]u32 = undefined;
        var pos_len: usize = 0;
        var pos_heap: std.ArrayList(u32) = .empty;
        defer pos_heap.deinit(self.allocator);

        while (pos < raw.len) {
            const on: u32 = @intCast(takeVarint(raw, &pos));
            const position: u32 = @intCast(takeVarint(raw, &pos));
            if (!has_doc) {
                doc = on;
                has_doc = true;
            } else if (on != 0) {
                const piece = &self.entry_parts[edges];
                const slice = if (pos_heap.items.len > 0) pos_heap.items else pos_stack[0..pos_len];
                try piece.docs.append(self.allocator, doc);
                try piece.counts.append(self.allocator, @intCast(slice.len));
                try piece.positions.appendSlice(self.allocator, slice);
                doc += on;
                edges = 2;
                pos_len = 0;
                pos_heap.clearRetainingCapacity();
            }
            edges = @min(edges, 2 - (position >> 1 & 1) - (position & 1));
            const shifted = position >> 2;
            if (pos_heap.items.len == 0 and pos_len < pos_stack.len) {
                pos_stack[pos_len] = shifted;
                pos_len += 1;
            } else {
                if (pos_heap.items.len == 0) {
                    try pos_heap.ensureTotalCapacity(self.allocator, pos_stack.len * 2);
                    pos_heap.appendSliceAssumeCapacity(&pos_stack);
                }
                try pos_heap.append(self.allocator, shifted);
            }
        }
        if (has_doc) {
            const piece = &self.entry_parts[edges];
            const slice = if (pos_heap.items.len > 0) pos_heap.items else pos_stack[0..pos_len];
            try piece.docs.append(self.allocator, doc);
            try piece.counts.append(self.allocator, @intCast(slice.len));
            try piece.positions.appendSlice(self.allocator, slice);
        }
        try self.flushEntryParts(out);
    }

    fn flushEntryParts(self: *Builder, out: *std.ArrayList(u8)) !void {
        const lists = &self.entry_lists;
        lists.clearRetainingCapacity();
        var lens: [3]usize = undefined;
        for (&self.entry_parts, &lens) |*piece, *len| {
            const before = lists.items.len;
            if (piece.docs.items.len > 0) {
                try postings.encodeWithPositions(self.allocator, piece.docs.items, piece.counts.items, piece.positions.items, lists);
            }
            len.* = lists.items.len - before;
        }
        for (lens) |len| try putVarint(self.allocator, out, len);
        try out.appendSlice(self.allocator, lists.items);
    }

    /// Writes a posting entry: the term's documents split in three by how the term sits in its
    /// value there (a whole value, at one end, in the middle), as the byte length of each of
    /// the three posting lists and then the lists. A length of 0 means no documents.
    fn writeEntry(self: *Builder, term: *const Lists, out: *std.ArrayList(u8)) !void {
        for (&self.entry_parts) |*piece| piece.clear();
        var used: usize = 0;
        for (term.docs.items, term.counts.items) |doc, n| {
            const here = term.positions.items[used..][0..n];
            used += n;
            var edges: u32 = 2;
            for (here) |position| edges = @min(edges, 2 - (position >> 1 & 1) - (position & 1));
            const piece = &self.entry_parts[edges];
            try piece.docs.append(self.allocator, doc);
            try piece.counts.append(self.allocator, n);
            for (here) |position| try piece.positions.append(self.allocator, position >> 2);
        }
        try self.flushEntryParts(out);
    }

    /// Writes the segment and returns its bytes, which the caller owns. The builder can be
    /// thrown away afterwards. Not for a builder made with `initTo`.
    pub fn finish(self: *Builder) ![]u8 {
        std.debug.assert(self.sink == null);
        try self.closeBlock();
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        try out.writer.writeAll(magic);
        try out.writer.writeAll(self.stored.items);
        _ = try self.writeRest(&out.writer);
        return out.toOwnedSlice();
    }

    /// Writes what is left of a segment begun with `initTo`, and returns its size in bytes.
    pub fn finishTo(self: *Builder) !u64 {
        try self.closeBlock();
        return self.writeRest(self.sink.?);
    }

    /// Writes everything that comes after the stored documents.
    fn writeRest(self: *Builder, out: *std.Io.Writer) !u64 {
        var footer: std.ArrayList(u8) = .empty;
        defer footer.deinit(self.allocator);
        var pos: u64 = magic.len + self.stored_len;

        try putInt(self.allocator, &footer, u8, self.config.flags());
        try putBytes(self.allocator, &footer, self.config.separators);
        try putBytes(self.allocator, &footer, self.config.index_symbols);
        try putInt(self.allocator, &footer, u32, self.count());

        try putInt(self.allocator, &footer, u64, magic.len);
        try putInt(self.allocator, &footer, u64, self.stored_len);

        try putInt(self.allocator, &footer, u64, pos);
        try putInt(self.allocator, &footer, u32, @intCast(self.block_firsts.items.len));
        for (self.block_firsts.items) |first| try out.writeInt(u32, first, .little);
        for (self.block_starts.items) |start| try out.writeInt(u64, start, .little);
        try out.writeInt(u64, self.stored_len, .little);
        pos += self.block_firsts.items.len * 4 + (self.block_starts.items.len + 1) * 8;

        try putInt(self.allocator, &footer, u32, @intCast(self.fields.len));
        const TermRef = struct {
            text: []const u8,
            term: *Term,
            fn lt(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.text, b.text);
            }
        };
        var term_refs: std.ArrayList(TermRef) = .empty;
        defer term_refs.deinit(self.allocator);
        var terms: std.ArrayList([]const u8) = .empty;
        defer terms.deinit(self.allocator);
        var term_ptrs: std.ArrayList(*Term) = .empty;
        defer term_ptrs.deinit(self.allocator);
        var term_offsets: std.ArrayList(u64) = .empty;
        defer term_offsets.deinit(self.allocator);
        // One field's posting lists at a time are held in memory.
        var area: std.ArrayList(u8) = .empty;
        defer area.deinit(self.allocator);
        var forward: std.ArrayList(u8) = .empty;
        defer forward.deinit(self.allocator);
        for (self.fields) |*field| {
            term_refs.clearRetainingCapacity();
            terms.clearRetainingCapacity();
            term_ptrs.clearRetainingCapacity();
            term_offsets.clearRetainingCapacity();
            area.clearRetainingCapacity();
            try term_refs.ensureTotalCapacity(self.allocator, field.terms.count());
            var it = field.terms.iterator();
            while (it.next()) |kv| term_refs.appendAssumeCapacity(.{ .text = kv.key_ptr.*, .term = kv.value_ptr });
            std.sort.pdq(TermRef, term_refs.items, {}, TermRef.lt);
            try terms.ensureTotalCapacity(self.allocator, term_refs.items.len);
            try term_ptrs.ensureTotalCapacity(self.allocator, term_refs.items.len);
            try term_offsets.ensureTotalCapacity(self.allocator, term_refs.items.len);
            for (term_refs.items) |ref| {
                terms.appendAssumeCapacity(ref.text);
                term_ptrs.appendAssumeCapacity(ref.term);
            }

            const dict_cells = std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(@as(usize, self.docs) * 4, 64, 1 << 16));
            var dictionary = try fst.Builder.init(self.allocator, .{ .registry_cells = dict_cells });
            defer dictionary.deinit();
            for (terms.items, term_ptrs.items) |text, term_ptr| {
                term_offsets.appendAssumeCapacity(area.items.len);
                try dictionary.insert(text, area.items.len);
                try self.writeTermEntry(term_ptr, &area);
            }
            const prefixes_bytes = try self.writePrefixes(terms.items, term_ptrs.items, term_offsets.items, 0, &area);
            defer self.allocator.free(prefixes_bytes);
            const pairs_bytes = try self.writePairs(field, terms.items, term_ptrs.items, 0, &area);
            defer self.allocator.free(pairs_bytes);
            const dictionary_bytes = try dictionary.finish();
            defer self.allocator.free(dictionary_bytes);
            forward.clearRetainingCapacity();
            try self.writeForward(field, &forward);

            try putBytes(self.allocator, &footer, field.name);
            for ([_][]const u8{ area.items, dictionary_bytes, prefixes_bytes, pairs_bytes, forward.items }) |bytes| {
                try putInt(self.allocator, &footer, u64, pos);
                try putInt(self.allocator, &footer, u64, bytes.len);
                try out.writeAll(bytes);
                pos += bytes.len;
            }
        }

        try putInt(self.allocator, &footer, u32, @intCast(self.column_writers.len));
        for (self.column_writers, self.column_names) |*writer, name| {
            area.clearRetainingCapacity();
            if (self.bucket_docs > 0) writer.bucket_docs = self.bucket_docs;
            if (self.bucket_fan > 0) writer.bucket_fan = self.bucket_fan;
            try writer.finish(&area);
            try putBytes(self.allocator, &footer, name);
            try putInt(self.allocator, &footer, u64, pos);
            try putInt(self.allocator, &footer, u64, area.items.len);
            try out.writeAll(area.items);
            pos += area.items.len;
        }

        if (self.vector_builders.len > 0) {
            try putInt(self.allocator, &footer, u32, @intCast(self.vector_builders.len));
            for (self.vector_builders, self.vector_names) |*vb, name| {
                const len = try vb.finishLen();
                try putBytes(self.allocator, &footer, name);
                try putInt(self.allocator, &footer, u64, pos);
                try putInt(self.allocator, &footer, u64, len);
                try vb.finishTo(out);
                pos += len;
            }
        }

        try out.writeAll(footer.items);
        try out.writeInt(u32, @intCast(footer.items.len), .little);
        try out.writeAll(magic);
        return pos + footer.items.len + 4 + magic.len;
    }

    const PrefixGroup = struct {
        key: []const u8,
        /// The sorted terms `[first, end)` are the ones that start with `key`.
        first: usize,
        end: usize,

        fn lessThan(_: void, a: PrefixGroup, b: PrefixGroup) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    };

    /// Writes one merged posting entry for every one- and two-character start of the field's
    /// terms, and returns the dictionary from those starts to their entries.
    fn writePrefixes(
        self: *Builder,
        terms: []const []const u8,
        term_ptrs: []const *Term,
        term_offsets: []const u64,
        postings_start: usize,
        out: *std.ArrayList(u8),
    ) ![]u8 {
        var groups: std.ArrayList(PrefixGroup) = .empty;
        defer groups.deinit(self.allocator);
        for ([_]usize{ 1, 2 }) |chars| {
            var i: usize = 0;
            while (i < terms.len) {
                const key = firstChars(terms[i], chars) orelse {
                    i += 1;
                    continue;
                };
                var end = i + 1;
                while (end < terms.len and std.mem.startsWith(u8, terms[end], key)) end += 1;
                try groups.append(self.allocator, .{ .key = key, .first = i, .end = end });
                i = end;
            }
        }
        std.sort.pdq(PrefixGroup, groups.items, {}, PrefixGroup.lessThan);

        const pref_cells = std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(groups.items.len * 2, 64, 1 << 14));
        var dictionary = try fst.Builder.init(self.allocator, .{ .registry_cells = pref_cells });
        defer dictionary.deinit();
        // A (document, position) pair packed so that sorting the numbers sorts the pairs.
        var pairs: std.ArrayList(u64) = .empty;
        defer pairs.deinit(self.allocator);
        var radix_tmp: std.ArrayList(u64) = .empty;
        defer radix_tmp.deinit(self.allocator);
        for (groups.items) |group| {
            if (group.end - group.first == 1) {
                // One term under this start: its own list is the merged list.
                try dictionary.insert(group.key, term_offsets[group.first]);
                continue;
            }
            pairs.clearRetainingCapacity();
            for (term_ptrs[group.first..group.end]) |term_ptr| {
                const raw = term_ptr.data();
                var pos: usize = 0;
                var doc: u32 = 0;
                var first_doc = true;
                while (pos < raw.len) {
                    const on: u32 = @intCast(takeVarint(raw, &pos));
                    const position: u32 = @intCast(takeVarint(raw, &pos));
                    if (first_doc) {
                        doc = on;
                        first_doc = false;
                    } else if (on != 0) {
                        doc += on;
                    }
                    try pairs.append(self.allocator, @as(u64, doc) << 32 | position);
                }
            }
            if (pairs.items.len >= 256) {
                // Stable 8-bit LSD radix sort on u64 (doc<<32 | position), skipping invariant byte passes.
                try radix_tmp.resize(self.allocator, pairs.items.len);
                var src: []u64 = pairs.items;
                var dst: []u64 = radix_tmp.items;
                var counts: [8][256]u32 = @splat(@splat(0));
                for (src) |v| {
                    inline for (0..8) |b| counts[b][@as(u8, @truncate(v >> @intCast(b * 8)))] += 1;
                }
                inline for (0..8) |b| {
                    const fb: u8 = @truncate(src[0] >> @intCast(b * 8));
                    if (counts[b][fb] != src.len) {
                        var sum: u32 = 0;
                        for (&counts[b]) |*c| {
                            const tmp = c.*;
                            c.* = sum;
                            sum += tmp;
                        }
                        for (src) |v| {
                            const bk: u8 = @truncate(v >> @intCast(b * 8));
                            dst[counts[b][bk]] = v;
                            counts[b][bk] += 1;
                        }
                        std.mem.swap([]u64, &src, &dst);
                    }
                }
                if (src.ptr != pairs.items.ptr) @memcpy(pairs.items, src);
            } else {
                std.sort.pdq(u64, pairs.items, {}, std.sort.asc(u64));
            }

            // Stream sorted pairs directly into `entry_parts[0..3]` without intermediate `merged: Lists`.
            for (&self.entry_parts) |*piece| piece.clear();
            var pi: usize = 0;
            while (pi < pairs.items.len) {
                const doc: u32 = @intCast(pairs.items[pi] >> 32);
                var pj = pi + 1;
                var edges: u32 = 2 - (@as(u32, @truncate(pairs.items[pi])) >> 1 & 1) - (@as(u32, @truncate(pairs.items[pi])) & 1);
                while (pj < pairs.items.len and @as(u32, @intCast(pairs.items[pj] >> 32)) == doc) : (pj += 1) {
                    const p: u32 = @truncate(pairs.items[pj]);
                    edges = @min(edges, 2 - (p >> 1 & 1) - (p & 1));
                }
                const piece = &self.entry_parts[edges];
                try piece.docs.append(self.allocator, doc);
                try piece.counts.append(self.allocator, @intCast(pj - pi));
                try piece.positions.ensureUnusedCapacity(self.allocator, pj - pi);
                for (pairs.items[pi..pj]) |pair| {
                    piece.positions.appendAssumeCapacity(@as(u32, @truncate(pair)) >> 2);
                }
                pi = pj;
            }
            try dictionary.insert(group.key, out.items.len - postings_start);
            try self.flushEntryParts(out);
        }
        return dictionary.finish();
    }

    /// A document where a common term and a word with some start are near each other.
    const Near = struct {
        term: u32,
        /// The start of the other word, as bytes in a number.
        start: u64,
        distance: u8,
        doc: u32,

        fn lessThan(_: void, a: Near, b: Near) bool {
            if (a.term != b.term) return a.term < b.term;
            if (a.start != b.start) return a.start < b.start;
            if (a.distance != b.distance) return a.distance < b.distance;
            return a.doc < b.doc;
        }
    };

    const PairKey = struct {
        key: []const u8,
        offset: u64,

        fn lessThan(_: void, a: PairKey, b: PairKey) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    };

    /// About how many starts of other words are near a term in a document that has it.
    const near_each = 4;

    /// Writes the neighbour lists of the field's common terms, and returns the dictionary to
    /// them. A key is the term, a zero byte, the start of the other word and the distance; its
    /// value points at a length and a posting list of documents. The term and a zero byte alone
    /// is also a key, to say that the term has lists at all.
    fn writePairs(self: *Builder, field: *Field, sorted: []const []const u8, sorted_ptrs: []const *Term, postings_start: usize, out: *std.ArrayList(u8)) ![]u8 {
        // Where each term comes among the sorted ones: lists are written in that order, which
        // is one that a merge of segments can keep to.
        const rank = try self.allocator.alloc(u32, field.texts.items.len);
        defer self.allocator.free(rank);
        const common = try self.allocator.alloc(bool, field.texts.items.len);
        defer self.allocator.free(common);
        var any = false;
        for (sorted_ptrs, 0..) |term_ptr, place| {
            rank[term_ptr.id] = @intCast(place);
            const is_common = term_ptr.docs >= self.pair_min_docs;
            common[term_ptr.id] = is_common;
            any = any or is_common;
        }
        if (!any) {
            var empty_dict = try fst.Builder.init(self.allocator, .{ .registry_cells = 16 });
            defer empty_dict.deinit();
            return empty_dict.finish();
        }
        var dictionary = try fst.Builder.init(self.allocator, .{ .registry_cells = 1 << 14 });
        defer dictionary.deinit();

        var near: std.ArrayList(Near) = .empty;
        defer near.deinit(self.allocator);
        // The words of the document being read, and what is near its common terms.
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(self.allocator);
        var places: std.ArrayList(u32) = .empty;
        defer places.deinit(self.allocator);
        var here: std.ArrayList(Near) = .empty;
        defer here.deinit(self.allocator);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var keys: std.ArrayList(PairKey) = .empty;
        for (common, field.texts.items) |is_common, text| {
            if (!is_common) continue;
            try keys.append(arena.allocator(), .{ .key = try std.mem.concat(arena.allocator(), u8, &.{ text, "\x00" }), .offset = 0 });
        }
        var docs: std.ArrayList(u32) = .empty;
        defer docs.deinit(self.allocator);
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(self.allocator);
        // Lists are written by term, so finding them a few terms at a time changes nothing
        // but how much is held at once.
        var from: usize = 0;
        while (from < sorted_ptrs.len) {
            var to = from;
            var expected: usize = 0;
            while (to < sorted_ptrs.len) : (to += 1) {
                if (sorted_ptrs[to].docs < self.pair_min_docs) continue;
                const more = @as(usize, sorted_ptrs[to].docs) * near_each * @sizeOf(Near);
                if (expected > 0 and expected + more > self.pair_memory) break;
                expected += more;
            }
            defer from = to;
            if (expected == 0) continue;
            near.clearRetainingCapacity();
            var doc: u32 = 0;
            var position: u32 = 0;
            for (field.forward.items) |entry| {
                if (entry != end_of_doc) {
                    try ids.append(self.allocator, entry & ~ends_word_value);
                    try places.append(self.allocator, position);
                    position += if (entry & ends_word_value != 0) 1 + max_pair_distance else 1;
                    continue;
                }
                here.clearRetainingCapacity();
                for (ids.items, places.items, 0..) |id, a, at| {
                    if (!common[id] or rank[id] < from or rank[id] >= to) continue;
                    // Only words a few places either side can be near enough.
                    const first = at -| max_pair_distance;
                    const last = @min(ids.items.len, at + max_pair_distance);
                    for (ids.items[first..last], places.items[first..last]) |other, b| {
                        if (a == b) continue;
                        const distance = if (b > a) b - a else a - b + 1;
                        if (distance >= max_pair_distance) continue;
                        for ([_]usize{ 1, 2 }) |chars| {
                            const start = firstChars(field.texts.items[other], chars) orelse continue;
                            var packed_start: [8]u8 = @splat(0);
                            @memcpy(packed_start[0..start.len], start);
                            try here.append(self.allocator, .{
                                .term = rank[id],
                                .start = std.mem.readInt(u64, &packed_start, .big),
                                .distance = @intCast(distance),
                                .doc = doc,
                            });
                        }
                    }
                }
                // Of a term and a start that are near more than once, the nearest counts.
                std.sort.pdq(Near, here.items, {}, Near.lessThan);
                for (here.items, 0..) |one, i| {
                    if (i > 0 and here.items[i - 1].term == one.term and here.items[i - 1].start == one.start) continue;
                    try near.append(self.allocator, one);
                }
                ids.clearRetainingCapacity();
                places.clearRetainingCapacity();
                position = 0;
                doc += 1;
            }
            std.sort.pdq(Near, near.items, {}, Near.lessThan);

            var first: usize = 0;
            while (first < near.items.len) {
                const head = near.items[first];
                var end = first;
                docs.clearRetainingCapacity();
                while (end < near.items.len and near.items[end].term == head.term and near.items[end].start == head.start and near.items[end].distance == head.distance) : (end += 1) {
                    try docs.append(self.allocator, near.items[end].doc);
                }
                var packed_start: [8]u8 = undefined;
                std.mem.writeInt(u64, &packed_start, head.start, .big);
                const start = std.mem.sliceTo(&packed_start, 0);
                try keys.append(arena.allocator(), .{
                    .key = try std.mem.concat(arena.allocator(), u8, &.{ sorted[head.term], "\x00", start, &.{head.distance} }),
                    .offset = out.items.len - postings_start,
                });
                list.clearRetainingCapacity();
                try postings.encode(self.allocator, docs.items, &list);
                try putVarint(self.allocator, out, list.items.len);
                try out.appendSlice(self.allocator, list.items);
                first = end;
            }
        }
        std.sort.pdq(PairKey, keys.items, {}, PairKey.lessThan);
        for (keys.items) |key| try dictionary.insert(key.key, key.offset);
        return dictionary.finish();
    }

    /// Writes the starts of every document's words in a field: see `Forward`.
    fn writeForward(self: *Builder, field: *Field, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        // Precompute the 1..9 byte Forward word header+prefix once per unique term id
        // instead of re-parsing UTF-8 on every word occurrence.
        const EncodedWord = struct {
            head: u8,
            len: u8,
            bytes: [8]u8,
        };
        const pre = try allocator.alloc(EncodedWord, field.texts.items.len);
        defer allocator.free(pre);
        for (field.texts.items, pre) |text, *slot| {
            const both = firstChars(text, 2);
            const kept = both orelse firstChars(text, 1) orelse "";
            slot.head = @as(u8, @intCast(kept.len)) | (if (both != null) Forward.two else 0);
            slot.len = @intCast(kept.len);
            @memcpy(slot.bytes[0..kept.len], kept);
        }

        var table: std.ArrayList(u64) = .empty;
        defer table.deinit(allocator);
        var words: std.ArrayList(u8) = .empty;
        defer words.deinit(allocator);
        var doc: u32 = 0;
        for (field.forward.items) |entry| {
            if (entry != end_of_doc) {
                const ew = pre[entry & ~ends_word_value];
                try words.ensureUnusedCapacity(allocator, 1 + ew.len);
                words.appendAssumeCapacity(ew.head | (if (entry & ends_word_value != 0) Forward.ends else 0));
                words.appendSliceAssumeCapacity(ew.bytes[0..ew.len]);
                continue;
            }
            if (doc % Forward.block == 0) try table.append(allocator, out.items.len);
            try putVarint(allocator, out, words.items.len);
            try out.appendSlice(allocator, words.items);
            words.clearRetainingCapacity();
            doc += 1;
        }
        for (table.items) |start| try putInt(allocator, out, u64, start);
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

/// The starts of each document's words in a field. A document's record is its length in bytes
/// and then its words in order: a byte that says how many bytes of the word's start follow
/// (the low four bits), whether those are its first two characters or, the word being one
/// character long, its only one (`two`), and whether the word ends its value; then the bytes.
/// After the records comes where every `block`th document's record starts.
pub const Forward = struct {
    pub const block = 32;
    const two: u8 = 0x10;
    const ends: u8 = 0x20;

    pub const Start = struct {
        /// Where the word is in the field, as posting lists count it.
        place: u32,
        bytes: [8]u8 = @splat(0),
        len: u8,
        two: bool,

        /// The first `chars` characters, for one or two; null when the word has fewer.
        pub fn start(self: *const Start, chars: usize) ?[]const u8 {
            if (chars == 2) return if (self.two) self.bytes[0..self.len] else null;
            return firstChars(self.bytes[0..self.len], 1);
        }
    };

    pub fn putWord(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8, ends_value: bool) !void {
        const both = firstChars(text, 2);
        const kept = both orelse firstChars(text, 1) orelse "";
        std.debug.assert(kept.len <= 8);
        try out.append(allocator, @as(u8, @intCast(kept.len)) | (if (both != null) two else 0) | (if (ends_value) ends else 0));
        try out.appendSlice(allocator, kept);
    }

    /// How many bytes the table at the end takes.
    pub fn tableLen(docs: u32) u64 {
        return (@as(u64, docs) + block - 1) / block * 8;
    }

    /// The record of `doc`, without its length.
    pub fn record(whole: []const u8, docs: u32, doc: u32) Error![]const u8 {
        const table_len: usize = @intCast(tableLen(docs));
        if (doc >= docs or whole.len < table_len) return error.InvalidSegment;
        const records = whole[0 .. whole.len - table_len];
        var pos: usize = @intCast(std.mem.readInt(u64, whole[records.len + (doc / block) * 8 ..][0..8], .little));
        var skip = doc % block;
        while (true) : (skip -= 1) {
            if (pos > records.len) return error.InvalidSegment;
            const len = try takeVarintChecked(records, &pos);
            if (len > records.len - pos) return error.InvalidSegment;
            if (skip == 0) return records[pos..][0..@intCast(len)];
            pos += @intCast(len);
        }
    }

    /// Appends the words of a record to `words`.
    pub fn read(allocator: Allocator, bytes: []const u8, words: *std.ArrayList(Start)) !void {
        var pos: usize = 0;
        var place: u32 = 0;
        while (pos < bytes.len) {
            const head = bytes[pos];
            const len = head & 15;
            if (len > 8 or len > bytes.len - pos - 1) return error.InvalidSegment;
            var word = Start{ .place = place, .len = len, .two = head & two != 0 };
            @memcpy(word.bytes[0..len], bytes[pos + 1 ..][0..len]);
            try words.append(allocator, word);
            pos += 1 + @as(usize, len);
            place += if (head & ends != 0) 1 + max_pair_distance else 1;
        }
    }
};

/// The posting list that a neighbour key points at.
pub fn pairList(area: []const u8, offset: u64) []const u8 {
    var pos: usize = @intCast(offset);
    const len: usize = @intCast(takeVarint(area, &pos));
    return area[pos..][0..len];
}

/// A varint from bytes that are not trusted to hold one.
pub fn takeVarintChecked(bytes: []const u8, pos: *usize) Error!u64 {
    var value: u64 = 0;
    var shift: u32 = 0;
    while (shift < 64) : (shift += 7) {
        if (pos.* >= bytes.len) return error.InvalidSegment;
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7F) << @intCast(shift);
        if (byte & 0x80 == 0) return value;
    }
    return error.InvalidSegment;
}

pub fn takeVarint(bytes: []const u8, pos: *usize) u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (true) : (shift += 7) {
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7F) << shift;
        if (byte & 0x80 == 0) return value;
    }
}

/// The first `chars` characters of `text`, or null when it has fewer.
pub fn firstChars(text: []const u8, chars: usize) ?[]const u8 {
    var len: usize = 0;
    for (0..chars) |_| {
        if (len >= text.len) return null;
        len += std.unicode.utf8ByteSequenceLength(text[len]) catch return null;
    }
    return if (len <= text.len) text[0..len] else null;
}

fn charCount(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

pub fn putVarint(allocator: Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try out.append(allocator, @as(u8, @truncate(rest)) | 0x80);
    try out.append(allocator, @truncate(rest));
}

/// The three posting lists of the entry at `offset`: null where there are no documents.
pub fn entryLists(area: []const u8, offset: u64) [3]?[]const u8 {
    var pos: usize = @intCast(offset);
    var lens: [3]usize = undefined;
    for (&lens) |*len| {
        var value: usize = 0;
        var shift: u6 = 0;
        while (true) : (shift += 7) {
            const byte = area[pos];
            pos += 1;
            value |= @as(usize, byte & 0x7F) << shift;
            if (byte & 0x80 == 0) break;
        }
        len.* = value;
    }
    var lists: [3]?[]const u8 = undefined;
    for (&lists, lens) |*list, len| {
        list.* = if (len == 0) null else area[pos..][0..len];
        pos += len;
    }
    return lists;
}

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    const bytes = try out.addManyAsSlice(allocator, @sizeOf(T));
    std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
}

fn putBytes(allocator: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try putInt(allocator, out, u16, @intCast(bytes.len));
    try out.appendSlice(allocator, bytes);
}

/// Reads the footer field by field, failing instead of reading past its end.
const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn int(self: *Cursor, comptime T: type) Error!T {
        if (self.data.len - self.pos < @sizeOf(T)) return error.InvalidSegment;
        const value = std.mem.readInt(T, self.data[self.pos..][0..@sizeOf(T)], .little);
        self.pos += @sizeOf(T);
        return value;
    }

    fn bytes(self: *Cursor) Error![]const u8 {
        const len = try self.int(u16);
        if (self.data.len - self.pos < len) return error.InvalidSegment;
        defer self.pos += len;
        return self.data[self.pos..][0..len];
    }
};

/// The part `[start, start + len)` of `data`, or an error when it does not fit.
fn part(data: []const u8, start: u64, len: u64) Error![]const u8 {
    if (start > data.len or len > data.len - start) return error.InvalidSegment;
    return data[@intCast(start)..][0..@intCast(len)];
}

/// Tells a search that it is out of time. The loops that read lists ask it as they go; once it
/// has said so, every list is at its end, and what was found until then is what is returned.
pub const Stop = struct {
    context: *const anyopaque,
    expired: *const fn (context: *const anyopaque) bool,
    asked: u32 = 0,
    hit: bool = false,

    /// How many documents are looked at between two looks at the clock.
    const every = 256;

    pub fn now(self: *Stop) bool {
        if (self.hit) return true;
        self.asked +%= 1;
        if (self.asked % every != 0) return false;
        return self.look();
    }

    pub fn look(self: *Stop) bool {
        if (!self.hit) self.hit = self.expired(self.context);
        return self.hit;
    }
};

/// Which words mean the same as a word of the query. The words are as the analyzer leaves
/// them, and what `of` returns lives as long as the search.
pub const Synonyms = struct {
    context: *const anyopaque,
    of: *const fn (context: *const anyopaque, word: []const u8) []const []const u8,
};

pub const Infix = enum {
    off,
    always,
    fallback,
};

pub fn hasInfix(options: SearchOptions, mode: Infix) bool {
    if (options.infix_modes.len > 0) {
        for (options.infix_modes) |m| if (m == mode) return true;
        return false;
    }
    return options.infix == mode;
}

pub fn promoteInfixFallback(arena: Allocator, options: SearchOptions) !SearchOptions {
    var out = options;
    if (out.infix == .fallback) out.infix = .always;
    if (out.infix_modes.len > 0) {
        const modes = try arena.alloc(Infix, out.infix_modes.len);
        for (out.infix_modes, modes) |m, *slot| slot.* = if (m == .fallback) .always else m;
        out.infix_modes = modes;
    }
    return out;
}

pub const SearchOptions = struct {
    /// Fields to search, most important first. Empty means every indexed field, in the order
    /// the segment was built with.
    fields: []const []const u8 = &.{},
    /// Treat the last word of the query as the start of a word, as someone still typing it.
    prefix: bool = true,
    /// Substring (infix) matching mode applied to searched fields when `infix_modes` is empty.
    infix: Infix = .off,
    /// Optional per-field infix modes parallel to `fields` (overrides `infix` when non-empty).
    infix_modes: []const Infix = &.{},
    /// When nothing has every word, whether any one of them may be left out. Else words are
    /// left out from the end only.
    drop_any: bool = true,
    /// For each of `fields`, the most typos a word may have there. A field past the end has
    /// `typos`, which is never gone beyond.
    field_typos: []const u8 = &.{},
    /// For each of `fields`, whether the last word may be the start of a word there. A field
    /// past the end goes by `prefix`.
    field_prefix: []const bool = &.{},
    limit: usize = 10,
    /// Most typos allowed in one word: 0, 1 or 2.
    typos: u8 = 2,
    /// A word needs at least this many characters to be allowed one typo, or two.
    min_len_one_typo: u8 = 4,
    min_len_two_typos: u8 = 7,
    /// Typos are looked for only when the query has fewer matches than this without them,
    /// however few are asked for: every page is of the same list. 1 means: only when nothing
    /// matches as typed.
    typos_below: usize = 1,
    /// When no document matches every word, try again without the last word, and so on.
    drop_words: bool = true,
    /// When too few documents match as typed, also try the query with a space taken out
    /// between two words, or put into one.
    split_join: bool = true,
    /// Which part of a score matters most, then next, and so on. Every rule must be in it
    /// once. Dropped words always come before all of them.
    rules: [5]Rule = default_rules,
    /// When set, the search goes as if only the documents it passes were in the index.
    allow: ?Allow = null,
    /// When set, the search ends early once this says so: see `Stop`.
    stop: ?*Stop = null,
    /// Words that count as another word.
    synonyms: ?Synonyms = null,
    /// When set, one step of the search is done and no other: see `Stage`.
    stage: ?Stage = null,
    /// Which of two documents that match equally well comes first. Without it, the one
    /// that was added first (or last when `newest_first` is true).
    tie: ?Tie = null,
    /// With `tie`, and `Tie.order` in it: how many of `rules` come before it. The others come
    /// after it, among documents it says are equal. Not with `bm25`.
    first_rules: ?u8 = null,
    /// When true and `tie == null`, break equal-score ties by newest (highest) doc ID first.
    newest_first: bool = false,
    /// Optional known count of matching documents as typed (populated by `query.run` after
    /// `countMatching`), allowing `twoWords()` to skip its redundant `probe_steps` pass.
    known_matches: usize = 0,
    /// Optional cross-segment score-key ceiling (for relevance-only multi-segment queries where
    /// earlier segments already hold `limit` hits): no doc with `score.keyBy(rules) >= max_score_key`
    /// can enter the page.
    max_score_key: u64 = std.math.maxInt(u64),
    /// When true, break equal-rule relevance ties using BM25 TF×IDF scoring and drop the most
    /// common (lowest-IDF) words first when falling back on multi-word queries.
    bm25: bool = false,
    /// When true (default), quoted spans (`"..."`) enforce adjacent ordered phrase matching.
    /// Set to false for internal filter `HAS`/`IS` lookups where quotes are literal punctuation.
    parse_phrases: bool = true,
    /// When true (default), parse `"phrase"~N` slop, `field:term` scoping, `-negation`, and `*`/`?` wildcards.
    parse_syntax: bool = true,
    /// Optional per-field numeric weights (indexed parallel to searched fields) for BM25F scoring.
    field_weights: []const f32 = &.{},
    /// Optional collection-wide document count and per-word document frequencies for consistent
    /// cross-segment BM25 IDF scoring.
    corpus_docs: u64 = 0,
    corpus_dfs: []const u64 = &.{},
    tuning: Tuning = .{},
};

/// Per-word scoring diagnostics returned by `Segment.explain` / `Collection.explain`.
pub const WordExplain = struct {
    word: []const u8,
    field: []const u8,
    df: u64,
    idf: f32,
    tf: usize,
    typos: u8,
    exact: bool,
    bm25: f64,
};

/// Structured relevance explanation for a single document matching a query.
pub const DocExplain = struct {
    doc: u32,
    score: Score,
    score_key: u64,
    bm25_total: f64,
    words: []const WordExplain,
};

/// The most a query may have of what is between its ` OR `s. Each is a search of its own.
pub const max_alternatives = 64;

/// Splits a query string on top-level uppercase ` OR ` operators outside quotes.
/// Returns a 1-element slice `{text}` when no top-level ` OR ` is present.
pub fn splitOrClauses(arena: Allocator, text: []const u8) ![]const []const u8 {
    if (std.mem.indexOf(u8, text, " OR ") == null and std.mem.indexOf(u8, text, "\tOR ") == null) {
        return try arena.dupe([]const u8, &.{text});
    }
    var clauses: std.ArrayList([]const u8) = .empty;
    var in_quotes = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '"') {
            in_quotes = !in_quotes;
            i += 1;
            continue;
        }
        if (!in_quotes and i + 4 <= text.len and
            std.ascii.isWhitespace(text[i]) and
            text[i + 1] == 'O' and text[i + 2] == 'R' and
            std.ascii.isWhitespace(text[i + 3]))
        {
            const clause = std.mem.trim(u8, text[start..i], " \t\r\n");
            if (clause.len > 0) try clauses.append(arena, clause);
            if (clauses.items.len >= max_alternatives) return error.TooComplex;
            i += 4;
            start = i;
            continue;
        }
        i += 1;
    }
    const tail = std.mem.trim(u8, text[start..], " \t\r\n");
    if (tail.len > 0) try clauses.append(arena, tail);
    if (clauses.items.len == 0) return try arena.dupe([]const u8, &.{text});
    return clauses.items;
}

/// How the words of a query are looked for.
pub const Way = enum {
    /// As they were typed.
    as_typed,
    /// Also with typos, and with a space taken out or put in.
    every_way,
};

/// One step of a search. A search over one segment decides for itself how far to go: whether
/// enough match as typed, and which words to leave out when nothing has them all. Over several
/// segments that has to be decided for all of them together, by whoever asks each for a step.
pub const Stage = struct {
    part: union(enum) {
        /// Every word.
        all,
        /// All but one word, for each word in turn.
        one_out,
        /// All but this word.
        without: usize,
        /// This many words from the start.
        first: usize,
        /// Explicit sorted indices into the prepared query words (used by multi-segment BM25 IDF drop).
        subset: []const usize,
    },
    /// With `one_out`, the way for each word left out; otherwise one way.
    ways: []const Way,
};

/// What a query is made of: for whoever chooses its stages.
pub const Outline = struct {
    /// For each word, whether it is long enough to be looked for with typos.
    typos: []const bool,
    /// True when the query contains at least one multi-word quoted phrase (`"..."`).
    has_phrases: bool = false,
};

/// Says which documents a search may return.
/// An order among documents that match equally well: for a caller that sorts by relevance
/// and then by something of its own, so that the best `limit` are the right ones.
pub const Tie = struct {
    context: *const anyopaque,
    /// Whether `a` comes before `b`. A strict order: one of two different documents is first.
    before: *const fn (context: *const anyopaque, a: u32, b: u32) bool,
    /// Optional single-value sort key (smaller comes first; ties broken by smaller doc id).
    /// When provided, `takeByClass` evaluates it once per candidate instead of O(log N) times.
    key: ?*const fn (context: *const anyopaque, doc: u32) u128 = null,
    /// Optional direct single-column sort descriptor for zero-indirection top-K tie-breaking.
    column: ?*const columns.Column = null,
    descending: bool = false,
    /// With `SearchOptions.first_rules`: as `before`, but two documents may be equal.
    order: ?*const fn (context: *const anyopaque, a: u32, b: u32) std.math.Order = null,

    fn first(tie: ?Tie, a: u32, b: u32) bool {
        return if (tie) |it| it.before(it.context, a, b) else a < b;
    }
};

pub const FastFilter = union(enum) {
    /// Single-value keyword equality (`!col.several`, `width` 1 or 2): matches when stored == `code` (`number + 1`).
    kw_eq: struct { col: *const columns.Column, code: u32 },
    /// Single-value keyword negation (`!col.several`, `width` 1 or 2): matches when stored != `code` (`number + 1`).
    kw_ne: struct { col: *const columns.Column, code: u32 },
    /// Dense integer range (`col.present.len == 0`, `width` 1/2/4/8): matches when `(stored -% low_off) <= span`.
    int_range: struct { col: *const columns.Column, low_off: u64, span: u64 },
    /// Any integer but one, in the same columns: matches when `stored != off`.
    int_ne: struct { col: *const columns.Column, off: u64 },

    /// What a column of whole numbers holds for `doc`: its value less the column's least.
    inline fn stored(col: *const columns.Column, doc: u32) u64 {
        const off = @as(usize, doc) * col.width;
        return switch (col.width) {
            1 => col.values[off],
            2 => std.mem.readInt(u16, col.values[off..][0..2], .little),
            4 => std.mem.readInt(u32, col.values[off..][0..4], .little),
            8 => std.mem.readInt(u64, col.values[off..][0..8], .little),
            else => unreachable,
        };
    }

    /// Those of `docs` that pass, in `out`. Each is written and only counted when it passes:
    /// with no branch to guess, a filter that half pass costs no more than one that all do.
    pub fn keep(self: FastFilter, docs: []const u32, out: []u32) []const u32 {
        return switch (self) {
            .kw_eq => |it| switch (it.col.width) {
                1 => keepAt(u8, it.col, docs, out, .equal, it.code, 0),
                2 => keepAt(u16, it.col, docs, out, .equal, it.code, 0),
                else => unreachable,
            },
            .kw_ne => |it| switch (it.col.width) {
                1 => keepAt(u8, it.col, docs, out, .other, it.code, 0),
                2 => keepAt(u16, it.col, docs, out, .other, it.code, 0),
                else => unreachable,
            },
            inline .int_range, .int_ne => |it, tag| {
                const how: Keep = if (tag == .int_range) .within else .other;
                const from = if (tag == .int_range) it.low_off else it.off;
                const span = if (tag == .int_range) it.span else 0;
                return switch (it.col.width) {
                    1 => keepAt(u8, it.col, docs, out, how, from, span),
                    2 => keepAt(u16, it.col, docs, out, how, from, span),
                    4 => keepAt(u32, it.col, docs, out, how, from, span),
                    8 => keepAt(u64, it.col, docs, out, how, from, span),
                    else => unreachable,
                };
            },
        };
    }

    const Keep = enum { equal, other, within };

    inline fn keepAt(comptime T: type, col: *const columns.Column, docs: []const u32, out: []u32, comptime how: Keep, from: u64, span: u64) []const u32 {
        const values = col.values;
        const kept = out[0..docs.len];
        var n: usize = 0;
        for (docs) |doc| {
            const value: u64 = std.mem.readInt(T, values[@as(usize, doc) * @sizeOf(T) ..][0..@sizeOf(T)], .little);
            kept[n] = doc;
            n += @intFromBool(switch (how) {
                .equal => value == from,
                .other => value != from,
                .within => value -% from <= span,
            });
        }
        return kept[0..n];
    }

    pub inline fn passes(self: FastFilter, doc: u32) bool {
        return switch (self) {
            .kw_eq => |it| switch (it.col.width) {
                1 => it.col.values[doc] == it.code,
                2 => std.mem.readInt(u16, it.col.values[@as(usize, doc) * 2 ..][0..2], .little) == it.code,
                else => unreachable,
            },
            .kw_ne => |it| switch (it.col.width) {
                1 => it.col.values[doc] != it.code,
                2 => std.mem.readInt(u16, it.col.values[@as(usize, doc) * 2 ..][0..2], .little) != it.code,
                else => unreachable,
            },
            .int_range => |it| (stored(it.col, doc) -% it.low_off) <= it.span,
            .int_ne => |it| stored(it.col, doc) != it.off,
        };
    }
};

pub const Allow = struct {
    context: *const anyopaque,
    passes: *const fn (context: *const anyopaque, doc: u32) bool,
    /// Optional, and only ever a way to be quicker: groups of posting lists such that every
    /// document that passes is in at least one list of each group. A group with no lists says
    /// that nothing passes.
    required: []const []const []const u8 = &.{},
    /// True when a document passes exactly when it is in a list of every group of `required`
    /// and in none of `excluded` (and is not removed): then it need not be asked about.
    required_exact: bool = false,
    /// Lists of documents that do not pass. Only read with `required_exact`.
    excluded: []const []const u8 = &.{},
    /// Optional direct column check replacing `passes()` on dense single-column filters.
    fast_filter: ?FastFilter = null,
    /// Optional: gives all that pass the filter at once, a bit each, removed documents among
    /// them. For a search that would ask about a good part of the index.
    whole: ?Whole = null,
    /// Optional deleted-doc bitset so windowed bitset scans can mask deletions word-at-a-time.
    deleted_bits: []const u64 = &.{},
    deleted_offset: u32 = 0,
    deleted_count: u32 = 0,
    /// True when `passes` checks ONLY `deleted_bits` (no filter predicate).
    only_deleted: bool = false,

    pub const Whole = struct {
        context: *const anyopaque,
        /// Null when it is less work to ask about each document. After a stop that was hit,
        /// documents are missing.
        bits: *const fn (context: *const anyopaque, arena: Allocator, doc_count: u32, stop: ?*Stop) Allocator.Error!?[]const u64,
    };
};

/// A bit for each document that passes a filter made of nothing but posting lists: the lists
/// of each required group put together, the groups crossed, then what is excluded and what is
/// removed taken away. No document is asked about, so `NOT kind = path` costs what reading the
/// one list does. `whole` is false when time ran out, and then documents are missing.
pub fn exactBits(arena: Allocator, doc_count: u32, allow: Allow, stop: ?*Stop) !struct { bits: []const u64, whole: bool } {
    std.debug.assert(allow.required_exact);
    const window = 65536;
    const words_len = (@as(usize, doc_count) + 63) / 64;
    // Whole windows, which is what a posting list is read into.
    const bits = try arena.alloc(u64, std.mem.alignForward(usize, words_len, window / 64));
    @memset(bits, 0);
    const groups = try arena.alloc([]postings.Iterator, allow.required.len);
    for (allow.required, groups) |group, *slot| slot.* = try iteratorsOf(arena, group);
    const excluded = try iteratorsOf(arena, allow.excluded);

    var other: [window / 64]u64 = undefined;
    var base: u32 = 0;
    while (base < doc_count) : (base +|= window) {
        if (stop) |out_of_time| {
            if (base > 0 and out_of_time.look()) return .{ .bits = bits[0..words_len], .whole = false };
        }
        const end = @min(doc_count, base +| window);
        const into = bits[base / 64 ..][0 .. window / 64];
        const used = (@as(usize, end - base) + 63) / 64;
        if (groups.len == 0) {
            @memset(into[0..used], std.math.maxInt(u64));
            if (end % 64 != 0) into[used - 1] = (@as(u64, 1) << @intCast(end % 64)) - 1;
        } else {
            for (groups[0]) |*list| list.orWindow(base, end, into);
            for (groups[1..]) |group| {
                @memset(other[0..used], 0);
                for (group) |*list| list.orWindow(base, end, &other);
                for (into[0..used], other[0..used]) |*word, also| word.* &= also;
            }
        }
        if (excluded.len > 0) {
            @memset(other[0..used], 0);
            for (excluded) |*list| list.orWindow(base, end, &other);
            for (into[0..used], other[0..used]) |*word, not| word.* &= ~not;
        }
        if (allow.deleted_count > 0) Segment.maskDeletedWindow(into[0..used], base, allow.deleted_bits, allow.deleted_offset);
    }
    return .{ .bits = bits[0..words_len], .whole = true };
}

fn iteratorsOf(arena: Allocator, lists: []const []const u8) ![]postings.Iterator {
    const made = try arena.alloc(postings.Iterator, lists.len);
    for (lists, made) |list, *slot| slot.* = postings.Iterator.init(list);
    return made;
}

/// Adds the documents whose bits are set, first to last or last to first, until `limit`.
pub fn takeBits(arena: Allocator, bits: []const u64, limit: usize, newest_first: bool, docs: *std.ArrayList(u32)) !void {
    var left = @min(limit -| docs.items.len, countBits(bits));
    try docs.ensureUnusedCapacity(arena, left + 64);
    if (newest_first) {
        var at = bits.len;
        while (left > 0) {
            at -= 1;
            var word = bits[at];
            while (word != 0 and left > 0) : (left -= 1) {
                const bit: u6 = @intCast(63 - @clz(word));
                docs.appendAssumeCapacity(@intCast(at * 64 + bit));
                word &= ~(@as(u64, 1) << bit);
            }
        }
        return;
    }
    var at: usize = 0;
    while (left > 0) : (at += 1) {
        var word = bits[at];
        const base: u32 = @intCast(at * 64);
        // Of a filter that leaves little out, a word is a few long runs. Each is written as if
        // it went on for 64, and the next begins where it really ended.
        if (left >= 64 and @popCount(word & ~(word << 1)) <= 4) {
            while (word != 0) {
                const start: u32 = @ctz(word);
                const run: u32 = @ctz(~(word >> @intCast(start)));
                const slots = docs.unusedCapacitySlice()[0..64];
                for (slots, 0..) |*slot, i| slot.* = base + start + @as(u32, @intCast(i));
                docs.items.len += run;
                left -= run;
                if (start + run == 64) break;
                word &= ~@as(u64, 0) << @intCast(start + run);
            }
            continue;
        }
        while (word != 0 and left > 0) : (left -= 1) {
            docs.appendAssumeCapacity(base + @ctz(word));
            word &= word - 1;
        }
    }
}

pub fn countBits(bits: []const u64) usize {
    var total: usize = 0;
    for (bits) |word| total += @popCount(word);
    return total;
}

/// The documents a search may return, from first to last: all of them, or with `allow` those
/// it passes. Stops after `limit`; `more` says whether there was another.
pub fn everyDocument(arena: Allocator, doc_count: u32, allow: ?Allow, limit: usize, stop: ?*Stop) !struct { docs: []u32, more: bool } {
    var docs: std.ArrayList(u32) = .empty;
    var required: []const []const []const u8 = if (allow) |it| it.required else &.{};
    // One group of lists is read, the smallest, and only when it leaves most documents out:
    // the filter is asked about each document it gives.
    if (smallestGroup(required)) |group| {
        required = if (group.docs < doc_count / 4) required[group.at..][0..1] else &.{};
    }
    if (required.len == 0) {
        if (allow) |it| {
            // For a page alone, asking each document until it is full is less than reading
            // the lists.
            if (it.required_exact and limit >= doc_count) {
                const passing = try exactBits(arena, doc_count, it, stop);
                try takeBits(arena, passing.bits, limit, false, &docs);
                return .{ .docs = docs.items, .more = !passing.whole };
            }
            if (it.fast_filter != null and it.deleted_count == 0 and stop == null) {
                const ff = it.fast_filter.?;
                for (0..doc_count) |doc| {
                    if (!ff.passes(@intCast(doc))) continue;
                    if (docs.items.len == limit) return .{ .docs = docs.items, .more = true };
                    try docs.append(arena, @intCast(doc));
                }
                return .{ .docs = docs.items, .more = false };
            }
        }
        for (0..doc_count) |doc| {
            if (allow) |it| {
                if (stop) |out_of_time| {
                    if (out_of_time.now()) return .{ .docs = docs.items, .more = true };
                }
                if (!it.passes(it.context, @intCast(doc))) continue;
            }
            if (docs.items.len == limit) return .{ .docs = docs.items, .more = true };
            try docs.append(arena, @intCast(doc));
        }
        return .{ .docs = docs.items, .more = false };
    }
    const unions = (try requiredUnions(arena, required)) orelse return .{ .docs = docs.items, .more = false };
    var both = try Intersection.of(arena, unions);
    both.stop = stop;
    var doc = both.advance(0);
    while (doc != postings.no_more) : (doc = both.advance(doc + 1)) {
        if (!allow.?.passes(allow.?.context, doc)) continue;
        if (docs.items.len == limit) return .{ .docs = docs.items, .more = true };
        try docs.append(arena, doc);
    }
    return .{ .docs = docs.items, .more = false };
}

/// Counts every document allowed by `allow` while keeping at most `keep_limit`
/// document IDs (oldest first, or newest first when `newest_first` is true).
/// Eliminates large `[]u32` allocations on counted no-word relevance queries.
pub fn everyDocumentCounted(arena: Allocator, doc_count: u32, allow: ?Allow, keep_limit: usize, stop: ?*Stop, newest_first: bool) !struct { docs: []u32, found: usize, exact: bool } {
    var docs: std.ArrayList(u32) = .empty;
    if (keep_limit > 0) try docs.ensureTotalCapacity(arena, @min(keep_limit, doc_count));
    if (allow == null) {
        const take: u32 = @intCast(@min(keep_limit, doc_count));
        if (newest_first) {
            for (0..take) |i| docs.appendAssumeCapacity(doc_count - 1 - @as(u32, @intCast(i)));
        } else {
            for (0..take) |d| docs.appendAssumeCapacity(@intCast(d));
        }
        return .{ .docs = docs.items, .found = doc_count, .exact = true };
    }
    const it = allow.?;
    if (it.only_deleted) {
        var found: usize = 0;
        if (newest_first) {
            var idx: usize = doc_count;
            while (idx > 0) {
                idx -= 1;
                const d: u32 = @intCast(idx);
                if (stop) |out_of_time| {
                    if (out_of_time.now()) return .{ .docs = docs.items, .found = found, .exact = false };
                }
                if (!it.passes(it.context, d)) continue;
                if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                found += 1;
            }
        } else {
            for (0..doc_count) |doc| {
                const d: u32 = @intCast(doc);
                if (stop) |out_of_time| {
                    if (out_of_time.now()) return .{ .docs = docs.items, .found = found, .exact = false };
                }
                if (!it.passes(it.context, d)) continue;
                if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                found += 1;
            }
        }
        return .{ .docs = docs.items, .found = found, .exact = true };
    }
    var required: []const []const []const u8 = it.required;
    if (smallestGroup(required)) |group| {
        required = if (group.docs < doc_count / 4) required[group.at..][0..1] else &.{};
    }
    if (required.len == 0) {
        if (it.required_exact) {
            const passing = try exactBits(arena, doc_count, it, stop);
            try takeBits(arena, passing.bits, keep_limit, newest_first, &docs);
            return .{ .docs = docs.items, .found = countBits(passing.bits), .exact = passing.whole };
        }
        var found: usize = 0;
        if (it.fast_filter != null and it.deleted_count == 0) {
            const ff = it.fast_filter.?;
            if (newest_first) {
                var idx: usize = doc_count;
                var seen: usize = 0;
                while (idx > 0) {
                    idx -= 1;
                    if (stop) |out_of_time| {
                        if ((seen & 4095) == 0 and seen > 0 and out_of_time.look()) {
                            return .{ .docs = docs.items, .found = found, .exact = false };
                        }
                    }
                    seen += 1;
                    const d: u32 = @intCast(idx);
                    if (!ff.passes(d)) continue;
                    if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                    found += 1;
                }
            } else {
                for (0..doc_count) |doc| {
                    if (stop) |out_of_time| {
                        if ((doc & 4095) == 0 and doc > 0 and out_of_time.look()) {
                            return .{ .docs = docs.items, .found = found, .exact = false };
                        }
                    }
                    const d: u32 = @intCast(doc);
                    if (!ff.passes(d)) continue;
                    if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                    found += 1;
                }
            }
            return .{ .docs = docs.items, .found = found, .exact = true };
        }
        if (newest_first) {
            var idx: usize = doc_count;
            while (idx > 0) {
                idx -= 1;
                if (stop) |out_of_time| {
                    if (out_of_time.now()) return .{ .docs = docs.items, .found = found, .exact = false };
                }
                const d: u32 = @intCast(idx);
                if (!it.passes(it.context, d)) continue;
                if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                found += 1;
            }
        } else {
            for (0..doc_count) |doc| {
                if (stop) |out_of_time| {
                    if (out_of_time.now()) return .{ .docs = docs.items, .found = found, .exact = false };
                }
                const d: u32 = @intCast(doc);
                if (!it.passes(it.context, d)) continue;
                if (docs.items.len < keep_limit) docs.appendAssumeCapacity(d);
                found += 1;
            }
        }
        return .{ .docs = docs.items, .found = found, .exact = true };
    }
    const unions = (try requiredUnions(arena, required)) orelse return .{ .docs = docs.items, .found = 0, .exact = true };
    if (it.required_exact and it.required.len == 1 and it.excluded.len == 0 and it.deleted_count == 0 and unions.len == 1 and unions[0].lists.len == 1) {
        var list = unions[0].lists[0];
        const total: usize = @intCast(list.len());
        if (newest_first) {
            list.reset();
            while (list.prevBlock()) |blk| {
                var i = blk.len;
                while (i > 0 and docs.items.len < keep_limit) {
                    i -= 1;
                    docs.appendAssumeCapacity(blk[i]);
                }
                if (docs.items.len == keep_limit) break;
            }
        } else {
            var doc = list.advance(0);
            while (doc != postings.no_more and docs.items.len < keep_limit) : (doc = list.advance(doc + 1)) {
                docs.appendAssumeCapacity(doc);
            }
        }
        return .{ .docs = docs.items, .found = total, .exact = true };
    }
    var both = try Intersection.of(arena, unions);
    both.stop = stop;
    var found: usize = 0;
    if (newest_first and keep_limit > 0) {
        const cap = @min(keep_limit, doc_count);
        const ring = try arena.alloc(u32, cap);
        var ring_pos: usize = 0;
        var doc = both.advance(0);
        while (doc != postings.no_more) : (doc = both.advance(doc + 1)) {
            if (!it.passes(it.context, doc)) continue;
            ring[ring_pos] = doc;
            ring_pos += 1;
            if (ring_pos == cap) ring_pos = 0;
            found += 1;
        }
        const take = @min(found, cap);
        var pos = ring_pos;
        for (0..take) |_| {
            pos = if (pos == 0) cap - 1 else pos - 1;
            docs.appendAssumeCapacity(ring[pos]);
        }
    } else {
        var doc = both.advance(0);
        while (doc != postings.no_more) : (doc = both.advance(doc + 1)) {
            if (!it.passes(it.context, doc)) continue;
            if (docs.items.len < keep_limit) docs.appendAssumeCapacity(doc);
            found += 1;
        }
    }
    const cut = if (stop) |out_of_time| out_of_time.hit else false;
    return .{ .docs = docs.items, .found = found, .exact = !cut };
}

/// The group of required lists with the fewest documents, counting a document once for each
/// list it is in.
pub fn smallestGroup(required: []const []const []const u8) ?struct { at: usize, docs: u64 } {
    var best: ?usize = null;
    var fewest: u64 = std.math.maxInt(u64);
    for (required, 0..) |group, at| {
        var docs: u64 = 0;
        for (group) |list| docs += postings.Iterator.init(list).len();
        if (docs < fewest) {
            fewest = docs;
            best = at;
        }
    }
    return if (best) |at| .{ .at = at, .docs = fewest } else null;
}

/// One union for each group of required lists, or null when a group is empty and so nothing
/// can pass.
fn requiredUnions(arena: Allocator, required: []const []const []const u8) !?[]Union {
    const unions = try arena.alloc(Union, required.len);
    for (required, unions) |group, *slot| {
        if (group.len == 0) return null;
        const sources = try arena.alloc(Source, group.len);
        for (group, sources) |list, *source| source.* = .{ .list = list, .rank = 0, .typos = 0, .exact = true };
        slot.* = try Union.init(arena, sources);
    }
    return unions;
}

/// The parts of a score that can be put in any order. See the top of this file for each.
pub const Rule = enum { typos, proximity, exactness, position, attribute };

pub const default_rules = [_]Rule{ .typos, .proximity, .exactness, .position, .attribute };

/// Choices that change how fast a search is, never what it returns.
pub const Tuning = struct {
    /// A query of two words is answered from streams (see `Searcher.twoWords`) when each word
    /// is in at least this many documents. Below that, reading every document that has both
    /// is quicker.
    streams_from: u64 = 4096,
    /// The streams are given up for a plain read once they have cost this many times what the
    /// plain read would.
    streams_work: u64 = 2,
    /// What opening one posting list counts as, in steps of a read.
    open_work: u64 = 4,
    /// Before the streams, the documents with both words are read for this many steps. The
    /// streams are used only if that finds as many as were asked for. 0 is: always use them.
    probe_steps: u64 = 4096,
    /// How many documents a read of several words turns down before it may put their lists
    /// together as bits (see `Intersection.settle`), and one more for every sixteen documents
    /// in lists that are not bits yet. 0 is: at the first.
    settle_after: u64 = 1024,
};

/// Why a document is where it is in the results. Lower is better in every part.
pub const Score = struct {
    /// Words of the query that were dropped to find any match.
    missing: u8 = 0,
    typos: u8,
    proximity: u16,
    /// For each word 0 when it is a whole value, 1 at one end of a value, 2 in the middle.
    edges: u8 = 0,
    attribute: u16,
    /// Words that did not match a term exactly.
    inexact: u8,
    /// Optional BM25 TF×IDF tie-break penalty (0 when BM25 is off; lower = higher BM25 score).
    bm25_penalty: u16 = 0,

    /// One number that orders scores by the default rules: a smaller key is a better match.
    pub fn key(self: Score) u64 {
        return self.keyBy(default_rules);
    }

    /// One number that orders scores with the rules in the order given.
    pub fn keyBy(self: Score, rules: [5]Rule) u64 {
        var packed_key: u64 = @min(self.missing, 63);
        for (rules) |rule| {
            packed_key = switch (rule) {
                .typos => (packed_key << 7) | @min(self.typos, 127),
                .proximity => (packed_key << 8) | @min(self.proximity, 255),
                .exactness => (packed_key << 6) | @min(self.inexact, 63),
                .position => (packed_key << 7) | @min(self.edges, 127),
                .attribute => (packed_key << 12) | @min(self.attribute, 4095),
            };
        }
        return (packed_key << 16) | self.bm25_penalty;
    }

    /// As `keyBy`, by only the first `count` of the rules, and by what was left out before.
    pub fn keyByFirst(self: Score, rules: [5]Rule, count: usize) u64 {
        return self.keyBy(rules) & maskOfFirst(rules, count);
    }

    /// The part of a key that is the first `count` of the rules, and what was left out.
    fn maskOfFirst(rules: [5]Rule, count: usize) u64 {
        var rest: u6 = 16;
        for (rules[@min(count, rules.len)..]) |rule| rest += switch (rule) {
            .typos, .position => 7,
            .proximity => 8,
            .exactness => 6,
            .attribute => 12,
        };
        return ~((@as(u64, 1) << rest) - 1);
    }
};

pub const SearchResult = struct {
    /// The best matching documents, best first, at most `limit` of them.
    docs: []u32,
    /// `scores[i]` is the score of `docs[i]`.
    scores: []Score,
    /// True when `docs` holds every document a higher limit could have returned.
    exhaustive: bool,
};

/// A segment opened for reading.
pub const Segment = struct {
    data: []const u8,
    config: analysis.Config,
    doc_count: u32,
    stored: []const u8,
    blocks: u32,
    block_firsts: []const u8,
    block_starts: []const u8,
    fields: []Field,
    columns: []NamedColumn = &.{},
    vectors: []NamedVector = &.{},
    /// What has been asked of the documents themselves, kept for the next time.
    asked: *Asked,

    const Asked = struct {
        allocator: Allocator,
        first: std.atomic.Value(?*Lacking) = .init(null),
    };

    /// The documents that have nothing in a column to go by, by what they have instead. A
    /// segment does not change, so they are looked for once.
    pub const Lacking = struct {
        name: []const u8,
        next: ?*Lacking,
        arena: std.heap.ArenaAllocator,
        nulls: []const u32,
        /// With `[]`, `{}` or `""`. The last may have a value in the column, which is empty.
        empties: []const u32,
        /// With the member, whatever it holds, and no value in the column.
        named: []const u32,
    };

    pub fn lacking(self: *const Segment, name: []const u8, col: *const columns.Column) !*const Lacking {
        var at = self.asked.first.load(.acquire);
        while (at) |one| : (at = one.next) if (std.mem.eql(u8, one.name, name)) return one;

        var arena_state = std.heap.ArenaAllocator.init(self.asked.allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var nulls: std.ArrayList(u32) = .empty;
        var empties: std.ArrayList(u32) = .empty;
        var named: std.ArrayList(u32) = .empty;
        var scratch = std.heap.ArenaAllocator.init(self.asked.allocator);
        defer scratch.deinit();
        var cache = DocCache{};
        // Most documents without a value do not have the name in them either.
        const last = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
        const sign = try std.fmt.allocPrint(arena, "{s}\"", .{last});
        for (0..self.doc_count) |place| {
            const doc: u32 = @intCast(place);
            const has = col.has(doc);
            if (has) {
                if (col.kind != .keyword) continue;
                var numbers = col.numbers(doc);
                if (col.text(numbers.next() orelse continue).len > 0) continue;
            }
            if (place % 1024 == 1023) {
                cache = .{};
                _ = scratch.reset(.retain_capacity);
            }
            const bytes = try self.documentCached(scratch.allocator(), doc, &cache);
            if (std.mem.indexOf(u8, bytes, sign) == null and std.mem.indexOfScalar(u8, bytes, '\\') == null) continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), bytes, .{}) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            const value = try document_mod.getPath(scratch.allocator(), parsed, name) orelse continue;
            if (!has) try named.append(arena, doc);
            switch (value) {
                .null => try nulls.append(arena, doc),
                .array => |items| if (items.items.len == 0) try empties.append(arena, doc),
                .object => |object| if (object.count() == 0) try empties.append(arena, doc),
                .string => |text| if (text.len == 0) try empties.append(arena, doc),
                else => {},
            }
        }
        const made = try arena.create(Lacking);
        made.* = .{ .name = try arena.dupe(u8, name), .next = self.asked.first.load(.acquire), .arena = undefined, .nulls = nulls.items, .empties = empties.items, .named = named.items };
        made.arena = arena_state;
        // Someone may have asked the same meanwhile: then it is there twice, and either is right.
        while (self.asked.first.cmpxchgWeak(made.next, made, .acq_rel, .acquire)) |now| made.next = now;
        return made;
    }

    pub const NamedColumn = struct {
        name: []const u8,
        column: columns.Column,
    };

    pub const NamedVector = struct {
        name: []const u8,
        index: vector.Index,
    };

    pub const Field = struct {
        name: []const u8,
        postings: []const u8,
        dictionary: fst.Fst,
        prefixes: fst.Fst,
        pairs: fst.Fst,
        /// The starts of each document's words: see `Forward`.
        forward: []const u8,
    };

    /// `data` must stay valid for as long as the segment is used.
    pub fn init(allocator: Allocator, data: []const u8) !Segment {
        const tail = magic.len + 4;
        if (data.len < magic.len + tail) return error.InvalidSegment;
        if (!std.mem.eql(u8, data[0..magic.len], magic)) return error.InvalidSegment;
        if (!std.mem.eql(u8, data[data.len - magic.len ..], magic)) return error.InvalidSegment;
        const footer_len = std.mem.readInt(u32, data[data.len - tail ..][0..4], .little);
        if (footer_len > data.len - tail - magic.len) return error.InvalidSegment;
        var footer = Cursor{ .data = data[data.len - tail - footer_len ..][0..footer_len] };

        const text_flags = try footer.int(u8);
        const separators = try footer.bytes();
        const index_symbols = try footer.bytes();
        const config = analysis.Config.fromFlags(text_flags, separators, index_symbols) orelse return error.InvalidSegment;
        const doc_count = try footer.int(u32);
        const stored = try part(data, try footer.int(u64), try footer.int(u64));
        const table = try footer.int(u64);
        const blocks = try footer.int(u32);
        const block_firsts = try part(data, table, @as(u64, blocks) * 4);
        const block_starts = try part(data, std.math.add(u64, table, @as(u64, blocks) * 4) catch return error.InvalidSegment, (@as(u64, blocks) + 1) * 8);
        if (blocks == 0 and doc_count > 0) return error.InvalidSegment;

        const fields = try allocator.alloc(Field, try footer.int(u32));
        errdefer allocator.free(fields);
        for (fields) |*slot| {
            const name = try footer.bytes();
            const field_postings = try part(data, try footer.int(u64), try footer.int(u64));
            const dictionary = try part(data, try footer.int(u64), try footer.int(u64));
            const prefixes = try part(data, try footer.int(u64), try footer.int(u64));
            const pairs = try part(data, try footer.int(u64), try footer.int(u64));
            const forward = try part(data, try footer.int(u64), try footer.int(u64));
            if (forward.len < Forward.tableLen(doc_count)) return error.InvalidSegment;
            slot.* = .{
                .forward = forward,
                .name = name,
                .postings = field_postings,
                .dictionary = fst.Fst.init(dictionary) catch return error.InvalidSegment,
                .prefixes = fst.Fst.init(prefixes) catch return error.InvalidSegment,
                .pairs = fst.Fst.init(pairs) catch return error.InvalidSegment,
            };
        }
        const named = try allocator.alloc(NamedColumn, try footer.int(u32));
        errdefer allocator.free(named);
        for (named) |*slot| {
            const name = try footer.bytes();
            const bytes = try part(data, try footer.int(u64), try footer.int(u64));
            slot.* = .{ .name = name, .column = columns.Column.init(bytes, doc_count) catch return error.InvalidSegment };
        }
        const named_vecs: []NamedVector = if (footer.pos < footer.data.len) blk: {
            const vecs = try allocator.alloc(NamedVector, try footer.int(u32));
            errdefer allocator.free(vecs);
            for (vecs) |*slot| {
                const name = try footer.bytes();
                const bytes = try part(data, try footer.int(u64), try footer.int(u64));
                slot.* = .{ .name = name, .index = vector.Index.open(bytes) catch return error.InvalidSegment };
                if (slot.index.docs_end > doc_count) return error.InvalidSegment;
            }
            break :blk vecs;
        } else &.{};
        const asked = try allocator.create(Asked);
        asked.* = .{ .allocator = allocator };
        return .{
            .asked = asked,
            .data = data,
            .config = config,
            .doc_count = doc_count,
            .stored = stored,
            .blocks = blocks,
            .block_firsts = block_firsts,
            .block_starts = block_starts,
            .fields = fields,
            .columns = named,
            .vectors = named_vecs,
        };
    }

    pub fn deinit(self: *Segment, allocator: Allocator) void {
        var at = self.asked.first.load(.acquire);
        while (at) |one| {
            at = one.next;
            var arena = one.arena;
            arena.deinit();
        }
        allocator.destroy(self.asked);
        allocator.free(self.fields);
        allocator.free(self.columns);
        if (self.vectors.len > 0) allocator.free(self.vectors);
        self.* = undefined;
    }

    pub fn column(self: *const Segment, name: []const u8) ?*const columns.Column {
        for (self.columns) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return &candidate.column;
        }
        return null;
    }

    pub fn vectorField(self: *const Segment, name: []const u8) ?*const vector.Index {
        for (self.vectors) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return &candidate.index;
        }
        return null;
    }

    /// Per-segment single-block LZ4 decompression cache for multi-hit page reads.
    /// Safe to reuse across calls sharing the same `arena` and `Segment`.
    pub const DocCache = struct {
        block_idx: usize = std.math.maxInt(usize),
        unpacked: []u8 = &.{},
        /// How many bytes of `unpacked` are there so far.
        ready: usize = 0,
    };

    /// The bytes stored for a document. They are unpacked into memory from `arena`, or, when
    /// the document's block was not worth packing, are the segment's own bytes.
    pub fn document(self: *const Segment, arena: Allocator, doc: u32) ![]const u8 {
        return self.documentCached(arena, doc, null);
    }

    pub fn documentCached(self: *const Segment, arena: Allocator, doc: u32, cache: ?*DocCache) ![]const u8 {
        if (doc >= self.doc_count) return error.InvalidSegment;
        // The last block that starts at or before the document.
        var low: usize = 0;
        var high: usize = self.blocks;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (std.mem.readInt(u32, self.block_firsts[middle * 4 ..][0..4], .little) <= doc) low = middle else high = middle;
        }
        const first = std.mem.readInt(u32, self.block_firsts[low * 4 ..][0..4], .little);
        const start = std.mem.readInt(u64, self.block_starts[low * 8 ..][0..8], .little);
        const end = std.mem.readInt(u64, self.block_starts[(low + 1) * 8 ..][0..8], .little);
        if (first > doc or start >= end or end > self.stored.len) return error.InvalidSegment;
        const block = self.stored[@intCast(start)..@intCast(end)];

        var pos: usize = 1;
        const count = try takeVarintChecked(block, &pos);
        const index = doc - first;
        if (index >= count) return error.InvalidSegment;
        var before: u64 = 0;
        var len: u64 = 0;
        var total: u64 = 0;
        for (0..@intCast(count)) |i| {
            const one = try takeVarintChecked(block, &pos);
            if (i < index) before += one;
            if (i == index) len = one;
            total = std.math.add(u64, total, one) catch return error.InvalidSegment;
        }
        const payload = block[pos..];
        if (block[0] == 0) {
            if (payload.len != total) return error.InvalidSegment;
            return payload[@intCast(before)..][0..@intCast(len)];
        }
        // Nothing past the document has to be unpacked. When a second one of the block is asked
        // for, the rest is likely to be too.
        const needed: usize = @intCast(before + len);
        if (cache) |c| {
            if (c.block_idx == low and c.unpacked.len == total) {
                if (c.ready < needed) {
                    // Documents handed out before point into this memory, and come out the same.
                    lz4.decompress(payload, c.unpacked) catch return error.InvalidSegment;
                    c.ready = c.unpacked.len;
                }
                return c.unpacked[@intCast(before)..][0..@intCast(len)];
            }
        }
        // A packed block is at most 255 times smaller than what it holds.
        if (total > @as(u64, payload.len) * 255 + 64) return error.InvalidSegment;
        const whole = try arena.alloc(u8, @intCast(total));
        const ready = lz4.decompressPrefix(payload, whole, needed) catch return error.InvalidSegment;
        if (cache) |c| {
            c.block_idx = low;
            c.unpacked = whole;
            c.ready = ready;
        }
        return whole[@intCast(before)..][0..@intCast(len)];
    }

    /// Like `documentCached`, guaranteeing the returned slice lives in `arena` (duping only
    /// uncompressed zero-copy slices so callers can safely unlock or unmap the segment).
    pub fn documentOwned(self: *const Segment, arena: Allocator, doc: u32, cache: ?*DocCache) ![]const u8 {
        const bytes = try self.documentCached(arena, doc, cache);
        if (bytes.len > 0 and self.stored.len > 0) {
            const base = @intFromPtr(self.stored.ptr);
            const ptr = @intFromPtr(bytes.ptr);
            if (ptr >= base and ptr < base + self.stored.len) {
                return arena.dupe(u8, bytes);
            }
        }
        return bytes;
    }

    pub fn field(self: *const Segment, name: []const u8) ?*const Field {
        for (self.fields) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }

    /// The best documents for a query: see the top of this file for what matches and how it is
    /// ranked. Memory for the search and for the result comes from `arena`: free it all at once
    /// afterwards.
    const Prepared = struct {
        fields: []const *const Field,
        words: []Word,
        excluded: []Word = &.{},
        has_phrases: bool = false,
    };

    fn parsePlainTokens(
        self: *const Segment,
        arena: Allocator,
        text: []const u8,
        searched: []const *const Field,
        options: SearchOptions,
        words: *std.ArrayList(Word),
        excluded: *std.ArrayList(Word),
        last_quoted: *bool,
    ) !void {
        var buf: [analysis.max_token_len]u8 = undefined;
        if (!options.parse_syntax or std.mem.indexOfAny(u8, text, ":-*?") == null) {
            var tokenizer = analysis.Tokenizer.init(text, self.config);
            while (tokenizer.next(&buf)) |token| {
                if (words.items.len == max_query_words) break;
                const chars = charCount(token.text);
                const typos: u8 = if (chars > levenshtein.max_word_len)
                    0
                else if (chars >= options.min_len_two_typos)
                    @min(options.typos, 2)
                else if (chars >= options.min_len_one_typo)
                    @min(options.typos, 1)
                else
                    0;
                try words.append(arena, .{ .text = try arena.dupe(u8, token.text), .chars = chars, .typos = typos });
                last_quoted.* = false;
            }
            return;
        }

        // Rich syntax scanner over whitespace-delimited tokens: `-negation`, `field:term`, `*`/`?` wildcards.
        var pos: usize = 0;
        while (pos < text.len) {
            while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
            if (pos >= text.len) break;
            const tok_start = pos;
            while (pos < text.len and !std.ascii.isWhitespace(text[pos])) pos += 1;
            var raw = text[tok_start..pos];

            var is_negated = false;
            if (raw.len >= 2 and raw[0] == '-' and raw[1] != '-') {
                is_negated = true;
                raw = raw[1..];
            }

            var field_mask: u64 = 0;
            if (std.mem.indexOfScalar(u8, raw, ':')) |colon| {
                if (colon > 0 and colon + 1 < raw.len) {
                    const fname = raw[0..colon];
                    for (searched, 0..) |sf, fi| {
                        if (std.mem.eql(u8, sf.name, fname)) {
                            field_mask = @as(u64, 1) << @intCast(fi);
                            raw = raw[colon + 1 ..];
                            break;
                        }
                    }
                }
            }

            // Wildcard token: contains `*` or `?`, has at least one alphanumeric byte, fits in Wildcard NFA.
            const has_wc = std.mem.indexOfAny(u8, raw, "*?") != null;
            if (has_wc and raw.len <= fst.Wildcard.max_pattern_len) {
                var has_alnum = false;
                var all_valid = true;
                for (raw) |b| {
                    if (std.ascii.isAlphanumeric(b)) {
                        has_alnum = true;
                    } else if (b != '*' and b != '?' and b != '_' and b != '-') {
                        all_valid = false;
                        break;
                    }
                }
                var lower: []u8 = &.{};
                if (has_alnum and all_valid) {
                    lower = try arena.alloc(u8, raw.len);
                    for (raw, lower) |b, *slot| slot.* = std.ascii.toLower(b);
                } else if (try self.foldPattern(arena, raw)) |folded| {
                    lower = folded;
                    all_valid = true;
                    has_alnum = true;
                }
                if (has_alnum and all_valid) {
                    var asked: []const u8 = "";
                    const before_marks = std.mem.trimEnd(u8, raw, "?");
                    if (before_marks.len < raw.len and std.mem.indexOfAny(u8, before_marks, "*?") == null) {
                        var itself = analysis.Tokenizer.init(before_marks, self.config);
                        if (itself.next(&buf)) |token| asked = try arena.dupe(u8, token.text);
                        if (itself.next(&buf) != null) asked = "";
                    }
                    const w = Word{
                        .text = lower,
                        .chars = charCount(lower),
                        .typos = 0,
                        .field_mask = field_mask,
                        .wildcard = true,
                        .asked = asked,
                    };
                    if (is_negated) {
                        if (excluded.items.len < max_query_words) try excluded.append(arena, w);
                    } else if (words.items.len < max_query_words) {
                        try words.append(arena, w);
                        last_quoted.* = true; // Do not also add prefix flag on wildcard token.
                    }
                    continue;
                }
            }

            var tokenizer = analysis.Tokenizer.init(raw, self.config);
            while (tokenizer.next(&buf)) |token| {
                const chars = charCount(token.text);
                const typos: u8 = if (is_negated or chars > levenshtein.max_word_len)
                    0
                else if (chars >= options.min_len_two_typos)
                    @min(options.typos, 2)
                else if (chars >= options.min_len_one_typo)
                    @min(options.typos, 1)
                else
                    0;
                const w = Word{
                    .text = try arena.dupe(u8, token.text),
                    .chars = chars,
                    .typos = typos,
                    .field_mask = field_mask,
                };
                if (is_negated) {
                    if (excluded.items.len < max_query_words) try excluded.append(arena, w);
                } else {
                    if (words.items.len == max_query_words) break;
                    try words.append(arena, w);
                    last_quoted.* = false;
                }
            }
        }
    }

    /// A pattern with letters other than a to z, as the index has them. Null when what stands
    /// between its signs is not one word each.
    fn foldPattern(self: *const Segment, arena: Allocator, raw: []const u8) !?[]u8 {
        var plain = self.config;
        plain.stem = .none;
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        var any = false;
        while (at < raw.len) {
            if (raw[at] == '*' or raw[at] == '?') {
                try out.append(arena, raw[at]);
                at += 1;
                continue;
            }
            const end = std.mem.indexOfAnyPos(u8, raw, at, "*?") orelse raw.len;
            const run = raw[at..end];
            at = end;
            for (run) |b| any = any or b >= 0x80;
            var buf: [analysis.max_token_len]u8 = undefined;
            var tokenizer = analysis.Tokenizer.init(run, plain);
            const token = tokenizer.next(&buf) orelse return null;
            try out.appendSlice(arena, token.text);
            if (tokenizer.next(&buf) != null) return null;
        }
        return if (any and out.items.len <= fst.Wildcard.max_pattern_len) out.items else null;
    }

    /// See `Word.unfinished`. `word` is the last one of `query`, as it is looked up.
    fn unfinished(self: *const Segment, arena: Allocator, query: []const u8, word: []const u8) ![]const []const u8 {
        const endings = "a b c d e f g h i k l m n o p r s t u v y z ed en er es al ly ng nt ss ess ing ion ent ons ment ness tion".*;
        var plain = self.config;
        plain.stem = .none;
        var tokenizer = analysis.Tokenizer.init(query, plain);
        var raw: [analysis.max_token_len]u8 = undefined;
        var len: usize = 0;
        while (tokenizer.next(&raw)) |token| len = token.text.len;
        if (len < 4 or word.len < 3 or len + 4 > raw.len) return &.{};
        for (raw[0..len]) |c| if (c < 'a' or c > 'z') return &.{};
        var list: std.ArrayList([]const u8) = .empty;
        var each = std.mem.tokenizeScalar(u8, &endings, ' ');
        next: while (each.next()) |ending| {
            var whole: [analysis.max_token_len]u8 = undefined;
            @memcpy(whole[0..len], raw[0..len]);
            @memcpy(whole[len..][0..ending.len], ending);
            const kept = whole[0..stemmer.stemInPlace(self.config.stem, &whole, len + ending.len)];
            // Too little is left to say which word it is, or the word as raw finds it.
            // Pairs of words are looked up by the first two letters of the second.
            if (kept.len < 3 or std.mem.startsWith(u8, kept, word) or !std.mem.startsWith(u8, word, kept[0..2])) continue;
            for (list.items) |have| if (std.mem.eql(u8, have, kept)) continue :next;
            try list.append(arena, try arena.dupe(u8, kept));
        }
        return list.items;
    }

    /// The fields to search and the words of the query: null when there is nothing to search.
    fn prepare(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !?Prepared {
        var listed: [5]bool = @splat(false);
        for (options.rules) |rule| {
            if (listed[@backingInt(rule)]) return error.InvalidRules;
            listed[@backingInt(rule)] = true;
        }

        var searched: std.ArrayList(*const Field) = .empty;
        if (options.fields.len == 0) {
            // An index can come to have more fields than a search takes, one new name in a
            // document at a time. Then it searches the first of them.
            for (self.fields[0..@min(self.fields.len, max_search_fields)]) |*candidate| try searched.append(arena, candidate);
        } else {
            for (options.fields) |name| {
                if (self.field(name)) |found| try searched.append(arena, found);
            }
        }
        if (searched.items.len == 0) return null;
        if (searched.items.len > max_search_fields) return error.TooManyFields;

        var words: std.ArrayList(Word) = .empty;
        var excluded: std.ArrayList(Word) = .empty;
        var has_phrases = false;
        var last_quoted = false;
        var buf: [analysis.max_token_len]u8 = undefined;
        if (!options.parse_phrases or std.mem.indexOfScalar(u8, query, '"') == null) {
            try self.parsePlainTokens(arena, query, searched.items, options, &words, &excluded, &last_quoted);
        } else {
            var pos: usize = 0;
            var next_group: u8 = 1;
            while (pos < query.len and words.items.len < max_query_words) {
                const q1 = std.mem.indexOfScalarPos(u8, query, pos, '"');
                var plain_end = q1 orelse query.len;
                var phrase_field_mask: u64 = 0;
                // Whether the phrase is one to leave out: `-"new york"` or `-title:"new york"`.
                var negated = false;
                if (q1) |open_idx| {
                    // Check if immediately preceded by `field:` (e.g., `title:"new york"`).
                    if (options.parse_syntax and open_idx > pos and query[open_idx - 1] == ':') {
                        var fs = open_idx - 1;
                        while (fs > pos and !std.ascii.isWhitespace(query[fs - 1])) fs -= 1;
                        const minus = query[fs] == '-' and (fs == 0 or std.ascii.isWhitespace(query[fs - 1]));
                        const fname = query[fs + @intFromBool(minus) .. open_idx - 1];
                        for (searched.items, 0..) |sf, fi| {
                            if (std.mem.eql(u8, sf.name, fname)) {
                                phrase_field_mask = @as(u64, 1) << @intCast(fi);
                                plain_end = fs;
                                negated = minus;
                                break;
                            }
                        }
                    } else if (options.parse_syntax and open_idx > pos and query[open_idx - 1] == '-' and
                        (open_idx == 1 or std.ascii.isWhitespace(query[open_idx - 2])))
                    {
                        negated = true;
                        plain_end = open_idx - 1;
                    }
                }
                if (plain_end > pos) {
                    try self.parsePlainTokens(arena, query[pos..plain_end], searched.items, options, &words, &excluded, &last_quoted);
                }
                const open_idx = q1 orelse break;
                const close_idx = std.mem.indexOfScalarPos(u8, query, open_idx + 1, '"') orelse {
                    pos = open_idx + 1;
                    continue;
                };
                // Check optional phrase slop `"new york"~2`.
                var phrase_slop: u8 = 0;
                var after_close = close_idx + 1;
                if (options.parse_syntax and after_close + 1 < query.len and query[after_close] == '~' and std.ascii.isDigit(query[after_close + 1])) {
                    var d_end = after_close + 1;
                    while (d_end < query.len and std.ascii.isDigit(query[d_end])) d_end += 1;
                    const parsed = std.fmt.parseInt(u16, query[after_close + 1 .. d_end], 10) catch 255;
                    phrase_slop = @intCast(@min(parsed, 255));
                    after_close = d_end;
                }
                const inner = query[open_idx + 1 .. close_idx];
                const into = if (negated) &excluded else &words;
                const before_count = into.items.len;
                var tokenizer = analysis.Tokenizer.init(inner, self.config);
                while (tokenizer.next(&buf)) |token| {
                    if (into.items.len == max_query_words) {
                        // Half a phrase would leave out more than was asked.
                        if (negated) into.shrinkRetainingCapacity(before_count);
                        break;
                    }
                    const chars = charCount(token.text);
                    try into.append(arena, .{
                        .text = try arena.dupe(u8, token.text),
                        .chars = chars,
                        .typos = 0,
                        .phrase_group = next_group,
                        .phrase_slop = phrase_slop,
                        .field_mask = phrase_field_mask,
                    });
                    if (!negated) last_quoted = true;
                }
                const added = into.items.len - before_count;
                if (added >= 2 and !negated) has_phrases = true;
                if (added > 0 and next_group < 255) next_group += 1;
                pos = after_close;
            }
        }
        if (words.items.len == 0) return null;
        if (options.prefix and !last_quoted) {
            const last = &words.items[words.items.len - 1];
            last.as_prefix = true;
            if (self.config.stem != .none) last.unfinished = try self.unfinished(arena, query, last.text);
        }
        return .{ .fields = searched.items, .words = words.items, .excluded = excluded.items, .has_phrases = has_phrases };
    }

    /// Clears deleted bits in `[base, base + bits.len * 64)` from `bits` in O(words).
    pub fn maskDeletedWindow(bits: []u64, base: u32, del_bits: []const u64, del_offset: u32) void {
        const start_bit: u64 = @as(u64, base) + @as(u64, del_offset);
        const start_word: usize = @intCast(start_bit >> 6);
        const shift: u6 = @truncate(start_bit);
        if (shift == 0) {
            const avail = @min(bits.len, del_bits.len -| start_word);
            for (0..avail) |w| bits[w] &= ~del_bits[start_word + w];
        } else {
            const inv: u6 = @intCast(64 - @as(u7, shift));
            for (bits, 0..) |*slot, w| {
                const wi = start_word + w;
                if (wi >= del_bits.len) break;
                var mask: u64 = del_bits[wi] >> shift;
                if (wi + 1 < del_bits.len) mask |= del_bits[wi + 1] << inv;
                slot.* &= ~mask;
            }
        }
    }

    /// Visits every document matching `query` as typed, populating `memo` when provided.
    /// Uses an L1-cache-resident 65,536-doc windowed bitset for multi-list/multi-word/filtered
    /// queries (bypassing `Union`/`Intersection` min-heaps) and falls back to sparse `Intersection`
    /// for rare words or selective required groups.
    ///
    /// `visitor` must expose:
    /// - `fn onBitsetWindow(self: *@This(), base: u32, words: []const u64) !usize`
    /// - `fn onDoc(self: *@This(), doc: u32) !void`
    pub fn visitMatching(
        self: *const Segment,
        arena: Allocator,
        query: []const u8,
        options: SearchOptions,
        memo: ?*Memo,
        visitor: anytype,
    ) !?usize {
        const ready = (try self.prepare(arena, query, options)) orelse return null;
        if (ready.has_phrases or ready.excluded.len > 0) return null;
        var more_ways = options.split_join;
        for (ready.words) |word| more_ways = more_ways or word.typos > 0;
        if (options.stage) |stage| {
            if (stage.part != .all or stage.ways[0] != .as_typed) return null;
            more_ways = false;
        }
        if (options.allow) |allow| {
            for (allow.required) |group| {
                if (group.len == 0) return null;
            }
        }

        var searcher = Searcher{ .arena = arena, .fields = ready.fields, .words = ready.words, .limit = std.math.maxInt(usize), .rules = options.rules, .allow = options.allow, .tuning = options.tuning, .memo = memo, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
        const found = try arena.alloc([]const Source, ready.words.len);
        const word_docs_arr = try arena.alloc(u64, ready.words.len);
        var fewest: u64 = std.math.maxInt(u64);
        for (found, word_docs_arr, ready.words) |*slot, *wdocs, word| {
            slot.* = try searcher.sources(word, .without_typos);
            if (slot.len == 0) return null;
            var word_docs: u64 = 0;
            for (slot.*) |src| word_docs += postings.Iterator.init(src.list).len();
            wdocs.* = word_docs;
            fewest = @min(fewest, word_docs);
        }

        var smallest_req: u64 = std.math.maxInt(u64);
        if (options.allow) |allow| {
            if (smallestGroup(allow.required)) |grp| {
                if (grp.docs == 0) return null;
                smallest_req = grp.docs;
            }
        }
        const effective_fewest = @min(fewest, smallest_req);

        // Direct block-streaming fast path: when there is 1 word whose posting lists are
        // strictly pairwise disjoint (all from a single `addEntry` call!) and no much-smaller
        // filter required group, stream decoded 128-doc blocks straight to `visitor` with zero
        // bitset allocation/scatter and zero `Union`/`Intersection` min-heap overhead!
        const unordered_visitor = @hasDecl(@TypeOf(visitor.*), "unordered");
        const can_be_enough = @hasDecl(@TypeOf(visitor.*), "enough");
        const single_entry_disjoint = found.len == 1 and sourcesAreSingleEntry(found[0], ready.words[0], options.synonyms, hasInfix(options, .always));
        const single_disjoint = found.len == 1 and
            (found[0].len == 1 or (unordered_visitor and single_entry_disjoint));
        const no_narrower_req = smallest_req == std.math.maxInt(u64) or smallest_req * 2 >= fewest;

        var count: usize = 0;
        if (single_disjoint and no_narrower_req and (options.allow == null or (options.allow.?.deleted_count == 0 and (options.allow.?.fast_filter != null)))) {
            const ff: ?FastFilter = if (options.allow) |allow| allow.fast_filter else null;
            var block_num: usize = 0;
            var kept_buf: [postings.block_len]u32 = undefined;
            outer_direct: for (found[0]) |src| {
                var it = postings.Iterator.init(src.list);
                while (it.nextBlock()) |block| {
                    if (options.stop) |stop| {
                        if (block_num > 0 and (block_num & 3) == 0 and stop.look()) break :outer_direct;
                    }
                    block_num += 1;
                    if (ff) |fast| {
                        const kept = fast.keep(block, &kept_buf);
                        if (kept.len > 0) count += try visitor.onBlock(kept);
                    } else {
                        count += try visitor.onBlock(block);
                    }
                    if (can_be_enough and visitor.enough(count)) return count;
                }
            }
        } else if (self.doc_count > 0 and
            found.len <= 8 and
            (effective_fewest >= 128 or (found.len == 1 and found[0].len > 1 and effective_fewest >= 64)))
        {
            // Order words rarest-first so `bits0` starts as sparse as possible and
            // rare-word windows skip unpacking huge common/1-letter words completely.
            var word_order: [8]usize = undefined;
            for (0..found.len) |wi| word_order[wi] = wi;
            var i_ord: usize = 1;
            while (i_ord < found.len) : (i_ord += 1) {
                const key_idx = word_order[i_ord];
                const key_docs = word_docs_arr[key_idx];
                var j_ord = i_ord;
                while (j_ord > 0 and word_docs_arr[word_order[j_ord - 1]] > key_docs) : (j_ord -= 1) {
                    word_order[j_ord] = word_order[j_ord - 1];
                }
                word_order[j_ord] = key_idx;
            }

            const word_iters = try arena.alloc([]postings.Iterator, found.len);
            var sorted_word_docs: [8]u64 = undefined;
            for (0..found.len) |wi| {
                const orig = word_order[wi];
                const sources = found[orig];
                sorted_word_docs[wi] = word_docs_arr[orig];
                const iters = try arena.alloc(postings.Iterator, sources.len);
                for (sources, iters) |src, *it| it.* = postings.Iterator.init(src.list);
                word_iters[wi] = iters;
            }

            // Collect required groups to intersect in bitset form.
            // If `fast_filter` is present and the required group is larger than `fewest`,
            // prefer direct column evaluation via `fast_filter` over unpacking a larger posting list!
            var req_iters_buf: [8][]postings.Iterator = undefined;
            var req_groups_len: usize = 0;
            var excl_iters: []postings.Iterator = &.{};
            const use_fast_filter_in_bitset = if (options.allow) |allow|
                (allow.fast_filter != null and (smallest_req == std.math.maxInt(u64) or smallest_req >= fewest))
            else
                false;
            // All that pass at once, when most of the index would be asked about one by one.
            const passing: ?[]const u64 = if (options.allow) |allow| passing: {
                const whole = allow.whole orelse break :passing null;
                if (allow.required_exact or allow.fast_filter != null or effective_fewest < self.doc_count / 16) break :passing null;
                break :passing try whole.bits(whole.context, arena, self.doc_count, options.stop);
            } else null;
            const exact_bitset = passing != null or if (options.allow) |allow|
                (allow.only_deleted or (allow.required_exact and !use_fast_filter_in_bitset))
            else
                true;

            if (options.allow) |allow| {
                if (!use_fast_filter_in_bitset and passing == null) {
                    for (allow.required) |group| {
                        if (req_groups_len >= req_iters_buf.len) break;
                        var gdocs: u64 = 0;
                        for (group) |list| gdocs += postings.Iterator.init(list).len();
                        if (!allow.required_exact and gdocs * 2 >= self.doc_count and gdocs >= fewest) continue;
                        const iters = try arena.alloc(postings.Iterator, group.len);
                        for (group, iters) |list, *it| it.* = postings.Iterator.init(list);
                        req_iters_buf[req_groups_len] = iters;
                        req_groups_len += 1;
                    }
                    if (allow.required_exact and allow.excluded.len > 0) {
                        excl_iters = try arena.alloc(postings.Iterator, allow.excluded.len);
                        for (allow.excluded, excl_iters) |list, *it| it.* = postings.Iterator.init(list);
                    }
                }
            }

            var bits0: [1024]u64 = undefined;
            var bits1: [1024]u64 = undefined;
            var base: u32 = 0;
            outer: while (base < self.doc_count) {
                if (can_be_enough and visitor.enough(count)) return count;
                // Skip empty 65,536-doc windows by jumping straight to the earliest remaining doc in `word_iters[0]`.
                var min_doc: u32 = postings.no_more;
                for (word_iters[0]) |*it| {
                    const d = it.peekDoc();
                    if (d < min_doc) min_doc = d;
                }
                if (min_doc == postings.no_more or min_doc >= self.doc_count) break :outer;
                const aligned_base = min_doc & ~@as(u32, 65535);
                if (aligned_base > base) base = aligned_base;
                defer base +|= 65536;

                if (base > 0) {
                    if (options.stop) |stop| {
                        if (stop.look()) break :outer;
                    }
                }
                const end: u32 = @min(self.doc_count, base + 65536);
                const win_words: usize = (@as(usize, end - base) + 63) / 64;
                @memset(bits0[0..win_words], 0);
                for (word_iters[0]) |*it| it.orWindow(base, end, &bits0);

                if (passing) |all| {
                    for (bits0[0..win_words], all[base / 64 ..][0..win_words]) |*word, pass| word.* &= pass;
                }

                if (word_iters.len > 1 or req_groups_len > 0 or excl_iters.len > 0) {
                    var any_w0: u64 = 0;
                    for (bits0[0..win_words]) |w| any_w0 |= w;
                    if (any_w0 == 0) continue;
                }

                for (word_iters[1..], sorted_word_docs[1..found.len]) |iters, next_docs| {
                    // When `bits0` is very sparse in this window and the next word is huge
                    // (e.g. `<rare_word> d`), advance-probe set bits instead of unpacking 40k docs.
                    if (next_docs >= 4096) {
                        var set_bits: usize = 0;
                        for (bits0[0..win_words]) |w| set_bits += @popCount(w);
                        if (set_bits <= 64 and next_docs > @as(u64, set_bits) * 64) {
                            var any_kept: u64 = 0;
                            for (bits0[0..win_words], 0..) |*word_slot, wi| {
                                var w = word_slot.*;
                                if (w == 0) continue;
                                var kept_w: u64 = 0;
                                const wbase = base + @as(u32, @intCast(wi * 64));
                                while (w != 0) : (w &= w - 1) {
                                    const bit_idx = @ctz(w);
                                    const doc = wbase + bit_idx;
                                    var hit = false;
                                    for (iters) |*it| {
                                        if (it.advance(doc) == doc) {
                                            hit = true;
                                            break;
                                        }
                                    }
                                    if (hit) kept_w |= @as(u64, 1) << @intCast(bit_idx);
                                }
                                word_slot.* = kept_w;
                                any_kept |= kept_w;
                            }
                            if (any_kept == 0) continue :outer;
                            continue;
                        }
                    }
                    @memset(bits1[0..win_words], 0);
                    for (iters) |*it| it.orWindowMasked(base, end, &bits0, &bits1);
                    var any_v: @Vector(4, u64) = @splat(0);
                    var wi: usize = 0;
                    while (wi + 4 <= win_words) : (wi += 4) {
                        const v = @as(@Vector(4, u64), bits0[wi..][0..4].*) & @as(@Vector(4, u64), bits1[wi..][0..4].*);
                        bits0[wi..][0..4].* = v;
                        any_v |= v;
                    }
                    var any: u64 = @reduce(.Or, any_v);
                    while (wi < win_words) : (wi += 1) {
                        bits0[wi] &= bits1[wi];
                        any |= bits0[wi];
                    }
                    if (any == 0) continue :outer;
                }

                for (req_iters_buf[0..req_groups_len]) |iters| {
                    @memset(bits1[0..win_words], 0);
                    for (iters) |*it| it.orWindowMasked(base, end, &bits0, &bits1);
                    var any_v: @Vector(4, u64) = @splat(0);
                    var wi: usize = 0;
                    while (wi + 4 <= win_words) : (wi += 4) {
                        const v = @as(@Vector(4, u64), bits0[wi..][0..4].*) & @as(@Vector(4, u64), bits1[wi..][0..4].*);
                        bits0[wi..][0..4].* = v;
                        any_v |= v;
                    }
                    var any: u64 = @reduce(.Or, any_v);
                    while (wi < win_words) : (wi += 1) {
                        bits0[wi] &= bits1[wi];
                        any |= bits0[wi];
                    }
                    if (any == 0) continue :outer;
                }

                if (excl_iters.len > 0) {
                    @memset(bits1[0..win_words], 0);
                    for (excl_iters) |*it| it.orWindow(base, end, &bits1);
                    for (0..win_words) |i| bits0[i] &= ~bits1[i];
                }

                if (options.allow) |allow| {
                    if (allow.deleted_count > 0) {
                        maskDeletedWindow(bits0[0..win_words], base, allow.deleted_bits, allow.deleted_offset);
                    }
                }

                if (exact_bitset) {
                    if (options.stop) |stop| {
                        // Process in 8-word (512-doc) chunks so deadlines cut mid-window cleanly.
                        var wi: usize = 0;
                        while (wi < win_words) : (wi += 8) {
                            if (wi > 0 and stop.look()) break :outer;
                            const chunk_end = @min(wi + 8, win_words);
                            count += try visitor.onBitsetWindow(base + @as(u32, @intCast(wi * 64)), bits0[wi..chunk_end]);
                        }
                    } else {
                        count += try visitor.onBitsetWindow(base, bits0[0..win_words]);
                    }
                } else if (options.allow.?.fast_filter) |fast| {
                    var asked: [postings.block_len]u32 = undefined;
                    var kept_buf: [postings.block_len]u32 = undefined;
                    var n: usize = 0;
                    for (bits0[0..win_words], 0..) |word_val, wi| {
                        if (options.stop) |stop| {
                            if (wi > 0 and (wi & 7) == 0 and stop.look()) break :outer;
                        }
                        var w = word_val;
                        const wbase = base + @as(u32, @intCast(wi * 64));
                        while (w != 0) : (w &= w - 1) {
                            asked[n] = wbase + @ctz(w);
                            n += 1;
                        }
                        // Room for another word's worth, or ask about these now.
                        if (n > asked.len - 64 or wi + 1 == win_words) {
                            const kept = fast.keep(asked[0..n], &kept_buf);
                            if (kept.len > 0) count += try visitor.onBlock(kept);
                            n = 0;
                        }
                    }
                } else {
                    const allow = options.allow.?;
                    for (bits0[0..win_words], 0..) |word_val, wi| {
                        if (options.stop) |stop| {
                            if (wi > 0 and (wi & 7) == 0 and stop.look()) break :outer;
                        }
                        var w = word_val;
                        const wbase = base + @as(u32, @intCast(wi * 64));
                        while (w != 0) : (w &= w - 1) {
                            const doc = wbase + @ctz(w);
                            if (allow.passes(allow.context, doc)) {
                                try visitor.onDoc(doc);
                                count += 1;
                            }
                        }
                    }
                }
            }
        } else {
            var main = try Intersection.init(arena, found, null, false);
            var min_cost: u64 = std.math.maxInt(u64);
            for (main.unions) |word_union| min_cost = @min(min_cost, word_union.cost);
            const narrow = (try searcher.narrowing(arena, min_cost)) orelse return null;
            if (narrow.len > 0) {
                const together = try arena.alloc(Union, main.unions.len + narrow.len);
                @memcpy(together[0..main.unions.len], main.unions);
                @memcpy(together[main.unions.len..], narrow);
                main = try Intersection.of(arena, together);
            }
            if (main.unions.len == 1 and main.unions[0].heap_len == 1) {
                const list = &main.unions[0].lists[main.unions[0].heap[0].idx];
                var doc = list.doc;
                if (options.allow) |allow| {
                    while (doc != postings.no_more) : (doc = list.next()) {
                        if (options.stop) |stop| if (stop.now()) break;
                        if (allow.passes(allow.context, doc)) {
                            try visitor.onDoc(doc);
                            count += 1;
                        }
                    }
                } else {
                    while (doc != postings.no_more) : (doc = list.next()) {
                        if (options.stop) |stop| if (stop.now()) break;
                        try visitor.onDoc(doc);
                        count += 1;
                    }
                }
            } else {
                main.allow = options.allow;
                main.stop = options.stop;
                var doc = main.advance(0);
                while (doc != postings.no_more) : (doc = main.advance(doc + 1)) {
                    try visitor.onDoc(doc);
                    count += 1;
                }
            }
        }

        if (options.stop) |stop| {
            if (stop.hit) return count;
        }
        if (count == 0) return null;
        if (more_ways and count < options.typos_below) return null;
        return count;
    }

    /// Every document that matches the query as typed, by number: for a caller that puts them
    /// in an order of its own and has no use for how well each matches. They are the
    /// documents `search` would return with no limit.
    ///
    /// Null when that is not so, and `search` has to be asked: when so few match as typed
    /// that it would also look for typos, or leave words out.
    pub fn matching(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !?[]u32 {
        return self.matchingWithMemo(arena, query, options, null);
    }

    pub fn matchingWithMemo(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, memo: ?*Memo) !?[]u32 {
        const CollectVisitor = struct {
            arena: Allocator,
            docs: std.ArrayList(u32) = .empty,

            pub fn onBitsetWindow(v: *@This(), base: u32, words: []const u64) !usize {
                var added: usize = 0;
                for (words) |w| added += @popCount(w);
                if (added == 0) return 0;
                try v.docs.ensureUnusedCapacity(v.arena, added);
                for (words, 0..) |word_val, wi| {
                    var w = word_val;
                    const wbase = base + @as(u32, @intCast(wi * 64));
                    while (w != 0) : (w &= w - 1) {
                        v.docs.appendAssumeCapacity(wbase + @ctz(w));
                    }
                }
                return added;
            }

            pub fn onBlock(v: *@This(), block: []const u32) !usize {
                try v.docs.appendSlice(v.arena, block);
                return block.len;
            }

            pub fn onDoc(v: *@This(), doc: u32) !void {
                try v.docs.append(v.arena, doc);
            }
        };
        var collector = CollectVisitor{ .arena = arena };
        _ = (try self.visitMatching(arena, query, options, memo, &collector)) orelse return null;
        return collector.docs.items;
    }

    /// The query as typed, ready to say of any document whether it matches: for a caller that
    /// comes to the documents in an order of its own. Null when no document can match it so.
    pub fn typed(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !?Typed {
        const ready = (try self.prepare(arena, query, options)) orelse return null;
        if (ready.has_phrases or ready.excluded.len > 0) return null;
        var searcher = Searcher{ .arena = arena, .fields = ready.fields, .words = ready.words, .limit = std.math.maxInt(usize), .rules = options.rules, .tuning = options.tuning, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
        const found = try arena.alloc([]const Source, ready.words.len);
        var fewest: u64 = std.math.maxInt(u64);
        var more_ways = options.split_join;
        if (options.stage) |stage| {
            if (stage.part != .all or stage.ways[0] != .as_typed) return null;
        }
        for (found, ready.words) |*slot, word| {
            slot.* = try searcher.sources(word, .without_typos);
            if (slot.len == 0) return null;
            var docs: u64 = 0;
            for (slot.*) |source| docs += postings.Iterator.init(source.list).len();
            fewest = @min(fewest, docs);
            more_ways = more_ways or word.typos > 0;
        }
        if (options.stage != null) more_ways = false;
        return .{ .found = found, .fewest = fewest, .enough = if (more_ways) @max(options.typos_below, 1) else 1 };
    }

    /// Whether the query has phrases, or words to leave out: `matching`, `countMatching` and
    /// `typed` do not answer those, and only a search says what matches them.
    pub fn onlySearched(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !bool {
        const ready = (try self.prepare(arena, query, options)) orelse return false;
        return ready.has_phrases or ready.excluded.len > 0;
    }

    /// How well each of `docs` matches the query as typed: what `search` gives a document it
    /// finds that way. Every one of them must match it so, as the documents of `matching` do.
    pub fn scoresOf(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, docs: []const u32) ![]Score {
        const scores = try arena.alloc(Score, docs.len);
        if (docs.len == 0) return scores;
        const ready = (try self.prepare(arena, query, options)).?;
        const n = ready.words.len;
        var searcher = Searcher{ .arena = arena, .fields = ready.fields, .words = ready.words, .limit = docs.len, .rules = options.rules, .tuning = options.tuning, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
        const found = try arena.alloc([]const Source, n);
        for (found, ready.words) |*slot, word| slot.* = try searcher.sources(word, .without_typos);
        const main = try Intersection.init(arena, found, null, false);
        const repeats = try arena.alloc(u8, n);
        for (repeats, 0..) |*repeat, w| {
            repeat.* = 0;
            for (ready.words[0..w]) |earlier| repeat.* += @intFromBool(repeatsWord(ready.words[w], earlier));
        }
        var scorer = try Scorer.init(arena, main.unions[0..n], repeats);
        scorer.rules = options.rules;
        if (options.bm25) {
            scorer.idf = try computeIdf(arena, self.doc_count, found, options.corpus_docs, options.corpus_dfs);
        }
        // The lists only go forward.
        const order = try arena.alloc(u32, docs.len);
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        std.sort.pdq(u32, order, docs, struct {
            fn lessThan(of: []const u32, a: u32, b: u32) bool {
                return of[a] < of[b];
            }
        }.lessThan);
        for (order) |place| {
            for (main.unions[0..n]) |*word_union| _ = word_union.advance(docs[place]);
            scores[place] = try scorer.score(docs[place]);
        }
        return scores;
    }

    /// The words of a query, or null when it has nothing to search for.
    pub fn outline(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !?Outline {
        const ready = (try self.prepare(arena, query, options)) orelse return null;
        const typos = try arena.alloc(bool, ready.words.len);
        for (typos, ready.words) |*slot, word| slot.* = word.typos > 0;
        return .{ .typos = typos, .has_phrases = ready.has_phrases };
    }

    /// True when all posting lists in `sources` came from a single `addEntry` call
    /// (same field rank, same exactness, no synonym/long-prefix overlap) and are therefore
    /// strictly pairwise disjoint.
    fn sourcesAreSingleEntry(sources: []const Source, word: Word, synonyms: ?Synonyms, has_infix: bool) bool {
        if (sources.len <= 1) return true;
        if (synonyms != null or has_infix or word.wildcard) return false;
        if (word.as_prefix and word.chars > 2) return false;
        if (sources[0].typos != 0) return false;
        const r0 = sources[0].rank;
        const e0 = sources[0].exact;
        for (sources[1..]) |src| {
            if (src.rank != r0 or src.exact != e0 or src.typos != 0) return false;
        }
        return true;
    }

    /// Counts documents matching the query as typed without allocating a doc-ID array.
    /// Populates `memo` when provided so a subsequent `searchWithMemo` reuses FST lookups.
    /// Returns null in the same cases as `matching` (fewer matches than `typos_below`, or
    /// non-plain stage, or empty required group).
    pub fn countMatching(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, memo: ?*Memo) !?usize {
        return self.countMatchingUpTo(arena, query, options, memo, std.math.maxInt(usize));
    }

    /// The same, but it may stop once `most` are counted: a count that is not below `most` says
    /// only that there are at least that many. `most` is at least `options.typos_below`.
    pub fn countMatchingUpTo(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, memo: ?*Memo, most: usize) !?usize {
        // O(1) fast path for single unfiltered word with pairwise-disjoint posting lists.
        if (options.allow == null or options.allow.?.only_deleted) {
            const ready = (try self.prepare(arena, query, options)) orelse return null;
            if (ready.has_phrases or ready.excluded.len > 0) return null;
            if (ready.words.len == 1) {
                var more_ways = options.split_join or ready.words[0].typos > 0;
                if (options.stage) |stage| {
                    if (stage.part != .all or stage.ways[0] != .as_typed) return null;
                    more_ways = false;
                }
                var searcher = Searcher{ .arena = arena, .fields = ready.fields, .words = ready.words, .limit = std.math.maxInt(usize), .rules = options.rules, .allow = null, .tuning = options.tuning, .memo = memo, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
                const found0 = try searcher.sources(ready.words[0], .without_typos);
                if (found0.len == 0) return null;
                if (try self.countMostlyOne(arena, found0, options.allow, @max(most, options.typos_below), options.stop)) |total| {
                    if (total == 0) return null;
                    if (more_ways and total < options.typos_below) return null;
                    return total;
                }
            }
        }
        const CountVisitor = struct {
            pub const unordered = true;
            most: usize,
            pub inline fn enough(v: *const @This(), count: usize) bool {
                return count >= v.most;
            }
            pub inline fn onBlock(_: *@This(), block: []const u32) !usize {
                return block.len;
            }
            pub inline fn onBitsetWindow(_: *@This(), _: u32, words: []const u64) !usize {
                var total: usize = 0;
                for (words) |w| total += @popCount(w);
                return total;
            }
            pub inline fn onDoc(_: *@This(), _: u32) !void {}
        };
        var counter = CountVisitor{ .most = @max(most, options.typos_below) };
        return self.visitMatching(arena, query, options, memo, &counter);
    }

    /// How many documents are on any of `found`, when nearly all are on the lists of one entry.
    /// Those share no document and say how long they are, so they are read only next to the
    /// documents of the other lists, and next to those that are deleted. It may stop at `most`.
    /// Null when that would read about as much as counting them all does.
    fn countMostlyOne(self: *const Segment, arena: Allocator, found: []const Source, deleted: ?Allow, most: usize, stop: ?*Stop) !?usize {
        var all: u64 = 0;
        var entry: u32 = 0;
        var in_entry: u64 = 0;
        var first: usize = 0;
        while (first < found.len) {
            var docs: u64 = 0;
            var end = first;
            while (end < found.len and found[end].entry == found[first].entry) : (end += 1) docs += postings.Iterator.init(found[end].list).len();
            if (docs > in_entry) {
                in_entry = docs;
                entry = found[first].entry;
            }
            all += docs;
            first = end;
        }
        const gone: u64 = if (deleted) |it| it.deleted_count else 0;
        if (all == in_entry and gone == 0) return @intCast(all);
        if (in_entry -| gone >= most) return @intCast(in_entry - gone);
        if ((all - in_entry + gone) * 64 > in_entry) return null;

        const main = try arena.alloc(postings.Iterator, found.len);
        const others = try arena.alloc(postings.Iterator, found.len);
        var mains: usize = 0;
        var other_count: usize = 0;
        for (found) |source| {
            const into = if (source.entry == entry) &main[mains] else &others[other_count];
            into.* = postings.Iterator.init(source.list);
            if (source.entry == entry) mains += 1 else other_count += 1;
        }
        var total = in_entry;
        var near: [1024]u64 = undefined;
        var also: [1024]u64 = undefined;
        var there: [1024]u64 = undefined;
        var base: u32 = 0;
        while (base < self.doc_count) : (base +|= 65536) {
            if (stop) |it| if (base > 0 and it.look()) return null;
            const end: u32 = @min(self.doc_count, base + 65536);
            const len: usize = (@as(usize, end - base) + 63) / 64;
            @memset(also[0..len], 0);
            for (others[0..other_count]) |*list| list.orWindow(base, end, &also);
            @memset(near[0..len], std.math.maxInt(u64));
            if (deleted) |it| if (it.deleted_count > 0) maskDeletedWindow(near[0..len], base, it.deleted_bits, it.deleted_offset);
            // `near` is now what is left: turned about it is what is deleted, with the others.
            var any: u64 = 0;
            for (near[0..len], also[0..len]) |*word, other| {
                const left = word.*;
                word.* = ~left | other;
                any |= word.*;
            }
            if (end - base < len * 64) near[len - 1] &= @as(u64, std.math.maxInt(u64)) >> @intCast(len * 64 - (end - base));
            if (any == 0) continue;
            // They are few to a block: looked for one by one, for that is less than putting
            // all of a block down as bits.
            for (near[0..len], also[0..len], there[0..len], 0..) |wanted, *other, *on_main, at| {
                var left = wanted;
                on_main.* = 0;
                while (left != 0) : (left &= left - 1) {
                    const doc = base + @as(u32, @intCast(at * 64 + @ctz(left)));
                    for (main[0..mains]) |*list| if (list.advance(doc) == doc) {
                        on_main.* |= left & (~left + 1);
                        break;
                    };
                }
                other.* &= ~on_main.*;
            }
            if (deleted) |it| if (it.deleted_count > 0) {
                maskDeletedWindow(also[0..len], base, it.deleted_bits, it.deleted_offset);
                // Those of the entry that are deleted, less than all that `there` has.
                var before: usize = 0;
                for (there[0..len]) |word| before += @popCount(word);
                maskDeletedWindow(there[0..len], base, it.deleted_bits, it.deleted_offset);
                for (there[0..len]) |word| before -= @popCount(word);
                total -= before;
            };
            for (also[0..len]) |word| total += @popCount(word);
        }
        return @intCast(total);
    }

    /// Estimates per-word document frequencies in this segment for each prepared query word
    /// (as typed, taking the max across searched fields to avoid multi-field over-counting).
    /// Returns null when the query prepares to nothing.
    fn countWords(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, counts: *?[]WordCounts) !void {
        const ready = (try self.prepare(arena, query, options)) orelse return;
        var searcher = Searcher{
            .arena = arena,
            .doc_count = self.doc_count,
            .fields = ready.fields,
            .words = ready.words,
            .limit = 1,
            .rules = options.rules,
            .tuning = options.tuning,
            .synonyms = options.synonyms,
            .infix = options.infix,
            .infix_modes = options.infix_modes,
            .field_typos = options.field_typos,
            .field_prefix = options.field_prefix,
        };
        if (counts.* == null) {
            counts.* = try arena.alloc(WordCounts, ready.words.len);
            @memset(counts.*.?, .{});
        }
        if (counts.*.?.len != ready.words.len) return;
        for (ready.words, counts.*.?) |w, *slot| slot.add(try searcher.sources(w, .without_typos));
    }

    /// Counts up to `target` documents matching the query's stage as typed, without scoring.
    /// Used by multi-segment `wayFor` to decide whether typos are needed.
    pub fn countAsTypedUpTo(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions, target: usize) !usize {
        if (target == 0) return 0;
        const ready = (try self.prepare(arena, query, options)) orelse return 0;
        if (options.allow) |allow| {
            for (allow.required) |group| {
                if (group.len == 0) return 0;
            }
        }
        if (ready.has_phrases or ready.excluded.len > 0) {
            // Lists alone do not say which documents those are: a search does.
            const kept = if (options.stage) |stage| switch (stage.part) {
                .all => true,
                .first => |kept| kept > 0 and kept < ready.words.len,
                .without => |left_out| ready.words.len > 1 and left_out < ready.words.len,
                .subset => |indices| indices.len > 0 and indices.len < ready.words.len,
                .one_out => false,
            } else false;
            if (!kept) return 0;
            var whole = options;
            whole.limit = target;
            whole.max_score_key = std.math.maxInt(u64);
            return (try self.search(arena, query, whole)).docs.len;
        }
        var words: []const Word = ready.words;
        if (options.stage) |stage| switch (stage.part) {
            .all => {},
            .first => |kept| {
                if (kept == 0 or kept >= words.len) return 0;
                words = words[0..kept];
            },
            .without => |left_out| {
                if (words.len <= 1 or left_out >= words.len) return 0;
                const rest = try arena.alloc(Word, words.len - 1);
                @memcpy(rest[0..left_out], words[0..left_out]);
                @memcpy(rest[left_out..], words[left_out + 1 ..]);
                words = rest;
            },
            .one_out => return 0,
            .subset => |indices| {
                if (indices.len == 0 or indices.len >= words.len) return 0;
                const sub = try arena.alloc(Word, indices.len);
                for (indices, 0..) |orig, i| {
                    if (orig >= words.len) return 0;
                    sub[i] = words[orig];
                }
                words = sub;
            },
        };

        var searcher = Searcher{ .arena = arena, .fields = ready.fields, .words = @constCast(words), .limit = target, .rules = options.rules, .allow = options.allow, .tuning = options.tuning, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
        const found = try arena.alloc([]const Source, words.len);
        for (found, words) |*slot, word| {
            slot.* = try searcher.sources(word, .without_typos);
            if (slot.len == 0) return 0;
        }

        if (found.len == 1 and options.allow == null and (found[0].len == 1 or (ready.fields.len == 1 and !words[0].as_prefix and options.synonyms == null and !hasInfix(options, .always)))) {
            var total: usize = 0;
            for (found[0]) |src| total += postings.Iterator.init(src.list).len();
            return @min(target, total);
        }

        var main = try Intersection.init(arena, found, null, false);
        var fewest: u64 = std.math.maxInt(u64);
        for (main.unions) |word_union| fewest = @min(fewest, word_union.cost);
        const narrow = (try searcher.narrowing(arena, fewest)) orelse return 0;
        if (narrow.len > 0) {
            const together = try arena.alloc(Union, main.unions.len + narrow.len);
            @memcpy(together[0..main.unions.len], main.unions);
            @memcpy(together[main.unions.len..], narrow);
            main = try Intersection.of(arena, together);
        }
        main.allow = options.allow;
        main.stop = options.stop;
        var count: usize = 0;
        var doc = main.advance(0);
        while (doc != postings.no_more and count < target) : (doc = main.advance(doc + 1)) {
            count += 1;
        }
        return count;
    }

    pub fn search(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !SearchResult {
        var memo = Memo{};
        return self.searchWithMemo(arena, query, options, &memo);
    }

    pub fn searchWithMemo(self: *const Segment, arena: Allocator, query: []const u8, raw_options: SearchOptions, memo: *Memo) !SearchResult {
        const none = SearchResult{ .docs = &.{}, .scores = &.{}, .exhaustive = true };
        const prepared = try self.prepare(arena, query, raw_options);
        if (raw_options.limit == 0) return .{ .docs = &.{}, .scores = &.{}, .exhaustive = false };
        const ready = prepared orelse return none;
        const searched = ready.fields;
        const all = ready.words;

        var options = raw_options;
        const ExcludeGate = struct {
            excluded_bits: []const u64,
            inner: ?Allow,

            fn passes(ctx: *const anyopaque, doc: u32) bool {
                const g: *const @This() = @ptrCast(@alignCast(ctx));
                const w = doc >> 6;
                if (w < g.excluded_bits.len and ((g.excluded_bits[w] >> @truncate(doc)) & 1) != 0) return false;
                return if (g.inner) |in| in.passes(in.context, doc) else true;
            }
        };
        var exclude_gate: ExcludeGate = undefined;
        if (ready.excluded.len > 0 and self.doc_count > 0) {
            const words_n = (self.doc_count + 63) / 64;
            const bits = try arena.alloc(u64, words_n);
            @memset(bits, 0);
            var probe = Searcher{
                .arena = arena,
                .doc_count = self.doc_count,
                .fields = searched,
                .words = ready.excluded,
                .limit = 1,
                .rules = options.rules,
                .tuning = options.tuning,
                .synonyms = options.synonyms,
                .infix = options.infix,
                .infix_modes = options.infix_modes,
                .field_typos = options.field_typos,
                .field_prefix = options.field_prefix,
            };
            var any_excluded = false;
            var next_excluded: usize = 0;
            while (next_excluded < ready.excluded.len) {
                const at = next_excluded;
                const ew = ready.excluded[at];
                next_excluded += 1;
                if (ew.phrase_group != 0) {
                    while (next_excluded < ready.excluded.len and ready.excluded[next_excluded].phrase_group == ew.phrase_group) next_excluded += 1;
                }
                if (next_excluded - at > 1) {
                    // Only the documents with these words next to each other.
                    var phrase = probe;
                    phrase.words = ready.excluded[at..next_excluded];
                    phrase.has_phrases = true;
                    phrase.limit = std.math.maxInt(usize);
                    phrase.stop = options.stop;
                    for ((try phrase.run(.without_typos)).docs) |d| {
                        bits[d >> 6] |= @as(u64, 1) << @truncate(d);
                        any_excluded = true;
                    }
                    continue;
                }
                const srcs = try probe.sources(ew, .without_typos);
                for (srcs) |src| {
                    var it = postings.Iterator.init(src.list);
                    while (it.nextBlock()) |blk| {
                        for (blk) |d| {
                            if (d < self.doc_count) {
                                bits[d >> 6] |= @as(u64, 1) << @truncate(d);
                                any_excluded = true;
                            }
                        }
                    }
                }
            }
            if (any_excluded) {
                exclude_gate = .{ .excluded_bits = bits, .inner = options.allow };
                if (options.allow) |in| {
                    options.allow = .{
                        .context = &exclude_gate,
                        .passes = ExcludeGate.passes,
                        .required = in.required,
                        .required_exact = false,
                        .excluded = &.{},
                        .fast_filter = null,
                        .deleted_bits = in.deleted_bits,
                        .deleted_offset = in.deleted_offset,
                        .deleted_count = in.deleted_count,
                        .only_deleted = false,
                    };
                } else {
                    options.allow = .{
                        .context = &exclude_gate,
                        .passes = ExcludeGate.passes,
                    };
                }
            }
        }
        if (options.stage) |stage| switch (stage.part) {
            .all => return searchWay(arena, self.doc_count, searched, all, options, memo, stage.ways[0]),
            .first => |kept| {
                std.debug.assert(kept > 0 and kept < all.len);
                var sub_opts = options;
                if (sub_opts.corpus_dfs.len >= kept) sub_opts.corpus_dfs = sub_opts.corpus_dfs[0..kept];
                const result = try searchWay(arena, self.doc_count, searched, all[0..kept], sub_opts, memo, stage.ways[0]);
                for (result.scores) |*score| score.missing += @intCast(all.len - kept);
                return result;
            },
            .without => |left_out| {
                std.debug.assert(all.len > 1 and left_out < all.len);
                const rest = try arena.alloc(Word, all.len - 1);
                @memcpy(rest[0..left_out], all[0..left_out]);
                @memcpy(rest[left_out..], all[left_out + 1 ..]);
                var sub_opts = options;
                if (sub_opts.corpus_dfs.len == all.len) {
                    const sub_dfs = try arena.alloc(u64, all.len - 1);
                    @memcpy(sub_dfs[0..left_out], sub_opts.corpus_dfs[0..left_out]);
                    @memcpy(sub_dfs[left_out..], sub_opts.corpus_dfs[left_out + 1 ..]);
                    sub_opts.corpus_dfs = sub_dfs;
                }
                const result = try searchWay(arena, self.doc_count, searched, rest, sub_opts, memo, stage.ways[0]);
                for (result.scores) |*score| score.missing += 1;
                return result;
            },
            .subset => |indices| {
                std.debug.assert(indices.len > 0 and indices.len < all.len);
                const sub = try arena.alloc(Word, indices.len);
                for (indices, 0..) |orig, i| sub[i] = all[orig];
                var sub_opts = options;
                if (sub_opts.corpus_dfs.len == all.len) {
                    const sub_dfs = try arena.alloc(u64, indices.len);
                    for (indices, 0..) |orig, i| sub_dfs[i] = sub_opts.corpus_dfs[orig];
                    sub_opts.corpus_dfs = sub_dfs;
                }
                const result = try searchWay(arena, self.doc_count, searched, sub, sub_opts, memo, stage.ways[0]);
                for (result.scores) |*score| score.missing += @intCast(all.len - indices.len);
                return result;
            },
            .one_out => {
                std.debug.assert(all.len > 1 and stage.ways.len == all.len);
                var found: std.ArrayList(Found) = .empty;
                var complete = true;
                for (0..all.len) |left_out| {
                    const rest = try arena.alloc(Word, all.len - 1);
                    @memcpy(rest[0..left_out], all[0..left_out]);
                    @memcpy(rest[left_out..], all[left_out + 1 ..]);
                    var sub_opts = options;
                    if (sub_opts.corpus_dfs.len == all.len) {
                        const sub_dfs = try arena.alloc(u64, all.len - 1);
                        @memcpy(sub_dfs[0..left_out], sub_opts.corpus_dfs[0..left_out]);
                        @memcpy(sub_dfs[left_out..], sub_opts.corpus_dfs[left_out + 1 ..]);
                        sub_opts.corpus_dfs = sub_dfs;
                    }
                    const result = try searchWay(arena, self.doc_count, searched, rest, sub_opts, memo, stage.ways[left_out]);
                    for (result.docs, result.scores) |doc, score| {
                        var charged = score;
                        charged.missing += 1;
                        try found.append(arena, .{ .key = charged.keyBy(options.rules), .doc = doc, .score = charged });
                    }
                    complete = complete and result.exhaustive;
                }
                if (found.items.len == 0) return none;
                return bestOf(arena, found.items, options.limit, complete, .of(options));
            },
        };
        const whole = try searchWords(arena, self.doc_count, searched, all, options, memo, .not_tried);
        if (whole.docs.len > 0) return whole;
        if (hasInfix(options, .fallback)) {
            if (options.stop) |stop| if (stop.look()) return whole;
            const promoted = try promoteInfixFallback(arena, options);
            var infix_memo = Memo{};
            const infix_whole = try searchWords(arena, self.doc_count, searched, all, promoted, &infix_memo, .not_tried);
            if (infix_whole.docs.len > 0) return infix_whole;
        }
        if (all.len == 1 or !options.drop_words or ready.has_phrases) return whole;
        if (options.stop) |stop| if (stop.look()) return whole;

        // Nothing has every word. First try leaving out any one of them.
        var found: std.ArrayList(Found) = .empty;
        var complete = true;
        if (options.drop_any) for (0..all.len) |left_out| {
            const rest = try arena.alloc(Word, all.len - 1);
            @memcpy(rest[0..left_out], all[0..left_out]);
            @memcpy(rest[left_out..], all[left_out + 1 ..]);
            const result = try searchWords(arena, self.doc_count, searched, rest, options, memo, .not_tried);
            for (result.docs, result.scores) |doc, score| {
                var charged = score;
                charged.missing += 1;
                try found.append(arena, .{ .key = charged.keyBy(options.rules), .doc = doc, .score = charged });
            }
            complete = complete and result.exhaustive;
        };
        if (found.items.len > 0) return bestOf(arena, found.items, options.limit, complete, .of(options));

        // When BM25 is enabled, drop highest-DF (most common) or unmatched (0-DF) words first
        // so rare informative tokens are preserved over common stop-words.
        var drop_order: ?[]usize = null;
        if (options.bm25 and all.len > 2) {
            var probe = Searcher{ .arena = arena, .doc_count = self.doc_count, .fields = searched, .words = all, .limit = 1, .rules = options.rules, .tuning = options.tuning, .memo = memo, .synonyms = options.synonyms, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix };
            const dfs = try arena.alloc(u64, all.len);
            const idx = try arena.alloc(usize, all.len);
            for (all, 0..) |w, i| {
                idx[i] = i;
                const srcs = try probe.sources(w, .without_typos);
                const df = estimateWordDf(srcs);
                // Zero-DF words match nothing as typed, so drop them first (rank as maxInt).
                dfs[i] = if (df == 0) std.math.maxInt(u64) else df;
            }
            std.sort.pdq(usize, idx, dfs, struct {
                fn lt(d: []const u64, a: usize, b: usize) bool {
                    if (d[a] != d[b]) return d[a] < d[b];
                    return a < b;
                }
            }.lt);
            drop_order = idx;
        }

        // Then leave out more and more words. A word that was typed in full stays a
        // whole word: only the last word typed can be the start of one.
        var kept = if (options.drop_any) all.len - 1 else all.len;
        while (kept > 1) {
            if (options.stop) |stop| if (stop.look()) return none;
            kept -= 1;
            const subset: []const Word = if (drop_order) |ord| blk: {
                const keep_idx = try arena.dupe(usize, ord[0..kept]);
                std.sort.pdq(usize, keep_idx, {}, std.sort.asc(usize));
                const sub = try arena.alloc(Word, kept);
                for (keep_idx, 0..) |orig, i| sub[i] = all[orig];
                break :blk sub;
            } else all[0..kept];
            const result = try searchWords(arena, self.doc_count, searched, subset, options, memo, .not_tried);
            if (result.docs.len == 0 and kept > 1) continue;
            for (result.scores) |*score| score.missing += @intCast(all.len - kept);
            return result;
        }
        return none;
    }

    /// Explains how a specific `doc` matches `query` in this segment, returning per-word
    /// DF, IDF, TF, typos, matched field, exactness, and BM25F contribution (or null if unmatched).
    pub fn explain(self: *const Segment, arena: Allocator, query: []const u8, doc: u32, options: SearchOptions) !?DocExplain {
        if (doc >= self.doc_count) return null;
        const ready = (try self.prepare(arena, query, options)) orelse return null;
        const n = ready.words.len;
        var searcher = Searcher{
            .arena = arena,
            .doc_count = self.doc_count,
            .fields = ready.fields,
            .words = ready.words,
            .limit = 1,
            .rules = options.rules,
            .tuning = options.tuning,
            .synonyms = options.synonyms,
            .infix = options.infix,
            .infix_modes = options.infix_modes,
            .field_typos = options.field_typos,
            .field_prefix = options.field_prefix,
            .has_phrases = ready.has_phrases,
            .bm25 = options.bm25,
            .field_weights = options.field_weights,
            .corpus_docs = options.corpus_docs,
            .corpus_dfs = options.corpus_dfs,
        };
        const found = try arena.alloc([]const Source, n);
        for (found, ready.words) |*slot, word| {
            slot.* = try searcher.sources(word, .all);
            if (slot.len == 0) return null;
        }
        var main = try Intersection.init(arena, found, null, false);
        for (main.unions[0..n]) |*u| {
            if (u.advance(doc) != doc) return null;
        }
        const repeats = try arena.alloc(u8, n);
        for (repeats, 0..) |*repeat, w| {
            repeat.* = 0;
            for (ready.words[0..w]) |earlier| repeat.* += @intFromBool(repeatsWord(ready.words[w], earlier));
        }
        var scorer = try Scorer.init(arena, main.unions[0..n], repeats);
        scorer.rules = options.rules;
        scorer.field_weights = options.field_weights;
        const idfs = try computeIdf(arena, self.doc_count, found, options.corpus_docs, options.corpus_dfs);
        if (options.bm25) scorer.idf = idfs;
        const sc = try scorer.score(doc);
        if (ready.has_phrases and !try scorer.matchesPhrases(ready.words)) return null;

        const word_explains = try arena.alloc(WordExplain, n);
        var bm25_total: f64 = 0;
        for (0..n) |w| {
            const word_union = &main.unions[w];
            var tf: usize = 0;
            var weighted_tf: f64 = 0;
            var best_rank: u8 = 0;
            var best_typos: u8 = 255;
            var best_exact = false;
            for (scorer.matches[w].items) |idx| {
                const src = word_union.sources[idx];
                const f = word_union.lists[idx].freq();
                tf += f;
                const fw: f64 = if (src.rank < options.field_weights.len) @max(0.0, @as(f64, options.field_weights[src.rank])) else 1.0;
                weighted_tf += @as(f64, @floatFromInt(f)) * fw;
                if (src.typos < best_typos or (src.typos == best_typos and src.rank < best_rank)) {
                    best_typos = src.typos;
                    best_rank = src.rank;
                    best_exact = src.exact;
                }
            }
            const eff_tf = if (weighted_tf > 0) weighted_tf else @as(f64, @floatFromInt(@max(tf, 1)));
            const bm25_w = @as(f64, idfs[w]) * (eff_tf * 2.2) / (eff_tf + 1.2);
            bm25_total += bm25_w;
            const df: u64 = if (options.corpus_docs > 0 and w < options.corpus_dfs.len)
                options.corpus_dfs[w]
            else
                estimateWordDf(found[w]);
            word_explains[w] = .{
                .word = ready.words[w].text,
                .field = if (best_rank < ready.fields.len) ready.fields[best_rank].name else "",
                .df = df,
                .idf = idfs[w],
                .tf = tf,
                .typos = if (best_typos == 255) 0 else best_typos,
                .exact = best_exact,
                .bm25 = bm25_w,
            };
        }
        return .{
            .doc = doc,
            .score = sc,
            .score_key = sc.keyBy(options.rules),
            .bm25_total = bm25_total,
            .words = word_explains,
        };
    }
};

const HitOrder = struct {
    tie: ?Tie = null,
    newest_first: bool = false,
    /// The part of a score's key that is asked before `tie`.
    mask: u64 = std.math.maxInt(u64),

    fn of(options: anytype) HitOrder {
        return .{
            .tie = options.tie,
            .newest_first = options.newest_first,
            .mask = if (options.first_rules) |count| Score.maskOfFirst(options.rules, count) else std.math.maxInt(u64),
        };
    }

    inline fn docBefore(self: HitOrder, a: u32, b: u32) bool {
        if (self.tie != null) return a != b and Tie.first(self.tie, a, b);
        return if (self.newest_first) a > b else a < b;
    }

    /// Whether the document `a`, whose score has the key `a_key`, comes before `b`.
    inline fn before(self: HitOrder, a_key: u64, a: u32, b_key: u64, b: u32) bool {
        if (self.mask == std.math.maxInt(u64)) {
            if (a_key != b_key) return a_key < b_key;
            return self.docBefore(a, b);
        }
        if ((a_key ^ b_key) & self.mask != 0) return a_key < b_key;
        if (a != b) switch (self.tie.?.order.?(self.tie.?.context, a, b)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
        if (a_key != b_key) return a_key < b_key;
        return if (self.newest_first) a > b else a < b;
    }
};

/// Sorts what is mostly in order already: each way a query was searched gives its documents best
/// first, so `found` is as many ordered runs as there were ways.
fn sortRuns(arena: Allocator, found: []Found, order: HitOrder) !void {
    var ends: [16]usize = undefined;
    var runs: usize = 0;
    for (1..found.len + 1) |i| {
        if (i < found.len and !Found.before(order, found[i], found[i - 1])) continue;
        if (runs == ends.len) return std.sort.pdq(Found, found, order, Found.before);
        ends[runs] = i;
        runs += 1;
    }
    if (runs < 2) return;
    if (found.len < 64) return std.sort.pdq(Found, found, order, Found.before);
    var from = found;
    var to = try arena.alloc(Found, found.len);
    while (runs > 1) {
        // Each two neighbours into one.
        var first: usize = 0;
        var made: usize = 0;
        var run: usize = 0;
        while (run < runs) : (run += 2) {
            const middle = ends[run];
            const end = if (run + 1 < runs) ends[run + 1] else middle;
            var a = first;
            var b = middle;
            for (to[first..end]) |*slot| {
                const second = a == middle or (b < end and Found.before(order, from[b], from[a]));
                slot.* = from[if (second) b else a];
                if (second) b += 1 else a += 1;
            }
            ends[made] = end;
            made += 1;
            first = end;
        }
        runs = made;
        std.mem.swap([]Found, &from, &to);
    }
    if (from.ptr != found.ptr) @memcpy(found, from);
}

/// The best `limit` of `found`, where a document found more than one way keeps its best score.
fn bestOf(arena: Allocator, found: []Found, limit: usize, complete: bool, order: HitOrder) !SearchResult {
    try sortRuns(arena, found, order);
    var last: u32 = 0;
    for (found) |hit| last = @max(last, hit.doc);
    // A bit for each document when that is less than a table of the ones found.
    const dense = found.len >= last / 64;
    const bits = try arena.alloc(u64, if (dense) @as(usize, last) / 64 + 1 else 0);
    @memset(bits, 0);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const most = @min(limit, found.len);
    if (!dense) try seen.ensureTotalCapacity(arena, @intCast(most));
    var docs = try std.ArrayList(u32).initCapacity(arena, most);
    var scores = try std.ArrayList(Score).initCapacity(arena, most);
    var more = false;
    for (found) |hit| {
        const bit = @as(u64, 1) << @intCast(hit.doc % 64);
        if (if (dense) bits[hit.doc / 64] & bit != 0 else seen.contains(hit.doc)) continue;
        if (docs.items.len == limit) {
            more = true;
            break;
        }
        if (dense) bits[hit.doc / 64] |= bit else seen.putAssumeCapacity(hit.doc, {});
        docs.appendAssumeCapacity(hit.doc);
        scores.appendAssumeCapacity(hit.score);
    }
    return .{ .docs = docs.items, .scores = scores.items, .exhaustive = complete and !more };
}

fn wordsHavePhrases(words: []const Word) bool {
    for (1..words.len) |i| {
        if (words[i].phrase_group != 0 and words[i].phrase_group == words[i - 1].phrase_group) return true;
    }
    return false;
}

/// The best documents for these words, looked for one way and no other.
fn searchWay(arena: Allocator, doc_count: u32, fields: []const *const Segment.Field, words: []const Word, options: SearchOptions, memo: *Memo, way: Way) !SearchResult {
    switch (way) {
        .every_way => {
            var forced = options;
            // Whoever chose this way has seen that too few match as typed, in all segments
            // together: fewer than the limit, so the other ways are looked at here too, and
            // as typed is not tried again by itself.
            forced.typos_below = std.math.maxInt(usize);
            return searchWords(arena, doc_count, fields, words, forced, memo, .too_few);
        },
        .as_typed => {
            var searcher = Searcher{ .arena = arena, .doc_count = doc_count, .fields = fields, .words = words, .limit = options.limit, .rules = options.rules, .allow = options.allow, .tuning = options.tuning, .memo = memo, .stop = options.stop, .synonyms = options.synonyms, .tie = options.tie, .first_rules = options.first_rules, .newest_first = options.newest_first, .known_matches = options.known_matches, .max_score_key = options.max_score_key, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix, .has_phrases = wordsHavePhrases(words), .bm25 = options.bm25, .field_weights = options.field_weights, .corpus_docs = options.corpus_docs, .corpus_dfs = options.corpus_dfs };
            const typed = try searcher.run(.without_typos);
            const cut = if (options.stop) |stop| stop.hit else false;
            return .{ .docs = typed.docs, .scores = typed.scores, .exhaustive = !cut and typed.finished and typed.matched <= options.limit };
        },
    }
}

/// The best documents for these words: as typed when enough match that way, and otherwise with
/// typos, and with a space taken out or put in.
fn searchWords(arena: Allocator, doc_count: u32, fields: []const *const Segment.Field, words: []const Word, options: SearchOptions, memo: *Memo, as_typed: enum { not_tried, too_few }) !SearchResult {
    const has_phrases = wordsHavePhrases(words);
    var any_typos = false;
    for (words) |word| any_typos = any_typos or word.typos > 0;
    const allow_split_join = options.split_join and !has_phrases;
    const more_ways = any_typos or allow_split_join;

    var searcher = Searcher{ .arena = arena, .doc_count = doc_count, .fields = fields, .words = words, .limit = options.limit, .rules = options.rules, .allow = options.allow, .tuning = options.tuning, .memo = memo, .stop = options.stop, .synonyms = options.synonyms, .tie = options.tie, .first_rules = options.first_rules, .newest_first = options.newest_first, .known_matches = options.known_matches, .max_score_key = options.max_score_key, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix, .has_phrases = has_phrases, .bm25 = options.bm25, .field_weights = options.field_weights, .corpus_docs = options.corpus_docs, .corpus_dfs = options.corpus_dfs };
    var typed: ?Searcher.Pass = null;
    // Looking with typos finds what matches as typed as well.
    if (as_typed == .not_tried or !any_typos) {
        var counting = searcher;
        const pass = try searcher.run(.without_typos);
        var cut = if (options.stop) |stop| stop.hit else false;
        var enough = !more_ways or pass.matched >= options.typos_below;
        // A search that stopped when the page was full has not seen how many match: one for
        // as many as it takes does. No count is enough when there are fewer documents.
        if (!enough and !pass.finished and !cut and options.typos_below <= doc_count) {
            counting.limit = options.typos_below;
            counting.max_score_key = std.math.maxInt(u64);
            counting.tie = null;
            counting.first_rules = null;
            enough = (try counting.run(.without_typos)).matched >= options.typos_below;
            cut = if (options.stop) |stop| stop.hit else false;
        }
        if (enough or cut) {
            return .{
                .docs = pass.docs,
                .scores = pass.scores,
                .exhaustive = !cut and enough and pass.finished and pass.matched <= options.limit,
            };
        }
        typed = pass;
    }

    var found: std.ArrayList(Found) = .empty;
    var complete = true;
    const main = if (any_typos) try searcher.run(.all) else typed.?;
    complete = try appendPass(arena, &found, main, 0, options) and complete;
    if (options.stop) |stop| if (stop.hit) return bestOf(arena, found.items, options.limit, false, .of(options));

    if (allow_split_join) {
        const n = words.len;
        // Two neighbours written as one word.
        for (0..n -| 1) |i| {
            if (words[i].alone() or words[i + 1].alone() or words[i].field_mask != words[i + 1].field_mask) continue;
            const text = try std.mem.concat(arena, u8, &.{ words[i].text, words[i + 1].text });
            if (text.len > analysis.max_token_len) continue;
            const joined = Word{ .text = text, .chars = words[i].chars + words[i + 1].chars, .typos = 0, .as_prefix = words[i + 1].as_prefix, .field_mask = words[i].field_mask };
            if (!known(fields, joined, options)) continue;
            const other = try arena.alloc(Word, n - 1);
            @memcpy(other[0..i], words[0..i]);
            other[i] = joined;
            @memcpy(other[i + 1 ..], words[i + 2 ..]);
            complete = try otherWay(arena, doc_count, fields, other, options, &found, memo) and complete;
        }
        // One word written as two.
        if (n < max_query_words) for (words, 0..) |word, i| {
            if (word.alone()) continue;
            var at: usize = 0;
            var chars: usize = 0;
            while (true) {
                at += std.unicode.utf8ByteSequenceLength(word.text[at]) catch 1;
                chars += 1;
                if (at >= word.text.len) break;
                const left = Word{ .text = word.text[0..at], .chars = chars, .typos = 0, .field_mask = word.field_mask };
                const right = Word{ .text = word.text[at..], .chars = word.chars -| chars, .typos = 0, .as_prefix = word.as_prefix, .field_mask = word.field_mask };
                if (!known(fields, left, options) or !known(fields, right, options)) continue;
                const other = try arena.alloc(Word, n + 1);
                @memcpy(other[0..i], words[0..i]);
                other[i] = left;
                other[i + 1] = right;
                @memcpy(other[i + 2 ..], words[i + 1 ..]);
                complete = try otherWay(arena, doc_count, fields, other, options, &found, memo) and complete;
            }
        };
    }

    return bestOf(arena, found.items, options.limit, complete, .of(options));
}

/// Whether `word` asks again for what `earlier` already asked for: the same word, or the start
/// of it while it is still being typed.
fn repeatsWord(word: Word, earlier: Word) bool {
    return if (word.as_prefix) std.mem.startsWith(u8, earlier.text, word.text) else std.mem.eql(u8, earlier.text, word.text);
}

const Found = struct {
    key: u64,
    doc: u32,
    score: Score,

    fn before(order: HitOrder, a: Found, b: Found) bool {
        return order.before(a.key, a.doc, b.key, b.doc);
    }
};

/// Adds a pass's documents, each with `typos` more. Returns whether the pass held every
/// document it matched.
fn appendPass(arena: Allocator, found: *std.ArrayList(Found), pass: Searcher.Pass, typos: u8, options: SearchOptions) !bool {
    for (pass.docs, pass.scores) |doc, score| {
        var charged = score;
        charged.typos +|= typos;
        try found.append(arena, .{ .key = charged.keyBy(options.rules), .doc = doc, .score = charged });
    }
    const cut = if (options.stop) |stop| stop.hit else false;
    return !cut and pass.finished and pass.matched <= options.limit;
}

/// Searches the query written another way, with every word as typed, and charges one typo.
fn otherWay(arena: Allocator, doc_count: u32, fields: []const *const Segment.Field, words: []Word, options: SearchOptions, found: *std.ArrayList(Found), memo: *Memo) !bool {
    for (words) |*word| word.typos = 0;
    var searcher = Searcher{ .arena = arena, .doc_count = doc_count, .fields = fields, .words = words, .limit = options.limit, .rules = options.rules, .allow = options.allow, .tuning = options.tuning, .memo = memo, .stop = options.stop, .synonyms = options.synonyms, .tie = options.tie, .first_rules = options.first_rules, .newest_first = options.newest_first, .known_matches = options.known_matches, .infix = options.infix, .infix_modes = options.infix_modes, .field_typos = options.field_typos, .field_prefix = options.field_prefix, .bm25 = options.bm25, .field_weights = options.field_weights, .corpus_docs = options.corpus_docs, .corpus_dfs = options.corpus_dfs };
    return appendPass(arena, found, try searcher.run(.without_typos), 1, options);
}

/// Whether any searched field has a term this word can match as typed.
fn known(fields: []const *const Segment.Field, word: Word, options: SearchOptions) bool {
    for (fields, 0..) |candidate, i| {
        if (word.field_mask != 0 and word.field_mask & (@as(u64, 1) << @intCast(i)) == 0) continue;
        if (candidate.dictionary.get(word.text) != null) return true;
        if (word.as_prefix and (i >= options.field_prefix.len or options.field_prefix[i])) {
            for (word.unfinished) |whole| if (candidate.dictionary.get(whole) != null) return true;
            if (word.chars <= 2) {
                if (candidate.prefixes.get(word.text) != null) return true;
            } else {
                const automaton = fst.Prefix{ .prefix = word.text };
                var stream = candidate.dictionary.search(&automaton);
                if (stream.next() != null) return true;
            }
        }
        const mode: Infix = if (options.infix_modes.len > 0)
            (if (i < options.infix_modes.len) options.infix_modes[i] else .off)
        else
            options.infix;
        if (mode == .always and word.text.len > 0) {
            const sub = fst.Substring.init(word.text);
            var stream = candidate.dictionary.search(&sub);
            if (stream.next() != null) return true;
        }
    }
    return false;
}

/// A query as typed: see `Segment.typed`.
pub const Typed = struct {
    found: []const []const Source,
    /// At most how many documents the rarest word is in.
    fewest: u64,
    /// With fewer matches than this, a search would not stop at the query as typed: it would
    /// look for typos, move a space, or leave a word out.
    enough: usize,

    pub const Reader = struct {
        unions: []Union,

        /// Whether the document matches. Ask about documents in rising order.
        pub fn has(self: *Reader, doc: u32) bool {
            for (self.unions) |*word| {
                if (word.advance(doc) != doc) return false;
            }
            return true;
        }
    };

    /// A fresh reader, at the first document.
    pub fn reader(self: *const Typed, arena: Allocator) !Reader {
        const unions = try arena.alloc(Union, self.found.len);
        for (unions, self.found) |*slot, sources| slot.* = try Union.init(arena, sources);
        return .{ .unions = unions };
    }
};

/// The lists each word of one query was found to match through. A query that matches nothing
/// is tried again in other ways, mostly with the same words: each is looked up once.
pub const Memo = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// The documents of long unions of lists, a bit each: see `Intersection.settle`.
    sets: std.ArrayList(Set) = .empty,
    /// What passes the filter, a bit each, once someone asked: null when it would not say.
    passing: ?struct { bits: ?[]const u64 } = null,

    const Set = struct {
        /// Where the lists start, in order: the same lists are the same documents.
        lists: []const usize,
        bits: []const u64,
    };

    /// The documents of a union, or null when time ran out.
    fn setOf(self: *Memo, arena: Allocator, doc_count: u32, sources: []const Source, stop: ?*Stop) !?[]const u64 {
        const lists = try keyOf(arena, sources);
        if (self.find(lists)) |bits| return bits;
        const window = 65536;
        const bits = try arena.alloc(u64, std.mem.alignForward(usize, @as(usize, doc_count), window) / 64);
        @memset(bits, 0);
        const iterators = try arena.alloc(postings.Iterator, sources.len);
        for (iterators, sources) |*it, source| it.* = postings.Iterator.init(source.list);
        var base: usize = 0;
        while (base < doc_count) : (base += window) {
            if (stop) |it| if (it.look()) return null;
            const end: u32 = @intCast(@min(doc_count, base + window));
            for (iterators) |*it| it.orWindow(@intCast(base), end, bits[base / 64 ..][0 .. window / 64]);
        }
        try self.sets.append(arena, .{ .lists = lists, .bits = bits });
        return bits;
    }

    fn keyOf(arena: Allocator, sources: []const Source) ![]usize {
        const lists = try arena.alloc(usize, sources.len);
        for (lists, sources) |*slot, source| slot.* = @intFromPtr(source.list.ptr);
        std.sort.pdq(usize, lists, {}, std.sort.asc(usize));
        return lists;
    }

    fn find(self: *const Memo, lists: []const usize) ?[]const u64 {
        for (self.sets.items) |set| if (std.mem.eql(usize, set.lists, lists)) return set.bits;
        return null;
    }

    const Entry = struct {
        text: []const u8,
        as_prefix: bool,
        typos: u8,
        which: Searcher.Which,
        field_mask: u64 = 0,
        wildcard: bool = false,
        found: []const Source,
    };
};

const Word = struct {
    text: []const u8,
    chars: usize,
    /// Typos this word may have.
    typos: u8,
    as_prefix: bool = false,
    /// Non-zero when this word belongs to a quoted phrase; adjacent words with the same
    /// non-zero `phrase_group` must appear consecutively in the same field (`pos[i+1] == pos[i]+1`
    /// or within `phrase_slop` extra tokens).
    phrase_group: u8 = 0,
    phrase_slop: u8 = 0,
    /// When non-zero, bit `i` restricts this word to `fields[i]`.
    field_mask: u64 = 0,
    /// True when `text` is a glob pattern (`*`/`?`) evaluated with `fst.Wildcard`.
    wildcard: bool = false,
    /// For a pattern that is a word with a question mark behind it: the word itself, which is
    /// found too, because that is how a question ends.
    asked: []const u8 = "",
    /// What the word may be once it is typed to its end, where that does not begin with
    /// `text`: "runnin" becomes "running", which is kept as "run".
    unfinished: []const []const u8 = &.{},

    /// Whether the word stands as it was written: a pattern, or in quotes. No space is taken
    /// out beside it or put into it.
    fn alone(self: Word) bool {
        return self.wildcard or self.phrase_group != 0;
    }
};

/// One posting list a word can match through, and what kind of match it is.
const Source = struct {
    list: []const u8,
    /// The field's place among the searched fields: 0 is the most important.
    rank: u8,
    typos: u8,
    exact: bool,
    /// How the term sits in its value in this list's documents: 0 whole, 1 at an end, 2 inside.
    edges: u8 = 0,
    /// The same for the lists of one entry, which share no document.
    entry: u32 = 0,

    /// What a document scores for a word it has only through this list.
    fn alone(self: Source) Score {
        return .{ .typos = self.typos, .proximity = 0, .inexact = @intFromBool(!self.exact), .edges = self.edges, .attribute = self.rank };
    }

    /// Orders the lists of one word best first, by the rules. Two lists of the same class
    /// score the same.
    fn class(self: Source, rules: [5]Rule) u64 {
        return self.alone().keyBy(rules);
    }

    fn better(rules: [5]Rule, a: Source, b: Source) bool {
        return a.class(rules) < b.class(rules);
    }
};

const Searcher = struct {
    arena: Allocator,
    doc_count: u32 = 0,
    fields: []const *const Segment.Field,
    words: []const Word,
    limit: usize,
    rules: [5]Rule = default_rules,
    allow: ?Allow = null,
    tuning: Tuning = .{},
    memo: ?*Memo = null,
    stop: ?*Stop = null,
    /// Words that count as another word.
    synonyms: ?Synonyms = null,
    tie: ?Tie = null,
    first_rules: ?u8 = null,
    newest_first: bool = false,
    known_matches: usize = 0,
    max_score_key: u64 = std.math.maxInt(u64),
    infix: Infix = .off,
    infix_modes: []const Infix = &.{},
    /// See `SearchOptions`.
    field_typos: []const u8 = &.{},
    field_prefix: []const bool = &.{},
    has_phrases: bool = false,
    bm25: bool = false,
    field_weights: []const f32 = &.{},
    corpus_docs: u64 = 0,
    corpus_dfs: []const u64 = &.{},

    inline fn typosFor(self: *const Searcher, field_idx: usize, typos: u8) u8 {
        return if (field_idx < self.field_typos.len) @min(typos, self.field_typos[field_idx]) else typos;
    }

    inline fn prefixFor(self: *const Searcher, field_idx: usize) bool {
        return field_idx >= self.field_prefix.len or self.field_prefix[field_idx];
    }

    inline fn infixFor(self: *const Searcher, field_idx: usize) Infix {
        if (self.infix_modes.len > 0) {
            return if (field_idx < self.infix_modes.len) self.infix_modes[field_idx] else .off;
        }
        return self.infix;
    }

    inline fn hasInfixAlways(self: *const Searcher) bool {
        if (self.infix_modes.len > 0) {
            for (self.infix_modes) |m| if (m == .always) return true;
            return false;
        }
        return self.infix == .always;
    }

    fn allows(self: *const Searcher, doc: u32) bool {
        const allow = self.allow orelse return true;
        return allow.passes(allow.context, doc);
    }

    /// A fresh union over the filter's smallest group of lists, when reading it beside lists
    /// of `beside` documents saves work: that is when it is the smaller. Otherwise none, and
    /// the filter is asked about each document instead, which it always is anyway. Null when
    /// nothing can pass.
    fn narrowing(self: *const Searcher, arena: Allocator, beside: u64) !?[]Union {
        const allow = self.allow orelse return &.{};
        const group = smallestGroup(allow.required) orelse return &.{};
        if (group.docs == 0) return null;
        if (group.docs >= beside) return &.{};
        return requiredUnions(arena, allow.required[group.at..][0..1]);
    }

    const Which = enum { without_typos, only_typos, all };

    /// Every posting list `word` can match through.
    fn sources(self: *Searcher, word: Word, which: Which) ![]Source {
        // Without typos allowed, a pass that asks for them finds what the pass without does.
        const typos = if (which == .without_typos) 0 else word.typos;
        const kind: Which = if (typos == 0 and which == .all) .without_typos else which;
        if (self.memo) |memo| {
            for (memo.entries.items) |entry| {
                if (entry.as_prefix == word.as_prefix and entry.typos == typos and entry.which == kind and entry.field_mask == word.field_mask and entry.wildcard == word.wildcard and std.mem.eql(u8, entry.text, word.text)) {
                    // A copy, because callers put theirs in order.
                    return self.arena.dupe(Source, entry.found);
                }
            }
        }
        const found = try self.lookUp(word, which);
        if (self.memo) |memo| {
            const stopped = if (self.stop) |stop| stop.hit else false;
            if (!stopped) {
                try memo.entries.append(self.arena, .{ .text = word.text, .as_prefix = word.as_prefix, .typos = typos, .which = kind, .field_mask = word.field_mask, .wildcard = word.wildcard, .found = try self.arena.dupe(Source, found) });
            }
        }
        return found;
    }

    fn lookUp(self: *Searcher, word: Word, which: Which) ![]Source {
        var found: std.ArrayList(Source) = .empty;
        for (self.fields, 0..) |candidate, i| {
            if (self.stop) |stop| if (stop.hit) break;
            if (word.field_mask != 0 and (word.field_mask & (@as(u64, 1) << @intCast(i))) == 0) continue;
            const rank: u8 = @intCast(i);
            if (word.wildcard) {
                if (which != .only_typos) {
                    if (word.asked.len > 0) if (candidate.dictionary.get(word.asked)) |offset| {
                        try self.addEntry(&found, candidate, offset, .{ .list = undefined, .rank = rank, .typos = 0, .exact = true });
                    };
                    const wc = fst.Wildcard.init(word.text) orelse continue;
                    var stream = candidate.dictionary.search(&wc);
                    while (stream.next()) |entry| {
                        if (self.stop) |stop| if (stop.now()) break;
                        try self.addEntry(&found, candidate, entry.value, .{ .list = undefined, .rank = rank, .typos = 0, .exact = false });
                    }
                }
                continue;
            }
            if (which != .only_typos) {
                if (candidate.dictionary.get(word.text)) |offset| {
                    try self.addEntry(&found, candidate, offset, .{ .list = undefined, .rank = rank, .typos = 0, .exact = true });
                }
                // A word that means the same counts as the word itself.
                if (self.synonyms) |synonyms| for (synonyms.of(synonyms.context, word.text)) |other| {
                    if (candidate.dictionary.get(other)) |offset| {
                        try self.addEntry(&found, candidate, offset, .{ .list = undefined, .rank = rank, .typos = 0, .exact = true });
                    }
                };
                const as_prefix = word.as_prefix and self.prefixFor(i);
                if (as_prefix) for (word.unfinished) |whole| if (candidate.dictionary.get(whole)) |offset| {
                    try self.addEntry(&found, candidate, offset, .{ .list = undefined, .rank = rank, .typos = 0, .exact = false });
                };
                if (as_prefix and word.chars <= 2) {
                    // One ready entry covers every term that starts with these characters.
                    if (candidate.prefixes.get(word.text)) |offset| {
                        try self.addEntry(&found, candidate, offset, .{ .list = undefined, .rank = rank, .typos = 0, .exact = false });
                    }
                } else if (as_prefix) {
                    const automaton = fst.Prefix{ .prefix = word.text };
                    var stream = candidate.dictionary.search(&automaton);
                    while (stream.next()) |entry| {
                        if (self.stop) |stop| if (stop.now()) break;
                        if (entry.key.len == word.text.len) continue;
                        try self.addEntry(&found, candidate, entry.value, .{ .list = undefined, .rank = rank, .typos = 0, .exact = false });
                    }
                }
                if (self.infixFor(i) == .always and word.text.len > 0) {
                    if (self.stop) |stop| if (stop.hit) break;
                    const sub = fst.Substring.init(word.text);
                    var stream = candidate.dictionary.search(&sub);
                    while (stream.next()) |entry| {
                        if (self.stop) |stop| if (stop.now()) break;
                        if (entry.key.len == word.text.len) continue;
                        if (as_prefix and std.mem.startsWith(u8, entry.key, word.text)) continue;
                        try self.addEntry(&found, candidate, entry.value, .{ .list = undefined, .rank = rank, .typos = 0, .exact = false });
                    }
                }
            }
            const most = self.typosFor(i, word.typos);
            if (which != .without_typos and most > 0) {
                if (self.stop) |stop| if (stop.hit) break;
                const automaton = levenshtein.Automaton.init(word.text, most, word.as_prefix and self.prefixFor(i)) orelse continue;
                var stream = candidate.dictionary.search(&automaton);
                while (stream.next()) |entry| {
                    if (self.stop) |stop| if (stop.now()) break;
                    const typos = automaton.distance(stream.currentState());
                    if (typos == 0) continue;
                    try self.addEntry(&found, candidate, entry.value, .{ .list = undefined, .rank = rank, .typos = typos, .exact = false });
                }
            }
        }
        return found.items;
    }

    /// Appends one source for each posting list of the entry at `offset`.
    fn addEntry(self: *Searcher, found: *std.ArrayList(Source), candidate: *const Segment.Field, offset: u64, like: Source) !void {
        const entry: u32 = @intCast(found.items.len);
        for (entryLists(candidate.postings, offset), 0..) |maybe_list, edges| {
            const list = maybe_list orelse continue;
            var source = like;
            source.list = list;
            source.edges = @intCast(edges);
            source.entry = entry;
            try found.append(self.arena, source);
        }
    }

    /// The best `limit` documents that match every word, through the kinds of match `which`
    /// names.
    fn run(self: *Searcher, which: Which) !Pass {
        if (self.allow) |allow| {
            for (allow.required) |group| {
                if (group.len == 0) return .{};
            }
        }
        // The quick ways take a word's best list as its match. That is only right when lists
        // with fewer typos always come first, or when no list has typos, and when neither
        // quoted phrases nor BM25 tie-breaking need per-document position/TF scoring.
        if (!self.has_phrases and !self.bm25 and (self.rules[0] == .typos or which == .without_typos)) {
            if (self.words.len == 1) return if (self.first_rules) |count| self.oneWordInGroups(which, count) else self.oneWord(which);
            // The two-word way stops by the order documents were added in.
            if (self.words.len == 2 and self.tie == null) {
                if (try self.twoWords(which)) |pass| return pass;
            }
        }
        return self.scan(which);
    }

    /// The posting lists of one word that all score the same.
    const Class = struct {
        typos: u8,
        inexact: u8,
        edges: u8,
        rank: u8,
        sources: []const Source,
    };

    /// Sorts a word's posting lists best first and groups the ones that score the same.
    fn classesOf(self: *Searcher, found: []Source) ![]Class {
        std.sort.pdq(Source, found, self.rules, Source.better);
        var classes: std.ArrayList(Class) = .empty;
        var first: usize = 0;
        while (first < found.len) {
            var end = first + 1;
            while (end < found.len and found[end].class(self.rules) == found[first].class(self.rules)) end += 1;
            try classes.append(self.arena, .{
                .typos = found[first].typos,
                .inexact = @intFromBool(!found[first].exact),
                .edges = found[first].edges,
                .rank = found[first].rank,
                .sources = found[first..end],
            });
            first = end;
        }
        return classes.items;
    }

    /// A set of documents that all score at least `floor`, and how to tell their real score.
    const Stream = struct {
        key: u64,
        floor: Score,
        kind: enum {
            /// The two words anywhere in the document: they score as if apart.
            apart,
            /// A ready list of documents with the words a known distance apart in one field.
            near,
            /// Both words in one field: how far apart is read from their positions.
            together,
            /// Both words in one field where one of them is rare: every such document is
            /// scored in full.
            field,
            /// Every document with both words, or those of them on `list`, scored in full.
            whole,
        },
        rank: u8 = 0,
        first: u16,
        second: u16,
        list: []const u8 = &.{},

        fn before(_: void, a: Stream, b: Stream) bool {
            return a.key < b.key;
        }
    };

    /// A query of two words. Every way the pair can score is a stream of documents: the lists
    /// of the first word that score one way, the lists of the second that score one way, and
    /// how near the two are. The streams are read best first, each document is offered with the
    /// score of the stream it came from, and reading stops at the first stream that cannot
    /// beat the worst document kept. A document is in the stream of its real score, so the
    /// result is the same as scoring every document, without reading most of them.
    ///
    /// How near the words are comes ready from the neighbour lists when the first word is a
    /// common term and the second is one or two characters still being typed. Otherwise it is
    /// read from the positions of the documents that have both words in one field.
    ///
    /// Returns null when the query is not one this can answer.
    fn twoWords(self: *Searcher, which: Which) !?Pass {
        const one = self.words[0];
        const two = self.words[1];
        // The second word may be the first again, or its start. The first word's own place
        // is then not a place for the second.
        const repeat = repeatsWord(two, one);
        const repeats = [2]u8{ 0, @intFromBool(repeat) };
        const found_one = try self.sources(one, which);
        const found_two = try self.sources(two, which);
        if (found_one.len == 0 or found_two.len == 0) return Pass{};
        const firsts = try self.classesOf(found_one);
        const seconds = try self.classesOf(found_two);
        if (firsts.len * seconds.len > 2048) return null;

        // With a rare word there is little to read, and reading it all is quicker than this.
        var plain: u64 = std.math.maxInt(u64);
        for ([_][]const Source{ found_one, found_two }) |found| {
            var docs: u64 = 0;
            for (found) |source| docs += postings.Iterator.init(source.list).len();
            plain = @min(plain, docs);
        }
        if (plain < self.tuning.streams_from) return null;
        const budget = plain *| self.tuning.streams_work;
        var work: u64 = 0;

        var as_typed = true;
        for (found_one) |source| as_typed = as_typed and source.typos == 0;
        for (found_two) |source| as_typed = as_typed and source.typos == 0;
        const short = as_typed and two.as_prefix and two.chars <= 2;
        if (repeat and !as_typed) return null;

        // Streams pay off when many documents have both words: the best are then found long
        // before most are read. With few, or few that a filter lets through, every stream is
        // read to its end for nothing. So first see how often the two meet.
        if (self.tuning.probe_steps > 0 and self.known_matches < self.limit) {
            var probe_state = std.heap.ArenaAllocator.init(self.arena);
            defer probe_state.deinit();
            const probe = probe_state.allocator();
            const words = try Intersection.init(probe, &.{ found_one, found_two }, null, false);
            const narrow = (try self.narrowing(probe, @min(words.unions[0].cost, words.unions[1].cost))).?;
            const together = try probe.alloc(Union, 2 + narrow.len);
            @memcpy(together[0..2], words.unions);
            @memcpy(together[2..], narrow);
            var both = try Intersection.of(probe, together);
            both.step_limit = self.tuning.probe_steps;
            both.allow = self.allow;
            var seen: usize = 0;
            var doc = both.advance(0);
            while (doc != postings.no_more and seen < self.limit) : (doc = both.advance(doc + 1)) {
                seen += 1;
            }
            if (seen < self.limit) return null;
        }

        var streams: std.ArrayList(Stream) = .empty;
        const no_synonyms = if (self.synonyms) |s| (s.of(s.context, one.text).len == 0 and s.of(s.context, two.text).len == 0) else true;
        var key_buf: [analysis.max_token_len + 16]u8 = undefined;
        for (self.fields, 0..) |candidate, at| {
            const rank: u8 = @intCast(at);
            var listed = false;
            if (short and no_synonyms and self.prefixFor(at) and self.infixFor(at) != .always and one.text.len + 1 + two.text.len + 1 <= key_buf.len) {
                @memcpy(key_buf[0..one.text.len], one.text);
                key_buf[one.text.len] = 0;
                const marker = key_buf[0 .. one.text.len + 1];
                if (candidate.pairs.get(marker) != null) {
                    listed = true;
                    @memcpy(key_buf[marker.len..][0..two.text.len], two.text);
                    const key_len = marker.len + two.text.len + 1;
                    for (1..max_pair_distance) |distance| {
                        key_buf[key_len - 1] = @intCast(distance);
                        const offset = candidate.pairs.get(key_buf[0..key_len]) orelse continue;
                        const list = pairList(candidate.postings, offset);
                        for (firsts, 0..) |first, i| {
                            for (seconds, 0..) |second, j| {
                                try streams.append(self.arena, self.streamOf(.near, first, second, i, j, @intCast(distance), rank, list));
                            }
                        }
                    }
                }
            }
            if (repeat and !short) {
                // The neighbour lists of the first word and the start of the second hold every
                // document where the two are near in this field, and others: each is scored
                // in full, and none is nearer than its list says.
                const start = firstChars(two.text, 2) orelse two.text;
                if (one.text.len + 1 + start.len + 1 <= key_buf.len) {
                    @memcpy(key_buf[0..one.text.len], one.text);
                    key_buf[one.text.len] = 0;
                    const marker = key_buf[0 .. one.text.len + 1];
                    if (candidate.pairs.get(marker) != null) {
                        listed = true;
                        @memcpy(key_buf[marker.len..][0..start.len], start);
                        const key_len = marker.len + start.len + 1;
                        for (1..max_pair_distance) |distance| {
                            key_buf[key_len - 1] = @intCast(distance);
                            const offset = candidate.pairs.get(key_buf[0..key_len]) orelse continue;
                            var near = self.streamOf(.whole, firsts[0], seconds[0], 0, 0, @intCast(distance), rank, pairList(candidate.postings, offset));
                            near.floor.attribute = 0;
                            near.floor.edges = 0;
                            near.floor.inexact = 0;
                            near.key = near.floor.keyBy(self.rules);
                            try streams.append(self.arena, near);
                        }
                    }
                }
            }
            if (!listed and as_typed and !short and !repeat and !one.as_prefix and no_synonyms and self.infixFor(at) != .always) {
                // Use pre-indexed `pairs[one\x00 ++ start ++ distance]` as distance-ordered
                // lower-bound filters for general 2-word common queries (e.g. "rue street").
                // `writePairs` stores the minimum distance to any word starting with `start`,
                // so `floor.proximity = distance <= actual pairDistance` is an exact lower bound.
                const start = firstChars(two.text, 2) orelse two.text;
                if (one.text.len + 1 + start.len + 1 <= key_buf.len) {
                    @memcpy(key_buf[0..one.text.len], one.text);
                    key_buf[one.text.len] = 0;
                    const marker = key_buf[0 .. one.text.len + 1];
                    if (candidate.pairs.get(marker) != null) {
                        listed = true;
                        @memcpy(key_buf[marker.len..][0..start.len], start);
                        const key_len = marker.len + start.len + 1;
                        for (1..max_pair_distance) |distance| {
                            key_buf[key_len - 1] = @intCast(distance);
                            const offset = candidate.pairs.get(key_buf[0..key_len]) orelse continue;
                            const list = pairList(candidate.postings, offset);
                            for (firsts, 0..) |first, i| {
                                if (!inField(found_one, rank, first.typos)) continue;
                                for (seconds, 0..) |second, j| {
                                    if (!inField(found_two, rank, second.typos)) continue;
                                    try streams.append(self.arena, self.streamOf(.together, first, second, i, j, @intCast(distance), rank, list));
                                }
                            }
                        }
                    }
                }
            }
            if (listed) continue;
            // Few documents have both words here: one stream of them all, scored in full.
            const in_field = @min(docsIn(found_one, rank), docsIn(found_two, rank));
            if (in_field == 0) continue;
            if (in_field < self.tuning.streams_from or repeat) {
                var whole = self.streamOf(.field, firsts[0], seconds[0], 0, 0, 1, rank, &.{});
                // Nothing can score better than the best of each word: this is read first.
                whole.floor.attribute = 0;
                whole.floor.edges = 0;
                whole.floor.inexact = 0;
                whole.key = whole.floor.keyBy(self.rules);
                try streams.append(self.arena, whole);
                continue;
            }
            for (firsts, 0..) |first, i| {
                if (!inField(found_one, rank, first.typos)) continue;
                for (seconds, 0..) |second, j| {
                    if (!inField(found_two, rank, second.typos)) continue;
                    try streams.append(self.arena, self.streamOf(.together, first, second, i, j, 1, rank, &.{}));
                }
            }
        }
        if (repeat) {
            // Whether the second word has a place of its own is only known by looking.
            var rest = self.streamOf(.whole, firsts[0], seconds[0], 0, 0, max_pair_distance, 0, &.{});
            rest.floor.attribute = 0;
            rest.floor.edges = 0;
            rest.floor.inexact = 0;
            rest.key = rest.floor.keyBy(self.rules);
            try streams.append(self.arena, rest);
        } else for (firsts, 0..) |first, i| {
            for (seconds, 0..) |second, j| {
                try streams.append(self.arena, self.streamOf(.apart, first, second, i, j, max_pair_distance, 0, &.{}));
            }
        }
        std.sort.pdq(Stream, streams.items, {}, Stream.before);

        var hits: std.ArrayList(Hit) = .empty;
        var kept: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var cut = false;
        // Each stream's lists are opened in memory that the next stream uses again.
        var scratch_state = std.heap.ArenaAllocator.init(self.arena);
        var here: std.ArrayList(u32) = .empty;
        var there: std.ArrayList(u32) = .empty;
        var on: std.ArrayList(u32) = .empty;
        const score_cap = if (self.limit < std.math.maxInt(usize) and self.tie == null) self.max_score_key else std.math.maxInt(u64);
        reading: for (streams.items) |next| {
            if (next.key >= score_cap) {
                cut = true;
                break;
            }
            if (hits.items.len == self.limit and next.key > hits.items[hits.items.len - 1].key) {
                cut = true;
                break;
            }
            _ = scratch_state.reset(.retain_capacity);
            const scratch = scratch_state.allocator();
            var unions: [6 + max_required]Union = undefined;
            var count: usize = 2;
            if (next.kind != .field and next.kind != .whole) {
                unions[0] = try Union.init(scratch, firsts[next.first].sources);
                unions[1] = try Union.init(scratch, seconds[next.second].sources);
            }
            var scorer: Scorer = undefined;
            switch (next.kind) {
                .apart => {},
                .whole => {
                    unions[0] = try Union.init(scratch, found_one);
                    unions[1] = try Union.init(scratch, found_two);
                    scorer = try Scorer.init(scratch, unions[0..2], &repeats);
                    scorer.rules = self.rules;
                    if (next.list.len > 0) {
                        const ready = try scratch.alloc(Source, 1);
                        ready[0] = .{ .list = next.list, .rank = next.rank, .typos = 0, .exact = true };
                        unions[2] = try Union.init(scratch, ready);
                        count = 3;
                    }
                },
                .field => {
                    unions[0] = try Union.init(scratch, try sourcesIn(scratch, found_one, next.rank, null));
                    unions[1] = try Union.init(scratch, try sourcesIn(scratch, found_two, next.rank, null));
                    unions[2] = try Union.init(scratch, found_one);
                    unions[3] = try Union.init(scratch, found_two);
                    count = 4;
                    scorer = try Scorer.init(scratch, unions[2..4], &repeats);
                    scorer.rules = self.rules;
                },
                .near => {
                    const ready = try scratch.alloc(Source, 1);
                    ready[0] = .{ .list = next.list, .rank = next.rank, .typos = 0, .exact = true };
                    unions[2] = try Union.init(scratch, ready);
                    count = 3;
                },
                .together => {
                    // First the lists whose positions are read, then the ones that say how
                    // the words score — omitting duplicate unions when the class lists already
                    // match the field's lists identically.
                    const in_one = try sourcesIn(scratch, found_one, next.rank, firsts[next.first].typos);
                    const in_two = try sourcesIn(scratch, found_two, next.rank, seconds[next.second].typos);
                    const dup_one = sameSourceLists(in_one, firsts[next.first].sources);
                    const dup_two = sameSourceLists(in_two, seconds[next.second].sources);
                    const cls_one = unions[0];
                    const cls_two = unions[1];
                    unions[0] = if (dup_one) cls_one else try Union.init(scratch, in_one);
                    unions[1] = if (dup_two) cls_two else try Union.init(scratch, in_two);
                    count = 2;
                    if (!dup_one) {
                        unions[count] = cls_one;
                        count += 1;
                    }
                    if (!dup_two) {
                        unions[count] = cls_two;
                        count += 1;
                    }
                    if (next.list.len > 0) {
                        const ready = try scratch.alloc(Source, 1);
                        ready[0] = .{ .list = next.list, .rank = next.rank, .typos = 0, .exact = true };
                        unions[count] = try Union.init(scratch, ready);
                        count += 1;
                    }
                },
            }
            var smallest: u64 = std.math.maxInt(u64);
            for (unions[0..count]) |opened| smallest = @min(smallest, opened.cost);
            for ((try self.narrowing(scratch, smallest)).?) |narrow| {
                unions[count] = narrow;
                count += 1;
            }
            // Opening a stream's lists is work too, and with a filter that lets little
            // through it can be most of it.
            for (unions[0..count]) |opened| work += opened.lists.len * self.tuning.open_work;
            if (work > budget) return null;
            var both = try Intersection.of(scratch, unions[0..count]);
            both.allow = self.allow;
            both.stop = self.stop;
            defer work += both.steps;
            if (self.newest_first) {
                const use_windows = self.limit < std.math.maxInt(usize) and self.doc_count > 0 and smallest > @max(self.limit * 4, 256);
                const constant_score = next.kind == .near or next.kind == .apart;
                const ring: []u32 = if (constant_score and self.limit < std.math.maxInt(usize))
                    try scratch.alloc(u32, self.limit)
                else
                    &.{};
                var hi: u32 = self.doc_count;
                var win: u32 = if (use_windows) @intCast(@min(@as(usize, self.doc_count), @max(self.limit * 16, 2048))) else self.doc_count;
                var first_window = true;
                while (hi > 0 or first_window) {
                    const lo: u32 = if (!use_windows or win >= hi) 0 else hi - win;
                    var doc = if (first_window) both.advance(lo) else both.reset(lo);
                    first_window = false;
                    if (constant_score and ring.len > 0) {
                        var ring_pos: usize = 0;
                        var win_count: usize = 0;
                        while (doc != postings.no_more and (!use_windows or doc < hi)) : (doc = both.advance(doc + 1)) {
                            if (work + both.steps > budget) return null;
                            if (kept.contains(doc)) continue;
                            ring[ring_pos] = doc;
                            ring_pos += 1;
                            if (ring_pos == ring.len) ring_pos = 0;
                            win_count += 1;
                        }
                        if (win_count > ring.len) cut = true;
                        const take = @min(win_count, ring.len);
                        var pos = ring_pos;
                        for (0..take) |_| {
                            pos = if (pos == 0) ring.len - 1 else pos - 1;
                            if (try self.offer(&hits, &kept, ring[pos], next.floor)) cut = true;
                        }
                    } else {
                        while (doc != postings.no_more and (!use_windows or doc < hi)) : (doc = both.advance(doc + 1)) {
                            if (work + both.steps > budget) return null;
                            var score = next.floor;
                            if (next.kind == .field or next.kind == .whole) {
                                score = try scorer.score(doc);
                            } else if (next.kind == .together) {
                                try positionsOn(self.arena, &unions[0], doc, &on, &here);
                                try positionsOn(self.arena, &unions[1], doc, &on, &there);
                                score.proximity = pairDistance(here.items, there.items);
                            }
                            if (try self.offer(&hits, &kept, doc, score)) cut = true;
                        }
                    }
                    if (!use_windows or lo == 0) break;
                    if (hits.items.len == self.limit) {
                        const worst = hits.items[hits.items.len - 1];
                        if (next.key > worst.key or (next.key == worst.key and lo <= worst.doc)) {
                            cut = true;
                            continue :reading;
                        }
                    }
                    hi = lo;
                    win = @min(hi, win *| 2);
                }
            } else {
                var doc = both.advance(0);
                while (doc != postings.no_more) : (doc = both.advance(doc + 1)) {
                    if (work + both.steps > budget) return null;
                    if (hits.items.len == self.limit) {
                        const worst = hits.items[hits.items.len - 1];
                        if (next.key > worst.key or (next.key == worst.key and doc >= worst.doc)) {
                            cut = true;
                            continue :reading;
                        }
                    }
                    var score = next.floor;
                    if (next.kind == .field or next.kind == .whole) {
                        score = try scorer.score(doc);
                    } else if (next.kind == .together) {
                        try positionsOn(self.arena, &unions[0], doc, &on, &here);
                        try positionsOn(self.arena, &unions[1], doc, &on, &there);
                        score.proximity = pairDistance(here.items, there.items);
                    }
                    if (try self.offer(&hits, &kept, doc, score)) cut = true;
                }
            }
        }

        var pass = Pass{ .matched = hits.items.len + @intFromBool(cut), .finished = !cut };
        try self.give(&pass, hits.items);
        return pass;
    }

    fn sameSourceLists(a: []const Source, b: []const Source) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (x.list.ptr != y.list.ptr or x.list.len != y.list.len) return false;
        }
        return true;
    }

    fn streamOf(self: *const Searcher, kind: anytype, first: Class, second: Class, i: usize, j: usize, proximity: u16, rank: u8, list: []const u8) Stream {
        const floor = Score{
            .typos = first.typos + second.typos,
            .proximity = proximity,
            .inexact = first.inexact + second.inexact,
            .edges = first.edges + second.edges,
            .attribute = @as(u16, first.rank) + second.rank,
        };
        return .{ .key = floor.keyBy(self.rules), .floor = floor, .kind = kind, .rank = rank, .first = @intCast(i), .second = @intCast(j), .list = list };
    }

    fn inField(found: []const Source, rank: u8, typos: u8) bool {
        for (found) |source| {
            if (source.rank == rank and source.typos == typos) return true;
        }
        return false;
    }

    /// The lists of a word in one field, of every number of typos or of one.
    fn sourcesIn(arena: Allocator, found: []const Source, rank: u8, typos: ?u8) ![]Source {
        var in: std.ArrayList(Source) = .empty;
        for (found) |source| {
            if (source.rank == rank and (typos == null or source.typos == typos.?)) try in.append(arena, source);
        }
        return in.items;
    }

    /// At most how many documents have the word in this field.
    fn docsIn(found: []const Source, rank: u8) u64 {
        var docs: u64 = 0;
        for (found) |source| {
            if (source.rank == rank) docs += postings.Iterator.init(source.list).len();
        }
        return docs;
    }

    /// Offers a document with a score it is known to reach. It is kept if that is among the
    /// best `limit`, and a document offered twice keeps its better score. Returns true when
    /// a matching document was left out for it: this one, or the worst one kept.
    /// Caller's `Intersection` already enforced `self.allow`.
    fn offer(self: *Searcher, hits: *std.ArrayList(Hit), kept: *std.AutoHashMapUnmanaged(u32, void), doc: u32, score: Score) !bool {
        const key = score.keyBy(self.rules);
        if (self.limit < std.math.maxInt(usize) and self.tie == null and key >= self.max_score_key) return true;
        var left_out = false;
        if (kept.contains(doc)) {
            var at: usize = 0;
            while (hits.items[at].doc != doc) at += 1;
            if (hits.items[at].key <= key) return false;
            _ = hits.orderedRemove(at);
        } else {
            if (hits.items.len == self.limit) {
                const worst = hits.items[hits.items.len - 1];
                const worse_doc = if (self.newest_first) doc < worst.doc else doc > worst.doc;
                if (key > worst.key or (key == worst.key and worse_doc)) return true;
                _ = kept.remove(worst.doc);
                hits.items.len -= 1;
                left_out = true;
            }
            try kept.put(self.arena, doc, {});
        }
        var at = hits.items.len;
        while (at > 0 and (hits.items[at - 1].key > key or (hits.items[at - 1].key == key and (if (self.newest_first) hits.items[at - 1].doc < doc else hits.items[at - 1].doc > doc)))) at -= 1;
        try hits.insert(self.arena, at, .{ .key = key, .doc = doc, .score = score });
        return left_out;
    }

    /// A query of one word has no proximity, so every document of a posting list scores the
    /// same. The lists are taken best kind first and each gives its documents in order, which
    /// yields the best `limit` without reading further into any list than that.
    fn oneWord(self: *Searcher, which: Which) !Pass {
        var docs: std.ArrayList(u32) = .empty;
        var scores: std.ArrayList(Score) = .empty;
        var taken: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const found = try self.sources(self.words[0], which);
        const finished = try self.takeByClass(found, &docs, &scores, &taken);
        // One more than was taken says that there are others.
        return .{ .docs = docs.items, .scores = scores.items, .matched = docs.items.len + @intFromBool(!finished), .finished = finished };
    }

    /// One word, for an order that asks by only the first of the rules before `tie`.
    ///
    /// Lists that those rules tell not apart are one group. The best of each of its lists by
    /// `tie` are taken: a document left out has `limit` others before it that sort no later and
    /// are in as good a list, so it is not among the best of the group either.
    fn oneWordInGroups(self: *Searcher, which: Which, first_rules: u8) !Pass {
        const found = try self.sources(self.words[0], which);
        std.sort.pdq(Source, found, self.rules, Source.better);
        const order = HitOrder.of(self.*);
        var hits: std.ArrayList(Hit) = .empty;
        // Those of the groups before, which are not looked at again.
        var taken: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var finished = true;
        var first: usize = 0;
        while (first < found.len) {
            if (hits.items.len >= self.limit) {
                finished = false;
                break;
            }
            const group = found[first].alone().keyByFirst(self.rules, first_rules);
            const from = hits.items.len;
            while (first < found.len and found[first].alone().keyByFirst(self.rules, first_rules) == group) {
                var end = first + 1;
                while (end < found.len and found[end].class(self.rules) == found[first].class(self.rules)) end += 1;
                var docs: std.ArrayList(u32) = .empty;
                var scores: std.ArrayList(Score) = .empty;
                if (!try self.takeByClass(found[first..end], &docs, &scores, &taken)) finished = false;
                try hits.ensureUnusedCapacity(self.arena, docs.items.len);
                for (docs.items, scores.items) |doc, score| hits.appendAssumeCapacity(.{ .key = score.keyBy(self.rules), .doc = doc, .score = score });
                if (self.stop) |stop| if (stop.hit) break;
                first = end;
            }
            // The lists of a group come best first, so a document's first place is its best.
            var kept = from;
            for (hits.items[from..]) |hit| {
                if ((try taken.getOrPut(self.arena, hit.doc)).found_existing) continue;
                hits.items[kept] = hit;
                kept += 1;
            }
            hits.items.len = kept;
            if (self.stop) |stop| if (stop.hit) break;
        }
        std.sort.pdq(Hit, hits.items, order, Hit.before);
        if (hits.items.len > self.limit) {
            hits.items.len = self.limit;
            finished = false;
        }
        var pass = Pass{ .matched = hits.items.len + @intFromBool(!finished), .finished = finished };
        try self.give(&pass, hits.items);
        return pass;
    }

    fn give(self: *Searcher, pass: *Pass, hits: []const Hit) !void {
        pass.docs = try self.arena.alloc(u32, hits.len);
        pass.scores = try self.arena.alloc(Score, hits.len);
        for (hits, pass.docs, pass.scores) |hit, *doc, *score| {
            doc.* = hit.doc;
            score.* = hit.score;
        }
    }

    /// The first `room` documents of some lists by the one column `tie` sorts by, in order, less
    /// those in `taken`, and whether there are more. Null when the lists have to be merged.
    ///
    /// The lists are read one after the other, a block at a time, and a document is asked for
    /// its value first: nearly every one comes after the worst that is kept, and then whether
    /// it passes the filter, or was seen on another list, is not worth knowing.
    fn firstByColumn(self: *Searcher, found: []const Source, room: usize, taken: *const std.AutoHashMapUnmanaged(u32, void)) !?struct { docs: []const u32, more: bool } {
        const tie = self.tie orelse return null;
        const column = tie.column orelse return null;
        if (room == 0 or room > 4096 or column.present.len > 0) return null;
        // On two lists a document is looked for among the ones that are kept.
        if (room > 256 and !(found.len == 1 or Segment.sourcesAreSingleEntry(found, self.words[0], self.synonyms, self.hasInfixAlways()))) return null;
        if (self.allow) |allow| if (smallestGroup(allow.required)) |group| {
            var docs: u64 = 0;
            for (found) |source| docs += postings.Iterator.init(source.list).len();
            // A filter that leaves few is quicker from its own lists.
            if (group.docs < docs / 8) return null;
        };
        var top = Top{ .room = room, .newest_first = self.newest_first, .taken = if (taken.count() > 0) taken else null, .allow = self.allow, .overlap = found.len > 1 };
        try top.kept.ensureTotalCapacity(self.arena, room);
        var blocks: usize = 0;
        lists: for (found) |source| {
            var list = postings.Iterator.init(source.list);
            while (list.nextBlock()) |block| : (blocks += 1) {
                if (self.stop) |stop| if (blocks > 0 and blocks & 3 == 0 and stop.look()) break :lists;
                switch (tie.descending) {
                    inline else => |descending| switch (column.kind) {
                        .int => switch (column.width) {
                            inline 1, 2, 3, 4, 8 => |width| top.add(width, .int, descending, column.values, block),
                            else => return null,
                        },
                        .float => top.add(8, .float, descending, column.values, block),
                        else => return null,
                    },
                }
            }
        }
        std.sort.pdq(Top.Entry, top.kept.items, top.newest_first, Top.Entry.before);
        const docs = try self.arena.alloc(u32, top.kept.items.len);
        for (docs, top.kept.items) |*slot, entry| slot.* = entry.doc;
        return .{ .docs = docs, .more = top.more };
    }

    /// The first so many documents by a number, with the last of them on top of a heap.
    const Top = struct {
        kept: std.ArrayList(Entry) = .empty,
        room: usize,
        newest_first: bool,
        taken: ?*const std.AutoHashMapUnmanaged(u32, void),
        allow: ?Allow,
        /// Whether a document may be given more than once.
        overlap: bool,
        /// Whether one was left out.
        more: bool = false,

        const Entry = struct {
            key: u64,
            doc: u32,

            fn before(newest_first: bool, a: Entry, b: Entry) bool {
                if (a.key != b.key) return a.key < b.key;
                return if (newest_first) a.doc > b.doc else a.doc < b.doc;
            }
        };

        fn counts(self: *const Top, doc: u32) bool {
            if (self.taken) |taken| if (taken.contains(doc)) return false;
            const allow = self.allow orelse return true;
            if (allow.fast_filter) |filter| if (allow.deleted_count == 0) return filter.passes(doc);
            return allow.passes(allow.context, doc);
        }

        inline fn add(self: *Top, comptime width: u8, comptime kind: columns.Kind, comptime descending: bool, values: []const u8, docs: []const u32) void {
            const Int = @Int(.unsigned, @as(u16, width) * 8);
            for (docs) |doc| {
                const stored: u64 = std.mem.readInt(Int, values[@as(usize, doc) * width ..][0..width], .little);
                const raw = if (kind == .float) columns.floatKey(@bitCast(stored)) else stored;
                const key = if (descending) columns.invertSortKey(kind, raw) else raw;
                const full = self.kept.items.len == self.room;
                if (full and self.more and key > self.kept.items[0].key) continue;
                self.offer(.{ .key = key, .doc = doc }, full);
            }
        }

        noinline fn offer(self: *Top, entry: Entry, full: bool) void {
            const kept = self.kept.items;
            const enters = !full or Entry.before(self.newest_first, entry, kept[0]);
            if (!enters and (self.more or entry.doc == kept[0].doc)) return;
            if (!self.counts(entry.doc)) return;
            if (!enters) {
                self.more = true;
                return;
            }
            if (self.overlap) for (kept) |other| if (other.doc == entry.doc) return;
            if (!full) {
                self.kept.appendAssumeCapacity(entry);
                const heap = self.kept.items;
                var at = heap.len - 1;
                while (at > 0 and Entry.before(self.newest_first, heap[(at - 1) / 2], heap[at])) : (at = (at - 1) / 2) {
                    std.mem.swap(Entry, &heap[(at - 1) / 2], &heap[at]);
                }
                return;
            }
            self.more = true;
            kept[0] = entry;
            var at: usize = 0;
            while (true) {
                var last = at;
                for ([_]usize{ 2 * at + 1, 2 * at + 2 }) |child| {
                    if (child < kept.len and Entry.before(self.newest_first, kept[last], kept[child])) last = child;
                }
                if (last == at) return;
                std.mem.swap(Entry, &kept[at], &kept[last]);
                at = last;
            }
        }
    };

    /// Appends documents from `found`, best class first, until the limit. Returns false when
    /// it stopped at the limit with more documents left.
    fn takeByClass(
        self: *Searcher,
        found: []Source,
        docs: *std.ArrayList(u32),
        scores: *std.ArrayList(Score),
        taken: *std.AutoHashMapUnmanaged(u32, void),
    ) !bool {
        std.sort.pdq(Source, found, self.rules, Source.better);
        var first: usize = 0;
        while (first < found.len) {
            var end = first + 1;
            while (end < found.len and found[end].class(self.rules) == found[first].class(self.rules)) end += 1;
            const score = Score{
                .typos = found[first].typos,
                .proximity = 0,
                .edges = found[first].edges,
                .attribute = found[first].rank,
                .inexact = @intFromBool(!found[first].exact),
            };
            if (self.limit < std.math.maxInt(usize) and self.tie == null and score.keyBy(self.rules) >= self.max_score_key) return false;
            const first_class = first == 0 and taken.count() == 0;
            const has_more_classes = end < found.len;
            if (try self.firstByColumn(found[first..end], self.limit - docs.items.len, taken)) |best| {
                for (best.docs) |doc| {
                    if (has_more_classes) try taken.put(self.arena, doc, {});
                    try docs.append(self.arena, doc);
                    try scores.append(self.arena, score);
                }
                if (best.more) return false;
                first = end;
                continue;
            }
            // With lists from the filter, only documents on those too.
            const class = try Union.init(self.arena, found[first..end]);
            const narrow = (try self.narrowing(self.arena, class.cost)).?;
            const together = try self.arena.alloc(Union, 1 + narrow.len);
            together[0] = class;
            @memcpy(together[1..], narrow);
            var lists = try Intersection.of(self.arena, together);
            lists.allow = self.allow;
            lists.stop = self.stop;
            var doc = lists.advance(0);
            if (self.tie) |tie| {
                // Keep only the best `room` documents of this class in a streaming max-heap,
                // avoiding O(N log N) sorting of the entire posting class.
                const room = self.limit - docs.items.len;
                var more = false;
                if (room == 0) {
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        return false;
                    }
                    first = end;
                    continue;
                }
                if (tie.column) |col| {
                    // Direct single-column tie-breaker: eliminates indirect `tie.key` function
                    // pointer + SortBy switch per document and skips 99.9% of docs via scalar key check.
                    const ColKeyed = struct {
                        key: u64,
                        missing: bool,
                        doc: u32,
                        inline fn better(a: @This(), b: @This(), newest_first: bool) bool {
                            if (a.missing != b.missing) return !a.missing;
                            if (a.key != b.key) return a.key < b.key;
                            return if (newest_first) a.doc > b.doc else a.doc < b.doc;
                        }
                    };
                    var heap: std.ArrayList(ColKeyed) = .empty;
                    if (room <= 4096) try heap.ensureTotalCapacity(self.arena, room);
                    const desc = tie.descending;
                    const nf = self.newest_first;
                    const no_missing = col.present.len == 0 and col.kind == .int;
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        const missing = if (no_missing) false else !col.has(doc);
                        const raw = if (missing) @as(u64, 0) else col.sortKey(doc);
                        const k = if (desc and !missing) columns.invertSortKey(col.kind, raw) else raw;
                        const item = ColKeyed{ .key = k, .missing = missing, .doc = doc };
                        if (heap.items.len < room) {
                            try heap.append(self.arena, item);
                            var at = heap.items.len - 1;
                            while (at > 0) {
                                const parent = (at - 1) / 2;
                                if (!ColKeyed.better(heap.items[parent], heap.items[at], nf)) break;
                                std.mem.swap(ColKeyed, &heap.items[parent], &heap.items[at]);
                                at = parent;
                            }
                        } else {
                            more = true;
                            if (!ColKeyed.better(item, heap.items[0], nf)) continue;
                            heap.items[0] = item;
                            var at: usize = 0;
                            while (true) {
                                var worst = at;
                                const l = 2 * at + 1;
                                const r = 2 * at + 2;
                                if (l < heap.items.len and ColKeyed.better(heap.items[worst], heap.items[l], nf)) worst = l;
                                if (r < heap.items.len and ColKeyed.better(heap.items[worst], heap.items[r], nf)) worst = r;
                                if (worst == at) break;
                                std.mem.swap(ColKeyed, &heap.items[at], &heap.items[worst]);
                                at = worst;
                            }
                        }
                    }
                    std.sort.pdq(ColKeyed, heap.items, nf, struct {
                        fn lt(newest_first: bool, a: ColKeyed, b: ColKeyed) bool {
                            return ColKeyed.better(a, b, newest_first);
                        }
                    }.lt);
                    for (heap.items) |member| {
                        if (has_more_classes) try taken.put(self.arena, member.doc, {});
                        try docs.append(self.arena, member.doc);
                        try scores.append(self.arena, score);
                    }
                } else if (tie.key) |key_fn| {
                    const Keyed = struct {
                        key: u128,
                        doc: u32,
                        inline fn better(a: @This(), b: @This(), newest_first: bool) bool {
                            if (a.key != b.key) return a.key < b.key;
                            return if (newest_first) a.doc > b.doc else a.doc < b.doc;
                        }
                    };
                    var heap: std.ArrayList(Keyed) = .empty;
                    if (room <= 4096) try heap.ensureTotalCapacity(self.arena, room);
                    const nf = self.newest_first;
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        const k = key_fn(tie.context, doc);
                        const item = Keyed{ .key = k, .doc = doc };
                        if (heap.items.len < room) {
                            try heap.append(self.arena, item);
                            var at = heap.items.len - 1;
                            while (at > 0) {
                                const parent = (at - 1) / 2;
                                // Max-heap: worst (comes last) stays at index 0.
                                if (!Keyed.better(heap.items[parent], heap.items[at], nf)) break;
                                std.mem.swap(Keyed, &heap.items[parent], &heap.items[at]);
                                at = parent;
                            }
                        } else {
                            more = true;
                            if (!Keyed.better(item, heap.items[0], nf)) continue;
                            heap.items[0] = item;
                            var at: usize = 0;
                            while (true) {
                                var worst = at;
                                const l = 2 * at + 1;
                                const r = 2 * at + 2;
                                if (l < heap.items.len and Keyed.better(heap.items[worst], heap.items[l], nf)) worst = l;
                                if (r < heap.items.len and Keyed.better(heap.items[worst], heap.items[r], nf)) worst = r;
                                if (worst == at) break;
                                std.mem.swap(Keyed, &heap.items[at], &heap.items[worst]);
                                at = worst;
                            }
                        }
                    }
                    std.sort.pdq(Keyed, heap.items, nf, struct {
                        fn lt(newest_first: bool, a: Keyed, b: Keyed) bool {
                            return Keyed.better(a, b, newest_first);
                        }
                    }.lt);
                    for (heap.items) |member| {
                        if (has_more_classes) try taken.put(self.arena, member.doc, {});
                        try docs.append(self.arena, member.doc);
                        try scores.append(self.arena, score);
                    }
                } else {
                    var heap: std.ArrayList(u32) = .empty;
                    if (room <= 4096) try heap.ensureTotalCapacity(self.arena, room);
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        if (heap.items.len < room) {
                            try heap.append(self.arena, doc);
                            var at = heap.items.len - 1;
                            while (at > 0) {
                                const parent = (at - 1) / 2;
                                if (!tie.before(tie.context, heap.items[parent], heap.items[at])) break;
                                std.mem.swap(u32, &heap.items[parent], &heap.items[at]);
                                at = parent;
                            }
                        } else {
                            more = true;
                            if (!tie.before(tie.context, doc, heap.items[0])) continue;
                            heap.items[0] = doc;
                            var at: usize = 0;
                            while (true) {
                                var worst = at;
                                const l = 2 * at + 1;
                                const r = 2 * at + 2;
                                if (l < heap.items.len and tie.before(tie.context, heap.items[worst], heap.items[l])) worst = l;
                                if (r < heap.items.len and tie.before(tie.context, heap.items[worst], heap.items[r])) worst = r;
                                if (worst == at) break;
                                std.mem.swap(u32, &heap.items[at], &heap.items[worst]);
                                at = worst;
                            }
                        }
                    }
                    std.sort.pdq(u32, heap.items, tie, struct {
                        fn before(by: Tie, a: u32, b: u32) bool {
                            return a != b and by.before(by.context, a, b);
                        }
                    }.before);
                    for (heap.items) |member| {
                        if (has_more_classes) try taken.put(self.arena, member, {});
                        try docs.append(self.arena, member);
                        try scores.append(self.arena, score);
                    }
                }
                if (more) return false;
                first = end;
                continue;
            }
            if (self.newest_first) {
                if (self.limit == std.math.maxInt(usize)) {
                    const class_start = docs.items.len;
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        if (has_more_classes) try taken.put(self.arena, doc, {});
                        try docs.append(self.arena, doc);
                        try scores.append(self.arena, score);
                    }
                    std.mem.reverse(u32, docs.items[class_start..]);
                    first = end;
                    continue;
                }
                const room = self.limit - docs.items.len;
                if (room == 0) {
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        return false;
                    }
                    first = end;
                    continue;
                }
                // Fast path A: single posting list with no required filter lists — walk tail blocks
                // backwards in O(limit), touching only 1–2 blocks on dense terms like "rue".
                if (end - first == 1 and (self.allow == null or self.allow.?.required.len == 0)) {
                    var it = postings.Iterator.init(found[first].list);
                    const has_ff = if (self.allow) |a| (a.fast_filter != null and a.deleted_count == 0) else false;
                    while (it.prevBlock()) |blk| {
                        if (self.stop) |s| if (s.look()) return false;
                        var bi = blk.len;
                        while (bi > 0) {
                            bi -= 1;
                            const d = blk[bi];
                            if (self.allow) |a| {
                                const ok = if (has_ff) a.fast_filter.?.passes(d) else a.passes(a.context, d);
                                if (!ok) continue;
                            }
                            if (!first_class and taken.contains(d)) continue;
                            if (docs.items.len == self.limit) return false;
                            if (has_more_classes) try taken.put(self.arena, d, {});
                            try docs.append(self.arena, d);
                            try scores.append(self.arena, score);
                        }
                    }
                    first = end;
                    continue;
                }
                // Fast path B: multi-list union or required-list filter — reverse-window seek
                // when dense, or single forward pass into a zero-comparison ring buffer when sparse.
                const ring = try self.arena.alloc(u32, room);
                const lead_cost = lists.unions[lists.order[0]].cost;
                if (self.doc_count == 0 or lead_cost <= @max(room * 4, 256)) {
                    var ring_pos: usize = 0;
                    var count_seen: usize = 0;
                    while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                        if (!first_class and taken.contains(doc)) continue;
                        ring[ring_pos] = doc;
                        ring_pos += 1;
                        if (ring_pos == room) ring_pos = 0;
                        count_seen += 1;
                    }
                    const take = @min(count_seen, room);
                    var pos = ring_pos;
                    for (0..take) |_| {
                        pos = if (pos == 0) room - 1 else pos - 1;
                        const d = ring[pos];
                        if (has_more_classes) try taken.put(self.arena, d, {});
                        try docs.append(self.arena, d);
                        try scores.append(self.arena, score);
                    }
                    if (count_seen > room) return false;
                    first = end;
                    continue;
                }
                var hi: u32 = self.doc_count;
                var win: u32 = @intCast(@min(@as(usize, self.doc_count), @max(room * 16, 2048)));
                var first_window = true;
                while (hi > 0) {
                    const lo: u32 = if (win >= hi) 0 else hi - win;
                    var cur = if (first_window and doc <= lo) lists.advance(lo) else lists.reset(lo);
                    first_window = false;
                    const rem = self.limit - docs.items.len;
                    var ring_pos: usize = 0;
                    var win_count: usize = 0;
                    while (cur != postings.no_more and cur < hi) : (cur = lists.advance(cur + 1)) {
                        if (!first_class and taken.contains(cur)) continue;
                        ring[ring_pos] = cur;
                        ring_pos += 1;
                        if (ring_pos == rem) ring_pos = 0;
                        win_count += 1;
                    }
                    const take = @min(win_count, rem);
                    var pos = ring_pos;
                    for (0..take) |_| {
                        pos = if (pos == 0) rem - 1 else pos - 1;
                        const d = ring[pos];
                        if (has_more_classes) try taken.put(self.arena, d, {});
                        try docs.append(self.arena, d);
                        try scores.append(self.arena, score);
                    }
                    if (win_count > rem) return false;
                    if (docs.items.len == self.limit) {
                        if (lo > 0) {
                            var probe = lists.reset(0);
                            while (probe != postings.no_more and probe < lo) : (probe = lists.advance(probe + 1)) {
                                if (!first_class and taken.contains(probe)) continue;
                                return false;
                            }
                        }
                        break;
                    }
                    hi = lo;
                    win = @min(hi, win *| 2);
                }
                first = end;
                continue;
            }
            while (doc != postings.no_more) : (doc = lists.advance(doc + 1)) {
                if (!first_class and taken.contains(doc)) continue;
                if (docs.items.len == self.limit) return false;
                if (has_more_classes) try taken.put(self.arena, doc, {});
                try docs.append(self.arena, doc);
                try scores.append(self.arena, score);
            }
            first = end;
        }
        return true;
    }

    const Pass = struct {
        docs: []u32 = &.{},
        scores: []Score = &.{},
        /// Matching documents seen before the scan ended.
        matched: usize = 0,
        /// False when the scan stopped early because nothing later could do better.
        finished: bool = true,
    };

    const Hit = struct {
        key: u64,
        doc: u32,
        score: Score,

        fn before(order: HitOrder, a: Hit, b: Hit) bool {
            return order.before(a.key, a.doc, b.key, b.doc);
        }
    };

    /// Walks the documents that match every word, scores each, and keeps the best `limit`.
    ///
    /// Documents come in id order, and of two equal scores the lower id wins, so once the kept
    /// hits are full a later document only matters if it can score strictly better than the
    /// worst of them. The walk follows every matching document until the hits are full. From
    /// then on it follows only narrower streams of documents that can still beat the worst
    /// hit: those where every word that can be exact is exact and, for a query of two words,
    /// those with both words in one field. It ends when no stream can. The answer is the same
    /// as scoring every document.
    fn scan(self: *Searcher, which: Which) !Pass {
        const n = self.words.len;
        const found = try self.arena.alloc([]const Source, n);
        // For each word: the fields it can be in, and the fields it can be exact in, as bits.
        const can_be_in = try self.arena.alloc(u64, n);
        const can_be_exact_in = try self.arena.alloc(u64, n);
        // The best score any document could have, part by part.
        var floor = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
        // Whether some word can be matched both exactly and not: only then is asking for
        // exact words a narrower stream.
        var mixed = false;
        for (found, self.words, can_be_in, can_be_exact_in, 0..) |*word_sources, word, *in_fields, *exact_in, w| {
            word_sources.* = try self.sources(word, which);
            if (word_sources.len == 0) return .{};
            var typos: u8 = 255;
            var edges: u8 = 255;
            var inexact = false;
            in_fields.* = 0;
            exact_in.* = 0;
            for (word_sources.*) |source| {
                typos = @min(typos, source.typos);
                edges = @min(edges, source.edges);
                in_fields.* |= @as(u64, 1) << @intCast(source.rank);
                if (source.exact) exact_in.* |= @as(u64, 1) << @intCast(source.rank);
                inexact = inexact or !source.exact;
            }
            floor.typos += typos;
            floor.edges += edges;
            floor.attribute += @ctz(in_fields.*);
            floor.inexact += @intFromBool(exact_in.* == 0);
            mixed = mixed or (inexact and exact_in.* != 0);
            if (w > 0) floor.proximity += if (can_be_in[w - 1] & in_fields.* != 0) 1 else max_pair_distance;
        }
        const score_cap = if (self.limit < std.math.maxInt(usize) and self.tie == null) self.max_score_key else std.math.maxInt(u64);
        if (floor.keyBy(self.rules) >= score_cap) return .{ .finished = false };

        // The streams, each with the best score a document in it, and in no narrower one, can
        // have. Outside the exact streams at least one more word is inexact.
        var shapes: std.ArrayList(Shape) = .empty;
        var loose = floor;
        if (mixed) loose.inexact += 1;
        var everything_floor = loose.keyBy(self.rules);
        const shared = if (n == 2) can_be_in[0] & can_be_in[1] else 0;
        const always_together = n == 2 and @popCount(shared) == 1 and can_be_in[0] == shared and can_be_in[1] == shared;
        if (shared != 0 and !always_together) {
            var apart = floor;
            apart.proximity = max_pair_distance;
            if (mixed) try shapes.append(self.arena, .{ .field = null, .exact = true, .floor = apart.keyBy(self.rules) });
            if (mixed) apart.inexact += 1;
            everything_floor = apart.keyBy(self.rules);
            var left = shared;
            while (left != 0) : (left &= left - 1) {
                const rank: u6 = @intCast(@ctz(left));
                try shapes.append(self.arena, .{ .field = rank, .exact = false, .floor = loose.keyBy(self.rules) });
                // Directly after the stream it narrows: the walk relies on that order.
                if (mixed) try shapes.append(self.arena, .{ .field = rank, .exact = true, .floor = floor.keyBy(self.rules) });
            }
        } else if (mixed) {
            try shapes.append(self.arena, .{ .field = null, .exact = true, .floor = floor.keyBy(self.rules) });
        }

        var main = try Intersection.init(self.arena, found, null, false);
        var fewest: u64 = std.math.maxInt(u64);
        for (main.unions) |word_union| fewest = @min(fewest, word_union.cost);
        const narrow = (try self.narrowing(self.arena, fewest)).?;
        if (narrow.len > 0) {
            // After the words, so that a word's union is still at the word's place.
            const together = try self.arena.alloc(Union, main.unions.len + narrow.len);
            @memcpy(together[0..main.unions.len], main.unions);
            @memcpy(together[main.unions.len..], narrow);
            const was_empty = main.empty;
            main = try Intersection.of(self.arena, together);
            main.empty = was_empty;
        }
        // Only what leads a loop is stopped: the lists read beside it end with it.
        main.stop = self.stop;
        main.allow = self.allow;
        if (self.memo) |memo| if (n > 1) {
            try main.settleWith(memo, self.arena, self.doc_count, self.tuning.settle_after);
            // With an order of the caller's every document that matches is come by. When those
            // may be many, bits give them quicker than a walk from the start.
            if (self.tie != null and fewest > self.doc_count / 64 and self.tuning.settle_after < std.math.maxInt(u32)) main.settle() catch {};
        };
        // How many earlier words of the query each word repeats.
        const repeats = try self.arena.alloc(u8, n);
        for (repeats, 0..) |*repeat, w| {
            repeat.* = 0;
            for (self.words[0..w]) |earlier| repeat.* += @intFromBool(repeatsWord(self.words[w], earlier));
        }
        var scorer = try Scorer.init(self.arena, main.unions[0..n], repeats);
        scorer.rules = self.rules;
        scorer.field_weights = self.field_weights;
        if (self.bm25) {
            scorer.idf = try computeIdf(self.arena, self.doc_count, found, self.corpus_docs, self.corpus_dfs);
        }
        var hits: std.ArrayList(Hit) = .empty;
        var pass = Pass{};
        // Use a max-heap when limit > 32 (and bounded) or append+sort when unbounded,
        // avoiding O(N^2) `hits.insert` shifts on large limits / faceted / grouped queries.
        const use_unbounded = self.limit == std.math.maxInt(usize);
        const use_heap = !use_unbounded and self.limit > 32;
        const order = HitOrder.of(self.*);
        const hitBefore = Hit.before;
        // What `tie` sorts by, when that is one value: what is worse by it than the worst hit
        // needs a better score than that one to be among the best.
        const tie_key = if (self.tie) |tie| (if (self.has_phrases) null else tie.key) else null;
        var worst_tie: u128 = std.math.maxInt(u128);
        const best_key = floor.keyBy(self.rules);

        // Only a document with a smaller key than this is among the best.
        var worst: u64 = score_cap;
        var candidate = main.advance(0);
        while (candidate != postings.no_more) {
            // `main.advance` already enforced `self.allow`.
            var below = worst;
            if (tie_key) |keyOf| if (hits.items.len == self.limit) {
                if (keyOf(self.tie.?.context, candidate) > worst_tie) below = @min(below, hits.items[if (use_heap) 0 else hits.items.len - 1].key & order.mask);
            };
            const score = if (self.has_phrases) try scorer.score(candidate) else if (best_key >= below) null else try scorer.scoreBelow(candidate, below);
            if (self.has_phrases and !try scorer.matchesPhrases(self.words)) {
                candidate = main.advance(candidate + 1);
                continue;
            }
            pass.matched += 1;
            const key = if (score) |it| it.keyBy(self.rules) else std.math.maxInt(u64);
            // Dropped for what other segments have: no page further on is to count on it.
            if (key >= score_cap) pass.finished = false;
            if (key < score_cap) {
                const item = Hit{ .key = key, .doc = candidate, .score = score.? };
                if (use_unbounded) {
                    try hits.append(self.arena, item);
                } else if (use_heap) {
                    if (hits.items.len < self.limit) {
                        try hits.append(self.arena, item);
                        var at = hits.items.len - 1;
                        while (at > 0) {
                            const parent = (at - 1) / 2;
                            if (!hitBefore(order, hits.items[parent], hits.items[at])) break;
                            std.mem.swap(Hit, &hits.items[parent], &hits.items[at]);
                            at = parent;
                        }
                    } else if (hitBefore(order, item, hits.items[0])) {
                        hits.items[0] = item;
                        var at: usize = 0;
                        while (true) {
                            var worst_idx = at;
                            const l = 2 * at + 1;
                            const r = 2 * at + 2;
                            if (l < hits.items.len and hitBefore(order, hits.items[worst_idx], hits.items[l])) worst_idx = l;
                            if (r < hits.items.len and hitBefore(order, hits.items[worst_idx], hits.items[r])) worst_idx = r;
                            if (worst_idx == at) break;
                            std.mem.swap(Hit, &hits.items[at], &hits.items[worst_idx]);
                            at = worst_idx;
                        }
                    }
                } else {
                    if (hits.items.len < self.limit or hitBefore(order, item, hits.items[hits.items.len - 1])) {
                        if (hits.items.len == self.limit) hits.items.len -= 1;
                        var at = hits.items.len;
                        while (at > 0 and hitBefore(order, item, hits.items[at - 1])) at -= 1;
                        try hits.insert(self.arena, at, item);
                    }
                }
            }

            // With an order of the caller's (or newest_first) a later document that matches as well
            // as the worst may still come before it, so a stream is left only when it cannot even do that.
            const worst_hit_key = if (hits.items.len == self.limit)
                (if (use_heap) hits.items[0].key else hits.items[hits.items.len - 1].key) | ~order.mask
            else
                std.math.maxInt(u64);
            worst = @min(score_cap, if (hits.items.len == self.limit) worst_hit_key +| @intFromBool(self.tie != null or self.newest_first) else std.math.maxInt(u64));
            if (tie_key) |keyOf| if (hits.items.len == self.limit and key < score_cap) {
                const last = hits.items[if (use_heap) 0 else hits.items.len - 1];
                worst_tie = keyOf(self.tie.?.context, last.doc);
                // When none can do better by the score, only one that `tie` does not put later
                // is to be looked at.
                if (best_key >= last.key & order.mask) {
                    main.sorted = .{ .context = self.tie.?.context, .key = keyOf };
                    main.last = worst_tie;
                }
            };
            if (worst > everything_floor) {
                candidate = main.advance(candidate + 1);
                continue;
            }
            // From here on documents are skipped, so the count of matches is a lower bound:
            // one more says there may be others.
            if (pass.finished) pass.matched += 1;
            pass.finished = false;
            var next: u32 = postings.no_more;
            var covered: ?u6 = null;
            for (shapes.items) |*shape| {
                if (worst <= shape.floor) continue;
                // A field's exact stream adds nothing while the field's own stream is followed.
                if (shape.exact and shape.field != null and shape.field == covered) continue;
                if (shape.field != null and !shape.exact) covered = shape.field;
                if (shape.stream == null) shape.stream = try Intersection.init(self.arena, found, shape.field, shape.exact);
                next = @min(next, shape.stream.?.advance(candidate + 1));
            }
            if (next == postings.no_more) break;
            candidate = main.advance(next);
            // A filter or an order narrows `main` and not the streams, so it may land further on.
            std.debug.assert(candidate == next or self.allow != null or main.passed_over);
        }

        if (main.passed_over) {
            if (pass.finished) pass.matched += 1;
            pass.finished = false;
        }
        if (use_unbounded or use_heap) {
            std.sort.pdq(Hit, hits.items, order, hitBefore);
        }

        try self.give(&pass, hits.items);
        return pass;
    }
};

/// A narrower stream of matching documents: optionally those with every word in one field, and
/// optionally those where every word that can be exact is exact.
const Shape = struct {
    field: ?u6,
    exact: bool,
    /// The key of the best score a document in this stream, and in no narrower one, can have.
    floor: u64,
    /// The documents, opened when the scan first needs them.
    stream: ?Intersection = null,
};

/// The documents that are in every one of several unions of posting lists, in order.
const Intersection = struct {
    unions: []Union,
    /// The unions cheapest first: the cheapest leads, because it rules documents out fastest.
    order: []usize,
    empty: bool = false,
    /// How many times the leading union has been moved: a measure of the work done.
    steps: u64 = 0,
    /// After this many steps there are no more documents.
    step_limit: u64 = std.math.maxInt(u64),
    /// When set, a document it does not pass is not in the intersection. It is asked before
    /// the other unions are moved, which costs more than asking.
    allow: ?Allow = null,
    /// When set and out of time, there are no more documents.
    stop: ?*Stop = null,
    /// When set, a walk that keeps finding nothing is given up for `settle`.
    sets: ?struct { memo: *Memo, arena: Allocator, doc_count: u32 } = null,
    /// How many more documents may be turned down before that.
    patience: u64 = 0,
    /// The documents that are in every union, a bit each, once `settle` has made them.
    settled: ?[]const u64 = null,
    /// Documents that sort after `last` by it are passed over, matching or not.
    sorted: ?struct { context: *const anyopaque, key: *const fn (context: *const anyopaque, doc: u32) u128 } = null,
    last: u128 = std.math.maxInt(u128),
    /// Whether any was.
    passed_over: bool = false,

    /// Whether `doc` need not be looked at for what `last` says.
    inline fn sortsLast(self: *Intersection, doc: u32) bool {
        if (self.last == std.math.maxInt(u128)) return false;
        const by = self.sorted.?;
        if (by.key(by.context, doc) <= self.last) return false;
        self.passed_over = true;
        return true;
    }

    /// Lets a long walk that finds little put the lists together as bits instead. Long lists
    /// that share few documents are the worst there is for a walk: every document of the
    /// shortest is looked for in another. As bits they cost what reading them once does, and
    /// `memo` has them for the next search with the same words.
    fn settleWith(self: *Intersection, memo: *Memo, arena: Allocator, doc_count: u32, after: u64) !void {
        // What is still to be read for it.
        var total: u64 = 0;
        for (self.unions) |word_union| {
            const ready = memo.sets.items.len > 0 and memo.find(try Memo.keyOf(arena, word_union.sources)) != null;
            if (!ready) total += word_union.cost;
        }
        self.sets = .{ .memo = memo, .arena = arena, .doc_count = doc_count };
        // Turning a document down costs about as much as reading sixteen from a list.
        self.patience = if (after == 0) 1 else after + total / 16;
    }

    fn settle(self: *Intersection) !void {
        const with = self.sets.?;
        self.sets = null;
        const both = try with.arena.alloc(u64, std.mem.alignForward(usize, @as(usize, with.doc_count), 65536) / 64);
        @memset(both, std.math.maxInt(u64));
        for (self.unions) |word_union| {
            const bits = (try with.memo.setOf(with.arena, with.doc_count, word_union.sources, self.stop)) orelse return;
            for (both, bits) |*word, also| word.* &= also;
        }
        if (self.allow) |allow| if (allow.whole) |whole| if (!allow.required_exact) {
            if (with.memo.passing == null) {
                const bits = try whole.bits(whole.context, with.arena, with.doc_count, self.stop);
                if (self.stop) |stop| if (stop.look()) return;
                with.memo.passing = .{ .bits = bits };
            }
            if (with.memo.passing.?.bits) |bits| {
                for (both[0..bits.len], bits) |*word, also| word.* &= also;
            }
        };
        self.settled = both;
    }

    /// `advance`, from the bits.
    fn advanceSettled(self: *Intersection, both: []const u64, target: u32) u32 {
        var at: usize = target / 64;
        if (at >= both.len) return postings.no_more;
        var word = both[at] & (@as(u64, std.math.maxInt(u64)) << @intCast(target % 64));
        while (true) {
            while (word != 0) : (word &= word - 1) {
                const doc: u32 = @intCast(at * 64 + @ctz(word));
                self.steps += 1;
                if (self.steps > self.step_limit) return postings.no_more;
                if (self.stop) |stop| if (stop.now()) return postings.no_more;
                if (self.sortsLast(doc)) continue;
                if (self.allow) |allow| if (!allow.passes(allow.context, doc)) continue;
                for (self.unions) |*word_union| {
                    const reached = word_union.advance(doc);
                    std.debug.assert(reached == doc);
                }
                return doc;
            }
            at += 1;
            if (at == both.len) return postings.no_more;
            word = both[at];
        }
    }

    /// Without `field` and `exact`: one union per word of all its lists, in the order of the
    /// query. With `field`, every word must be in that field. With `exact`, every word that
    /// has exact lists must be on one of them.
    fn init(arena: Allocator, found: []const []const Source, field: ?u6, exact: bool) !Intersection {
        var unions: std.ArrayList(Union) = .empty;
        var empty = false;
        for (found) |word_sources| {
            var in_field: std.ArrayList(Source) = .empty;
            var exactly: std.ArrayList(Source) = .empty;
            for (word_sources) |source| {
                if (field != null and source.rank == field.?) try in_field.append(arena, source);
                if (exact and source.exact) try exactly.append(arena, source);
            }
            if (field != null) {
                if (in_field.items.len == 0) empty = true;
                try unions.append(arena, try Union.init(arena, in_field.items));
            }
            if (exactly.items.len > 0) {
                try unions.append(arena, try Union.init(arena, exactly.items));
            } else if (field == null) {
                try unions.append(arena, try Union.init(arena, word_sources));
            }
        }
        const order = try arena.alloc(usize, unions.items.len);
        for (order, 0..) |*slot, i| slot.* = i;
        std.sort.pdq(usize, order, unions.items, Union.cheaper);
        return .{ .unions = unions.items, .order = order, .empty = empty };
    }

    /// The documents that are in every one of `unions`.
    fn of(arena: Allocator, unions: []Union) !Intersection {
        const order = try arena.alloc(usize, unions.len);
        for (order, 0..) |*slot, i| slot.* = i;
        std.sort.pdq(usize, order, unions, Union.cheaper);
        return .{ .unions = unions, .order = order };
    }

    /// Resets every union in place and moves to the first document at or after `target`.
    fn reset(self: *Intersection, target: u32) u32 {
        if (self.empty) return postings.no_more;
        for (self.unions) |*u| u.reset(target);
        return self.advance(target);
    }

    /// Moves to the first document at or after `target` that is in every union.
    fn advance(self: *Intersection, target: u32) u32 {
        if (self.empty) return postings.no_more;
        if (self.settled) |both| return self.advanceSettled(both, target);
        const lead = &self.unions[self.order[0]];
        var candidate = lead.advance(target);
        self.steps += 1;
        next_candidate: while (candidate != postings.no_more) {
            if (self.steps > self.step_limit) return postings.no_more;
            if (self.stop) |stop| {
                if (stop.now()) return postings.no_more;
            }
            if (self.sortsLast(candidate)) {
                candidate = lead.advance(candidate + 1);
                self.steps += 1;
                continue;
            }
            if (self.allow) |allow| {
                const ok = if (allow.fast_filter != null and allow.deleted_count == 0)
                    allow.fast_filter.?.passes(candidate)
                else
                    allow.passes(allow.context, candidate);
                if (!ok) {
                    candidate = lead.advance(candidate + 1);
                    self.steps += 1;
                    continue;
                }
            }
            for (self.order[1..]) |other| {
                const reached = self.unions[other].advance(candidate);
                if (reached != candidate) {
                    if (self.sets != null) {
                        self.patience -|= 1;
                        if (self.patience == 0) {
                            // Out of memory for it, the walk goes on as it was.
                            self.settle() catch {};
                            if (self.settled) |both| return self.advanceSettled(both, candidate);
                        }
                    }
                    candidate = lead.advance(reached);
                    self.steps += 1;
                    continue :next_candidate;
                }
            }
            return candidate;
        }
        return postings.no_more;
    }
};

/// How many documents have a word, for each field: spelt just so, and in any way.
pub const WordCounts = struct {
    exact: [max_search_fields]u64 = @splat(0),
    any: [max_search_fields]u64 = @splat(0),

    fn add(self: *WordCounts, srcs: []const Source) void {
        for (srcs) |s| {
            const len = postings.Iterator.init(s.list).len();
            if (s.exact) self.exact[s.rank] += len;
            self.any[s.rank] += len;
        }
    }

    /// The most there are in one field, of those spelt just so when there are any.
    fn most(self: *const WordCounts) u64 {
        const exact = std.mem.max(u64, &self.exact);
        return if (exact > 0) exact else std.mem.max(u64, &self.any);
    }
};

fn estimateWordDf(srcs: []const Source) u64 {
    var counts = WordCounts{};
    counts.add(srcs);
    return counts.most();
}

/// What `SearchOptions.corpus_dfs` of several segments together is, the same however documents
/// are spread among them. Null when the query has no words.
pub fn corpusDfs(arena: Allocator, segments: []const *const Segment, query: []const u8, options: SearchOptions) !?[]u64 {
    var counts: ?[]WordCounts = null;
    for (segments) |segment| try segment.countWords(arena, query, options, &counts);
    const all = counts orelse return null;
    const dfs = try arena.alloc(u64, all.len);
    for (dfs, all) |*slot, *one| slot.* = one.most();
    return dfs;
}

/// Computes Robertson-Sparck Jones BM25 IDF weights per query word.
/// Uses corpus-wide `(corpus_docs, corpus_dfs)` when provided by a multi-segment collection;
/// otherwise estimates per-word DF by taking the maximum exact-term DF across fields (avoiding
/// multi-field and fuzzy-expansion over-counting).
fn computeIdf(arena: Allocator, doc_count: u32, found: []const []const Source, corpus_docs: u64, corpus_dfs: []const u64) ![]f32 {
    const idf = try arena.alloc(f32, found.len);
    const total_n: u64 = if (corpus_docs > 0) corpus_docs else @max(@as(u64, doc_count), 1);
    const n_f: f64 = @floatFromInt(total_n);
    for (found, idf, 0..) |srcs, *slot, w| {
        const df: u64 = if (corpus_docs > 0 and w < corpus_dfs.len)
            corpus_dfs[w]
        else
            estimateWordDf(srcs);
        const df_clamped = @min(df, total_n);
        const df_f: f64 = @floatFromInt(df_clamped);
        slot.* = @floatCast(@log(1.0 + (n_f - df_f + 0.5) / (df_f + 0.5)));
    }
    return idf;
}

/// Scores one document that every word matches, from the lists that are on it.
const Scorer = struct {
    arena: Allocator,
    unions: []Union,
    /// For each word, the lists on the document with the fewest typos.
    matches: []std.ArrayList(u32),
    /// For each word, the fields those lists are in, as bits.
    in_fields: []u64,
    /// For each word, how many earlier words of the query are the same word.
    repeats: []const u8,
    rules: [5]Rule = default_rules,
    /// Optional per-word BM25 IDF weights (non-empty when `SearchOptions.bm25` is true).
    idf: []const f32 = &.{},
    /// Optional per-field numeric weights for BM25F weighted TF scoring.
    field_weights: []const f32 = &.{},
    here: std.ArrayList(u32) = .empty,
    there: std.ArrayList(u32) = .empty,
    /// Reusable flat buffer for phrase position verification (zero per-candidate allocations).
    phrase_buf: std.ArrayList(u32) = .empty,
    phrase_spans: [max_query_words][2]usize = undefined,

    fn init(arena: Allocator, unions: []Union, repeats: []const u8) !Scorer {
        const matches = try arena.alloc(std.ArrayList(u32), unions.len);
        for (matches) |*list| list.* = .empty;
        return .{
            .arena = arena,
            .unions = unions,
            .matches = matches,
            .in_fields = try arena.alloc(u64, unions.len),
            .repeats = repeats,
        };
    }

    fn score(self: *Scorer, doc: u32) !Score {
        return (try self.scoreBelow(doc, std.math.maxInt(u64))).?;
    }

    /// The score, or null when its key is sure to be `cutoff` or more before a single position
    /// has been read: reading those is most of the work.
    fn scoreBelow(self: *Scorer, doc: u32, cutoff: u64) !?Score {
        var result = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
        for (self.unions, self.matches, self.in_fields) |*word_union, *matches, *in_fields| {
            matches.clearRetainingCapacity();
            try word_union.collect(doc, 0, matches, self.arena);
            if (matches.items.len == 0) {
                in_fields.* = 0;
                result.missing +|= 1;
                continue;
            }
            var fewest: u8 = 255;
            for (matches.items) |index| fewest = @min(fewest, word_union.sources[index].typos);
            var kept: usize = 0;
            in_fields.* = 0;
            // Of the matches with the fewest typos, the one that scores best by the rules.
            var place: u64 = std.math.maxInt(u64);
            var placed: Score = undefined;
            for (matches.items) |index| {
                const source = word_union.sources[index];
                if (source.typos != fewest) continue;
                matches.items[kept] = index;
                kept += 1;
                in_fields.* |= @as(u64, 1) << @intCast(source.rank);
                const cls = source.class(self.rules);
                if (cls < place) {
                    place = cls;
                    placed = source.alone();
                }
            }
            matches.items.len = kept;
            result.typos += fewest;
            result.inexact += placed.inexact;
            result.edges += placed.edges;
            result.attribute += placed.attribute;
        }

        if (cutoff < std.math.maxInt(u64)) {
            // At best every two words that share a field are next to each other in it.
            var best = result;
            for (1..self.unions.len) |word| {
                best.proximity += if (self.in_fields[word - 1] & self.in_fields[word] != 0) 1 else max_pair_distance;
            }
            if (best.keyBy(self.rules) >= cutoff) return null;
        }

        // A repeated word needs a place of its own for each time it is in the query.
        for (self.repeats, 0..) |repeat, word| {
            if (repeat == 0) continue;
            var places: usize = 0;
            var fields = self.in_fields[word];
            while (fields != 0) : (fields &= fields - 1) {
                try self.positionsOf(word, @intCast(@ctz(fields)), &self.here);
                places += self.here.items.len;
            }
            if (places <= repeat) result.missing += 1;
        }

        // Each word and the next: how close they are in the field that has them closest.
        for (1..self.unions.len) |word| {
            var closest: u16 = max_pair_distance;
            var both = self.in_fields[word - 1] & self.in_fields[word];
            while (both != 0 and closest > 1) : (both &= both - 1) {
                const rank: u6 = @intCast(@ctz(both));
                try self.positionsOf(word - 1, rank, &self.here);
                try self.positionsOf(word, rank, &self.there);
                closest = @min(closest, pairDistance(self.here.items, self.there.items));
            }
            result.proximity += closest;
        }

        // Optional BM25 / BM25F TF×IDF tie-break penalty (lower = higher relevance).
        if (self.idf.len == self.unions.len) {
            var bm25_total: f64 = 0;
            for (0..self.unions.len) |w| {
                const word_union = &self.unions[w];
                var tf_f: f64 = 0;
                if (self.field_weights.len > 0) {
                    for (self.matches[w].items) |idx| {
                        const rank = word_union.sources[idx].rank;
                        const fw: f64 = if (rank < self.field_weights.len) @max(0.0, @as(f64, self.field_weights[rank])) else 1.0;
                        tf_f += @as(f64, @floatFromInt(word_union.lists[idx].freq())) * fw;
                    }
                    if (tf_f <= 0) tf_f = 1.0;
                } else {
                    var tf: usize = 0;
                    for (self.matches[w].items) |idx| {
                        tf += word_union.lists[idx].freq();
                    }
                    tf_f = @floatFromInt(@max(tf, 1));
                }
                bm25_total += @as(f64, self.idf[w]) * (tf_f * 2.2) / (tf_f + 1.2);
            }
            const scaled: u32 = @intFromFloat(@min(65535.0, @max(0.0, bm25_total * 256.0)));
            result.bm25_penalty = @intCast(65535 - scaled);
        }
        return result;
    }

    /// Returns true if every quoted phrase group (`words[start..end]` with the same non-zero
    /// `phrase_group`) occurs consecutively (`pos[i + 1] == pos[i] + 1`) in at least one shared field.
    fn matchesPhrases(self: *Scorer, words: []const Word) !bool {
        var i: usize = 0;
        while (i < words.len) {
            const grp = words[i].phrase_group;
            if (grp == 0) {
                i += 1;
                continue;
            }
            var end = i + 1;
            while (end < words.len and words[end].phrase_group == grp) end += 1;
            const span = end - i;
            if (span >= 2) {
                var shared: u64 = self.in_fields[i];
                for (i + 1..end) |w| shared &= self.in_fields[w];
                if (shared == 0) return false;
                var matched_field = false;
                while (shared != 0) : (shared &= shared - 1) {
                    const rank: u6 = @intCast(@ctz(shared));
                    // Gather positions into reusable flat buffer (zero per-doc heap allocations).
                    self.phrase_buf.clearRetainingCapacity();
                    for (0..span) |k| {
                        try self.positionsOf(i + k, rank, &self.here);
                        const s = self.phrase_buf.items.len;
                        try self.phrase_buf.appendSlice(self.arena, self.here.items);
                        self.phrase_spans[k] = .{ s, self.phrase_buf.items.len };
                    }
                    const first_list = self.phrase_buf.items[self.phrase_spans[0][0]..self.phrase_spans[0][1]];
                    const slop: u32 = words[i].phrase_slop;
                    // Check if any starting position p0 has consecutive positions (or within `slop`).
                    for (first_list) |p0| {
                        var ok = true;
                        if (slop == 0) {
                            for (1..span) |k| {
                                const target = p0 + @as(u32, @intCast(k));
                                const list_k = self.phrase_buf.items[self.phrase_spans[k][0]..self.phrase_spans[k][1]];
                                if (std.sort.binarySearch(u32, list_k, target, struct {
                                    fn cmp(ctx: u32, item: u32) std.math.Order {
                                        return std.math.order(ctx, item);
                                    }
                                }.cmp) == null) {
                                    ok = false;
                                    break;
                                }
                            }
                        } else {
                            var prev = p0;
                            for (1..span) |k| {
                                const list_k = self.phrase_buf.items[self.phrase_spans[k][0]..self.phrase_spans[k][1]];
                                const min_pos = prev + 1;
                                const max_pos = p0 + @as(u32, @intCast(k)) + slop;
                                // Binary search for first position >= min_pos.
                                var lo: usize = 0;
                                var hi: usize = list_k.len;
                                while (lo < hi) {
                                    const mid = lo + (hi - lo) / 2;
                                    if (list_k[mid] < min_pos) lo = mid + 1 else hi = mid;
                                }
                                if (lo >= list_k.len or list_k[lo] > max_pos) {
                                    ok = false;
                                    break;
                                }
                                prev = list_k[lo];
                            }
                        }
                        if (ok) {
                            matched_field = true;
                            break;
                        }
                    }
                    if (matched_field) break;
                }
                if (!matched_field) return false;
            }
            i = end;
        }
        return true;
    }

    /// The sorted positions of a word's matches in one field of the current document.
    fn positionsOf(self: *Scorer, word: usize, rank: u6, out: *std.ArrayList(u32)) !void {
        out.clearRetainingCapacity();
        var lists: usize = 0;
        for (self.matches[word].items) |index| {
            if (self.unions[word].sources[index].rank != rank) continue;
            try self.unions[word].lists[index].positions(self.arena, out);
            lists += 1;
        }
        if (lists > 1) sortUnique(out);
    }
};

/// Sorts positions gathered from several lists. A word that is a term and also starts it is on
/// two lists with the same position, which is kept once.
fn sortUnique(out: *std.ArrayList(u32)) void {
    if (out.items.len < 2) return;
    std.sort.pdq(u32, out.items, {}, std.sort.asc(u32));
    var kept: usize = 1;
    for (out.items[1..]) |position| {
        if (position == out.items[kept - 1]) continue;
        out.items[kept] = position;
        kept += 1;
    }
    out.items.len = kept;
}

/// The sorted positions, in the document a union is on, of every list of it that is there.
fn positionsOn(arena: Allocator, lists: *Union, doc: u32, on: *std.ArrayList(u32), out: *std.ArrayList(u32)) !void {
    on.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try lists.collect(doc, 0, on, arena);
    for (on.items) |index| try lists.lists[index].positions(arena, out);
    if (on.items.len > 1) sortUnique(out);
}

/// How far apart two words are at their closest: 1 when the second directly follows the first,
/// one more for each word between, and one more again when they are the wrong way round. The
/// same place for both does not count.
fn pairDistance(first: []const u32, second: []const u32) u16 {
    var best: u32 = max_pair_distance;
    var j: usize = 0;
    for (first) |a| {
        while (j < second.len and second[j] <= a) j += 1;
        if (j < second.len) best = @min(best, second[j] - a);
        // Two words of the query on one word of the document are not next to each other.
        const before = if (j > 0 and second[j - 1] == a) j - 1 else j;
        if (before > 0) best = @min(best, a - second[before - 1] + 1);
        std.debug.assert(before == 0 or second[before - 1] < a);
    }
    return @intCast(best);
}

/// The documents in any of several posting lists, in order, without duplicates. A min-heap keeps
/// the list with the smallest current document on top.
const Union = struct {
    const Entry = struct { doc: u32, idx: u32 };

    sources: []const Source,
    lists: []postings.Iterator,
    /// Inline `(doc, idx)` heap entries so `siftDown` / `collect` never chase ~600-byte `Iterator` strides.
    heap: []Entry,
    heap_len: usize,
    /// Total length of the lists: an upper bound on how many documents the union holds.
    cost: u64,

    fn init(arena: Allocator, sources: []const Source) !Union {
        const lists = try arena.alloc(postings.Iterator, sources.len);
        const heap = try arena.alloc(Entry, sources.len);
        var self = Union{ .sources = sources, .lists = lists, .heap = heap, .heap_len = 0, .cost = 0 };
        for (lists, sources, 0..) |*list, source, i| {
            list.* = postings.Iterator.init(source.list);
            self.cost += list.len();
            const first_doc = list.next();
            if (first_doc == postings.no_more) continue;
            heap[self.heap_len] = .{ .doc = first_doc, .idx = @intCast(i) };
            self.heap_len += 1;
        }
        var i = self.heap_len / 2;
        while (i > 0) {
            i -= 1;
            self.siftDown(i);
        }
        return self;
    }

    /// Resets every posting iterator in place to `target` without reallocating.
    fn reset(self: *Union, target: u32) void {
        self.heap_len = 0;
        for (self.lists, 0..) |*list, i| {
            list.reset();
            const first_doc = list.advance(target);
            if (first_doc == postings.no_more) continue;
            self.heap[self.heap_len] = .{ .doc = first_doc, .idx = @intCast(i) };
            self.heap_len += 1;
        }
        var i = self.heap_len / 2;
        while (i > 0) {
            i -= 1;
            self.siftDown(i);
        }
    }

    fn cheaper(unions: []Union, a: usize, b: usize) bool {
        return unions[a].cost < unions[b].cost;
    }

    inline fn docAt(self: *const Union, slot: usize) u32 {
        return self.heap[slot].doc;
    }

    fn siftDown(self: *Union, start: usize) void {
        var parent = start;
        const item = self.heap[parent];
        const n = self.heap_len;
        while (true) {
            const left = 2 * parent + 1;
            if (left >= n) break;
            const right = left + 1;
            const smallest = if (right < n and self.heap[right].doc < self.heap[left].doc) right else left;
            if (item.doc <= self.heap[smallest].doc) break;
            self.heap[parent] = self.heap[smallest];
            parent = smallest;
        }
        self.heap[parent] = item;
    }

    /// The document the union is on, or `no_more`.
    inline fn current(self: *const Union) u32 {
        return if (self.heap_len == 0) postings.no_more else self.heap[0].doc;
    }

    /// Moves to the first document at or after `target`.
    fn advance(self: *Union, target: u32) u32 {
        if (self.heap_len == 1) {
            if (self.heap[0].doc < target) {
                const next_doc = self.lists[self.heap[0].idx].advance(target);
                if (next_doc == postings.no_more) {
                    self.heap_len = 0;
                    return postings.no_more;
                }
                self.heap[0].doc = next_doc;
            }
            return self.heap[0].doc;
        }
        while (self.heap_len > 0 and self.heap[0].doc < target) {
            const next_doc = self.lists[self.heap[0].idx].advance(target);
            if (next_doc == postings.no_more) {
                self.heap_len -= 1;
                if (self.heap_len == 0) return postings.no_more;
                self.heap[0] = self.heap[self.heap_len];
            } else {
                self.heap[0].doc = next_doc;
            }
            self.siftDown(0);
        }
        return self.current();
    }

    /// Appends the index of every list that is on `doc`. They sit together at the top of the
    /// heap, so only that corner of it is visited.
    fn collect(self: *const Union, doc: u32, slot: usize, out: *std.ArrayList(u32), arena: Allocator) Allocator.Error!void {
        if (slot >= self.heap_len or self.heap[slot].doc != doc) return;
        try out.append(arena, self.heap[slot].idx);
        try self.collect(doc, 2 * slot + 1, out, arena);
        try self.collect(doc, 2 * slot + 2, out, arena);
    }
};

const TestIndex = struct {
    bytes: []u8,
    segment: Segment,

    fn init(docs: []const []const u8, config: analysis.Config) !TestIndex {
        const allocator = std.testing.allocator;
        var builder = try Builder.init(allocator, &.{ "name", "city" }, config);
        defer builder.deinit();
        for (docs) |doc| {
            // A test document is "name|city".
            const bar = std.mem.indexOfScalar(u8, doc, '|').?;
            _ = try builder.add(doc, &.{ doc[0..bar], doc[bar + 1 ..] });
        }
        const bytes = try builder.finish();
        errdefer allocator.free(bytes);
        return .{ .bytes = bytes, .segment = try Segment.init(allocator, bytes) };
    }

    fn deinit(self: *TestIndex) void {
        self.segment.deinit(std.testing.allocator);
        std.testing.allocator.free(self.bytes);
    }

    fn expect(self: *const TestIndex, query: []const u8, options: SearchOptions, expected: []const u32) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const result = try self.segment.search(arena.allocator(), query, options);
        try std.testing.expectEqualSlices(u32, expected, result.docs);
        try std.testing.expectEqual(result.docs.len, result.scores.len);
    }
};

const streets = [_][]const u8{
    "Main Street|Springfield", // 0
    "Rue de la Paix|Paris", // 1
    "Hauptstraße|Berlin", // 2
    "Main Avenue|Paris", // 3
    "Unter den Linden|Berlin", // 4
    "Rue de Rivoli|Paris", // 5
    "Mainzer Landstraße|Frankfurt am Main", // 6
};

const strict = SearchOptions{ .prefix = false, .typos = 0, .split_join = false };
/// Fill the results up with typo matches whenever there is room, not only when nothing matches.
const fill = std.math.maxInt(usize);
const no_typos = SearchOptions{ .typos = 0, .split_join = false };

test "documents come back as stored" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, streets.len), index.segment.doc_count);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (streets, 0..) |doc, i| try std.testing.expectEqualStrings(doc, try index.segment.document(arena.allocator(), @intCast(i)));
}

test "every word of the query must match" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    // "main" at the start of a name comes before "main" at the end of a city.
    try index.expect("main", strict, &.{ 0, 3, 6 });
    try index.expect("main paris", strict, &.{3});
    try index.expect("paris main", strict, &.{3});
    try index.expect("rue paris", strict, &.{ 1, 5 });
    try index.expect("nothing", strict, &.{});
    try index.expect("", strict, &.{});
    try index.expect(" ,; ", strict, &.{});
}

test "the last word is a prefix, and an exact word comes first" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("mai", no_typos, &.{ 0, 3, 6 });
    // Exactly "main" in the name, then "mainzer" in the name. Document 6 has "main" in the
    // city too, but the name outranks the city.
    try index.expect("main", no_typos, &.{ 0, 3, 6 });
    try index.expect("mainz", no_typos, &.{6});
    try index.expect("rue de ri", no_typos, &.{5});
    // Only the last word is a prefix.
    try index.expect("mai paris", .{ .typos = 0, .drop_words = false }, &.{});
    try index.expect("mai", strict, &.{});
}

test "one and two letters are answered from the short-prefix lists" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("r", no_typos, &.{ 1, 5 });
    try index.expect("ru", no_typos, &.{ 1, 5 });
    // In the name first (main, mainzer), then only in the city.
    try index.expect("m", no_typos, &.{ 0, 3, 6 });
    try index.expect("p", no_typos, &.{ 1, 3, 5 });
    try index.expect("pa", no_typos, &.{ 1, 3, 5 });
    // "de rivoli" has the words adjacent; in "rue de la" the only r-word comes before "de".
    try index.expect("rue de r", no_typos, &.{ 5, 1 });
    try index.expect("x", no_typos, &.{});
    const name = index.segment.field("name").?;
    try std.testing.expect(name.prefixes.get("m") != null);
    try std.testing.expect(name.prefixes.get("ma") != null);
    try std.testing.expect(name.prefixes.get("mai") == null);
}

test "accents and case do not matter" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("HAUPTSTRASSE", strict, &.{2});
    try index.expect("hauptstraße", strict, &.{2});
    try index.expect("landstrasse frankfurt", no_typos, &.{6});
}

test "a search can be limited to some fields, and their order is their weight" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("main", .{ .prefix = false, .typos = 0, .fields = &.{"name"} }, &.{ 0, 3 });
    try index.expect("main", .{ .prefix = false, .typos = 0, .fields = &.{"city"} }, &.{6});
    try index.expect("main", .{ .prefix = false, .typos = 0, .fields = &.{"missing"} }, &.{});
    try index.expect("main", .{ .prefix = false, .typos = 0, .fields = &.{ "city", "name" } }, &.{ 6, 0, 3 });
    try index.expect("paris", strict, &.{ 1, 3, 5 });
}

test "words that are close together and in order come first" {
    var index = try TestIndex.init(&.{
        "Park Lane North|A", // 0: the wrong way round, one word between
        "North Park Road|B", // 1: adjacent, in order
        "North Big Park|C", // 2: in order, one word between
        "Park|North", // 3: in different fields
    }, .{});
    defer index.deinit();
    try index.expect("north park", strict, &.{ 1, 2, 0, 3 });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "north park", strict);
    try std.testing.expectEqual(@as(u16, 1), result.scores[0].proximity);
    try std.testing.expectEqual(@as(u16, 2), result.scores[1].proximity);
    try std.testing.expectEqual(@as(u16, 3), result.scores[2].proximity);
    try std.testing.expectEqual(@as(u16, max_pair_distance), result.scores[3].proximity);
    try std.testing.expect(result.exhaustive);
}

test "proximity counts between neighbours even when another word is in another field" {
    var index = try TestIndex.init(&.{
        "Gamle Konge Vej|Larvik", // 0
        "Gamle Vej|Larvik", // 1
        "Gamle Vej|Oslo", // 2
    }, .{});
    defer index.deinit();
    try index.expect("gamle vej larvik", strict, &.{ 1, 0 });
    try index.expect("gamle vej l", no_typos, &.{ 1, 0 });
}

test "a word that is a whole value comes before one that is part of a value" {
    var index = try TestIndex.init(&.{
        "Dal Vej|Sarpsborg", // 0
        "Dal|Gildeskal", // 1
        "Store Dal Vej|Dal", // 2: the whole city
        "Vanha Korven Vej|Tervajoki", // 3
        "Korven Vej|Tervajoki", // 4
        "Nordre Ring\nDal|Oslo", // 5: a second name, a value of its own
    }, .{});
    defer index.deinit();
    try index.expect("dal", strict, &.{ 1, 5, 2, 0 });
    try index.expect("da", no_typos, &.{ 1, 5, 2, 0 });
    try index.expect("korven vej tervajoki", strict, &.{ 4, 3 });
    try index.expect("korven vej t", no_typos, &.{ 4, 3 });
    // Words of two values of one field are not neighbours.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "ring dal", strict);
    try std.testing.expectEqualSlices(u32, &.{5}, result.docs);
    try std.testing.expectEqual(@as(u16, max_pair_distance), result.scores[0].proximity);
    try std.testing.expectEqual(@as(u8, 1), result.scores[0].edges);
}

test "the order of the rules is a setting" {
    var index = try TestIndex.init(&.{
        "Dal Vej|Oslo", // 0
        "Nordre Ring|Dal", // 1
    }, .{});
    defer index.deinit();
    // By default a whole value beats an earlier field.
    try index.expect("dal", strict, &.{ 1, 0 });
    var fields_first = strict;
    fields_first.rules = .{ .attribute, .typos, .proximity, .exactness, .position };
    try index.expect("dal", fields_first, &.{ 0, 1 });

    var twice = strict;
    twice.rules = .{ .typos, .typos, .proximity, .exactness, .position };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidRules, index.segment.search(arena.allocator(), "dal", twice));
}

test "a word typed twice needs two places" {
    var index = try TestIndex.init(&.{
        "Kotimaki|Tornio", // 0
        "Kotimaki|Kotimaki", // 1
        "Kotimaki Kotimaki|Oulu", // 2
    }, .{});
    defer index.deinit();
    try index.expect("kotimaki kotimaki", strict, &.{ 2, 1, 0 });
    try index.expect("kotimaki koti", no_typos, &.{ 2, 1, 0 });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "kotimaki kotimaki", strict);
    try std.testing.expectEqual(@as(u8, 0), result.scores[1].missing);
    try std.testing.expectEqual(@as(u16, max_pair_distance), result.scores[1].proximity);
    try std.testing.expectEqual(@as(u8, 1), result.scores[2].missing);
}

test "a missing or extra space is one typo" {
    var index = try TestIndex.init(&.{
        "Raudun Vej|Espoo", // 0
        "Hauptstrasse|Berlin", // 1
        "Haupt Allee|Bonn", // 2
    }, .{});
    defer index.deinit();
    const spaces = SearchOptions{ .prefix = false, .typos = 0, .drop_words = false };
    try index.expect("raudunvej espoo", spaces, &.{0});
    try index.expect("haupt strasse", spaces, &.{1});
    try index.expect("haupt strasse berlin", spaces, &.{1});
    // The last word is still being typed.
    try index.expect("raudunv", .{ .typos = 0, .drop_words = false }, &.{0});
    try index.expect("haupt str", .{ .typos = 0, .drop_words = false }, &.{1});
    try index.expect("raudunvej espoo", .{ .prefix = false, .typos = 0, .drop_words = false, .split_join = false }, &.{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "raudunvej espoo", spaces);
    try std.testing.expectEqual(@as(u8, 1), result.scores[0].typos);
}

test "words are left out when nothing has them all" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("rue de rivoli zzzz", strict, &.{5});
    // Either word may be the one left out.
    try index.expect("rue berlin", strict, &.{ 2, 4, 1, 5 });
    try index.expect("zzzz rue", strict, &.{ 1, 5 });
    try index.expect("rue zzzz de rivoli", strict, &.{5});
    try index.expect("zzzz yyyy", strict, &.{});
    // With two words wrong, only what is left at the front is kept.
    try index.expect("rue de zzzz yyyy", strict, &.{ 1, 5 });
    try index.expect("zzzz rue de yyyy", strict, &.{});
    try index.expect("rue berlin", .{ .prefix = false, .typos = 0, .drop_words = false }, &.{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "rue de rivoli zzzz yyyy", strict);
    try std.testing.expectEqual(@as(u8, 2), result.scores[0].missing);
}

test "typos are found when the query would otherwise come up short" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("mian", .{ .prefix = false }, &.{ 0, 3, 6 }); // two letters swapped
    try index.expect("pariz", .{ .prefix = false }, &.{ 1, 3, 5 });
    try index.expect("hauptstrase", .{ .prefix = false }, &.{2});
    try index.expect("haupstrase", .{ .prefix = false }, &.{2}); // two typos in a long word
    try index.expect("rue rivolli", .{}, &.{5});
    try index.expect("rue pariz", .{}, &.{ 1, 5 });
    // Short words get no typos.
    try index.expect("ruu", .{ .prefix = false }, &.{});
    // A typo in a word that is still being typed.
    try index.expect("sprngf", .{}, &.{0});
    // Off when asked.
    try index.expect("mian", strict, &.{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try index.segment.search(arena.allocator(), "pariz", .{ .prefix = false });
    for (result.scores) |score| try std.testing.expectEqual(@as(u8, 1), score.typos);
}

test "a match without typos always comes before one with" {
    var index = try TestIndex.init(&.{
        "Maine Road|A", // 0: one typo from "main"
        "Main Road|B", // 1
        "Mann Road|C", // 2: one typo
    }, .{});
    defer index.deinit();
    try index.expect("main", .{ .prefix = false, .typos_below = fill }, &.{ 1, 0, 2 });
    try index.expect("main road", .{ .prefix = false, .typos_below = fill }, &.{ 1, 0, 2 });
    // Enough matches without typos: none are looked for.
    try index.expect("main", .{ .prefix = false, .typos_below = fill, .limit = 1 }, &.{1});
    try index.expect("main", .{ .prefix = false, .typos_below = 2 }, &.{ 1, 0, 2 });
    // By default one match as typed is enough.
    try index.expect("main", .{ .prefix = false }, &.{1});
    try index.expect("main road", .{ .prefix = false }, &.{1});
}

test "the limit cuts the list and says so" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var options = strict;
    options.limit = 2;
    const cut = try index.segment.search(arena.allocator(), "paris", options);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, cut.docs);
    try std.testing.expect(!cut.exhaustive);
    options.limit = 3;
    const whole = try index.segment.search(arena.allocator(), "paris", options);
    try std.testing.expectEqual(@as(usize, 3), whole.docs.len);
    try std.testing.expect(whole.exhaustive);
    options.limit = 1;
    const pair = try index.segment.search(arena.allocator(), "rue paris", options);
    try std.testing.expectEqualSlices(u32, &.{1}, pair.docs);
    try std.testing.expect(!pair.exhaustive);
}

test "the way text was split is kept with the segment" {
    var index = try TestIndex.init(&.{"O'Brien Road|Cork"}, .{ .split = .whitespace });
    defer index.deinit();
    try index.expect("obrien", strict, &.{0});
    try index.expect("o'brien", strict, &.{0});
    try index.expect("brien", strict, &.{});
}

test "a word across many blocks" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{"text"}, .{});
    defer builder.deinit();
    for (0..2000) |i| {
        _ = try builder.add("", &.{if (i % 3 == 0) "common rare" else "common"});
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var segment = try Segment.init(allocator, bytes);
    defer segment.deinit(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const result = try segment.search(arena.allocator(), "common rare", .{ .prefix = false, .typos = 0, .limit = 1000 });
    try std.testing.expectEqual(@as(usize, 667), result.docs.len);
    for (result.docs, 0..) |doc, i| try std.testing.expectEqual(@as(u32, @intCast(i * 3)), doc);
    try std.testing.expect(result.exhaustive);

    // Every document is as good as a document can be, so the scan stops at the limit.
    const few = try segment.search(arena.allocator(), "common rare", .{ .prefix = false, .typos = 0, .limit = 5 });
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 6, 9, 12 }, few.docs);
    try std.testing.expect(!few.exhaustive);
}

test "bytes that are not a segment are refused" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, ""));
    try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, "ZSEG0002 but nothing else of use ZSEG0002"));

    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    // Cutting the file anywhere must fail cleanly.
    var len: usize = 0;
    while (len < index.bytes.len) : (len += 7) {
        try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, index.bytes[0..len]));
    }
}

test "a repeated word is found where it has two places, in the better field first" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{ "name", "alt" }, .{});
    defer builder.deinit();
    // "vej" is common in `name`, which gives it neighbour lists there, and rare in `alt`.
    builder.pair_min_docs = 2;
    _ = try builder.add("0", &.{ "", "vej vej" });
    _ = try builder.add("1", &.{ "vej vej", "" });
    _ = try builder.add("2", &.{ "vej nord", "" });
    _ = try builder.add("3", &.{ "syd vej", "" });
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Both ways of reading a query of two words must agree: the streams, and every document.
    for ([_]Tuning{ .{ .streams_from = 0, .probe_steps = 0, .streams_work = 1000, .open_work = 0 }, .{ .streams_from = std.math.maxInt(u64) } }) |tuning| {
        const best = try index.search(arena.allocator(), "vej vej", .{ .limit = 1, .prefix = false, .tuning = tuning });
        try std.testing.expectEqualSlices(u32, &.{1}, best.docs);
        try std.testing.expect(!best.exhaustive);
        const all = try index.search(arena.allocator(), "vej vej", .{ .prefix = false, .tuning = tuning });
        // The two with a second place, by field, then the two without.
        try std.testing.expectEqualSlices(u32, &.{ 1, 0, 2, 3 }, all.docs);
        try std.testing.expectEqual(@as(u8, 0), all.scores[1].missing);
        try std.testing.expectEqual(@as(u8, 1), all.scores[2].missing);
    }
}

test "quoted phrase queries require exact adjacent ordered tokens in one field" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{ "title", "body" }, .{});
    defer builder.deinit();
    _ = try builder.add("0", &.{ "welcome to new york city", "pizza guide" });
    _ = try builder.add("1", &.{ "york new city", "pizza guide" });
    _ = try builder.add("2", &.{ "new big york", "pizza guide" });
    _ = try builder.add("3", &.{ "new", "york pizza" });
    _ = try builder.add("4", &.{ "new yorkshire terrier", "pizza" });
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var seg = try Segment.init(allocator, bytes);
    defer seg.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Only doc 0 has adjacent ordered "new york" in a single field; "new yorkshire" is rejected because quoted words are exact.
    const r1 = try seg.search(arena.allocator(), "\"new york\"", .{});
    try std.testing.expectEqualSlices(u32, &.{0}, r1.docs);

    // Mixed phrase + unquoted word.
    const r2 = try seg.search(arena.allocator(), "pizza \"new york\"", .{});
    try std.testing.expectEqualSlices(u32, &.{0}, r2.docs);

    // Three-word phrase matches doc 0 only.
    const r3 = try seg.search(arena.allocator(), "\"new york city\"", .{});
    try std.testing.expectEqualSlices(u32, &.{0}, r3.docs);

    // Non-existent phrase returns empty (never drops words from inside a phrase).
    const r4 = try seg.search(arena.allocator(), "\"york pizza\"", .{});
    try std.testing.expectEqualSlices(u32, &.{3}, r4.docs);
    const r5 = try seg.search(arena.allocator(), "\"city new\"", .{});
    try std.testing.expectEqual(@as(usize, 0), r5.docs.len);
}

test "CJK bigram indexing matches contiguous bigrams without cross-text false positives" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{"text"}, .{ .cjk_bigrams = true });
    defer builder.deinit();
    _ = try builder.add("0", &.{"東京都渋谷区"});
    _ = try builder.add("1", &.{"京都府"});
    _ = try builder.add("2", &.{"東京と都内"}); // has 京 and 都 separately, never adjacent 京都
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var seg = try Segment.init(allocator, bytes);
    defer seg.deinit(allocator);
    try std.testing.expect(seg.config.cjk_bigrams);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Doc 1 ("京都府") ranks ahead of Doc 0 ("東京都渋谷区") because "京都" starts the value (edges=1 vs 2); Doc 2 is excluded.
    const r = try seg.search(arena.allocator(), "京都", .{ .prefix = false, .typos = 0 });
    try std.testing.expectEqualSlices(u32, &.{ 1, 0 }, r.docs);
}

test "BM25 tie-breaking ranks higher TF and rarer IDF ahead on equal rule scores" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{"text"}, .{});
    defer builder.deinit();
    _ = try builder.add("0", &.{"alpha rust beta"}); // tf(rust)=1, middle
    _ = try builder.add("1", &.{"alpha rust rust rust beta"}); // tf(rust)=3, middle -> better BM25
    _ = try builder.add("2", &.{"alpha the beta"});
    _ = try builder.add("3", &.{"alpha the gamma"});
    _ = try builder.add("4", &.{"alpha the quantum beta"});
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var seg = try Segment.init(allocator, bytes);
    defer seg.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Higher TF wins tie-break when `bm25 = true`.
    const tf_res = try seg.search(arena.allocator(), "rust", .{ .prefix = false, .typos = 0, .bm25 = true });
    try std.testing.expectEqualSlices(u32, &.{ 1, 0 }, tf_res.docs);
    try std.testing.expect(tf_res.scores[0].bm25_penalty < tf_res.scores[1].bm25_penalty);

    // IDF tie-break on drop_words: "the quantum" with a missing word keeps rare "quantum" over common "the".
    const idf_res = try seg.search(arena.allocator(), "the quantum zzzmissing", .{ .prefix = false, .typos = 0, .bm25 = true });
    try std.testing.expect(idf_res.docs.len > 0);
    try std.testing.expectEqual(@as(u32, 4), idf_res.docs[0]);
}

test "twoWords honors infix = .always and takeByClass honors newest_first" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, &.{"text"}, .{});
    defer builder.deinit();
    _ = try builder.add("0", &.{"supernova starlight"});
    _ = try builder.add("1", &.{"alpha beta"});
    _ = try builder.add("2", &.{"alpha beta"});
    _ = try builder.add("3", &.{"alpha beta"});
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var seg = try Segment.init(allocator, bytes);
    defer seg.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Two-word query with infix = .always must match "nova light" inside "supernova starlight".
    const inf = try seg.search(arena.allocator(), "nova light", .{ .infix = .always, .prefix = false, .typos = 0 });
    try std.testing.expectEqualSlices(u32, &.{0}, inf.docs);

    // Equal-score docs with newest_first = true must return highest doc IDs first.
    const nf = try seg.search(arena.allocator(), "alpha", .{ .prefix = false, .typos = 0, .limit = 2, .newest_first = true });
    try std.testing.expectEqualSlices(u32, &.{ 3, 2 }, nf.docs);
}

test "a filter of lists alone is read a word of documents at a time" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x11575);
    const random = prng.random();

    // More than two windows, and an end inside a word; then sizes around one window.
    for ([_]u32{ 150_001, 65_536, 65_537, 64, 1 }) |doc_count| {
        const removed_from = 37;
        const Set = struct {
            has: []bool,
            list: []const u8,

            fn make(a: Allocator, r: std.Random, docs: u32, one_in: u32) !@This() {
                const has = try a.alloc(bool, docs);
                var numbers: std.ArrayList(u32) = .empty;
                for (has, 0..) |*slot, doc| {
                    slot.* = r.uintLessThan(u32, one_in) == 0;
                    if (slot.*) try numbers.append(a, @intCast(doc));
                }
                if (numbers.items.len == 0) {
                    has[0] = true;
                    try numbers.append(a, 0);
                }
                var bytes: std.ArrayList(u8) = .empty;
                try postings.encode(a, numbers.items, &bytes);
                return .{ .has = has, .list = bytes.items };
            }
        };
        const a = try Set.make(arena, random, doc_count, 2);
        const b = try Set.make(arena, random, doc_count, 3);
        const c = try Set.make(arena, random, doc_count, 2);
        const x = try Set.make(arena, random, doc_count, 5);
        const y = try Set.make(arena, random, doc_count, 900);
        const removed = try arena.alloc(u64, (doc_count + removed_from) / 64 + 1);
        for (removed) |*word| word.* = random.int(u64) & random.int(u64) & random.int(u64);

        const Never = struct {
            fn passes(_: *const anyopaque, _: u32) bool {
                unreachable;
            }
        };
        const either_and_c = [_][]const []const u8{ &.{ a.list, b.list }, &.{c.list} };
        for ([_]usize{ 0, 1, 2 }) |groups| {
            for ([_]bool{ false, true }) |removing| {
                const allow = Allow{
                    .context = undefined,
                    .passes = Never.passes,
                    .required = either_and_c[0..groups],
                    .required_exact = true,
                    .excluded = &.{ x.list, y.list },
                    .deleted_bits = if (removing) removed else &.{},
                    .deleted_offset = if (removing) removed_from else 0,
                    .deleted_count = @intFromBool(removing),
                };
                var want: std.ArrayList(u32) = .empty;
                for (0..doc_count) |doc| {
                    if (groups > 0 and !a.has[doc] and !b.has[doc]) continue;
                    if (groups > 1 and !c.has[doc]) continue;
                    if (x.has[doc] or y.has[doc]) continue;
                    const bit = doc + removed_from;
                    if (removing and removed[bit / 64] >> @intCast(bit % 64) & 1 != 0) continue;
                    try want.append(arena, @intCast(doc));
                }
                const passing = try exactBits(arena, doc_count, allow, null);
                try std.testing.expect(passing.whole);
                try std.testing.expectEqual(want.items.len, countBits(passing.bits));
                for ([_]usize{ 0, 7, doc_count }) |limit| {
                    const n = @min(limit, want.items.len);
                    var first: std.ArrayList(u32) = .empty;
                    try takeBits(arena, passing.bits, limit, false, &first);
                    try std.testing.expectEqualSlices(u32, want.items[0..n], first.items);
                    var last: std.ArrayList(u32) = .empty;
                    try takeBits(arena, passing.bits, limit, true, &last);
                    std.mem.reverse(u32, last.items);
                    try std.testing.expectEqualSlices(u32, want.items[want.items.len - n ..], last.items);
                }
            }
        }
        // Long runs, with none and with a few left out, from any limit.
        for ([_][]const []const u8{ &.{}, &.{y.list} }) |few| {
            const nearly = try exactBits(arena, doc_count, .{ .context = undefined, .passes = Never.passes, .required_exact = true, .excluded = few }, null);
            var want: std.ArrayList(u32) = .empty;
            for (0..doc_count) |doc| if (few.len == 0 or !y.has[doc]) try want.append(arena, @intCast(doc));
            for ([_]usize{ 1, 63, 64, 65, 200, 70_000, doc_count }) |limit| {
                var got: std.ArrayList(u32) = .empty;
                try takeBits(arena, nearly.bits, limit, false, &got);
                try std.testing.expectEqualSlices(u32, want.items[0..@min(limit, want.items.len)], got.items);
            }
        }
        // With no group small enough to start from, no document is asked about.
        const all = try everyDocument(arena, doc_count, .{ .context = undefined, .passes = Never.passes, .required_exact = true, .excluded = &.{x.list} }, std.math.maxInt(usize), null);
        const counted = try everyDocumentCounted(arena, doc_count, .{ .context = undefined, .passes = Never.passes, .required_exact = true, .excluded = &.{x.list} }, 3, null, false);
        try std.testing.expectEqual(all.docs.len, counted.found);
        try std.testing.expectEqualSlices(u32, all.docs[0..@min(3, all.docs.len)], counted.docs);
    }
}

test "long lists that share little are put together as bits, with the same result" {
    const allocator = std.testing.allocator;
    var random_source = std.Random.DefaultPrng.init(5);
    const random = random_source.random();
    var builder = try Builder.init(allocator, &.{"name"}, .{});
    defer builder.deinit();
    // More than one window of documents, and "rue" is never beside "street".
    for (0..70_000) |i| {
        const both = i % 9001 == 0;
        const name = if (both) "rue de quay" else if (random.boolean()) (if (random.boolean()) "rue de" else "rue la") else (if (random.boolean()) "street de" else "quay la");
        _ = try builder.add("", &.{name});
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);

    const Odd = struct {
        fn passes(_: *const anyopaque, doc: u32) bool {
            return doc % 2 == 1;
        }
        fn bits(_: *const anyopaque, arena: Allocator, doc_count: u32, _: ?*Stop) Allocator.Error!?[]const u64 {
            const words = try arena.alloc(u64, (doc_count + 63) / 64);
            @memset(words, 0xaaaaaaaaaaaaaaaa);
            return words;
        }
    };
    for ([_][]const u8{ "rue de quay", "rue de la street", "rue street", "quay rue", "de rue la", "strete rue la" }) |text| {
        for ([_]?Allow{ null, .{ .context = undefined, .passes = Odd.passes }, .{ .context = undefined, .passes = Odd.passes, .whole = .{ .context = undefined, .bits = Odd.bits } } }) |allow| {
            for ([_]usize{ 5, std.math.maxInt(usize) }) |limit| {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                var options = SearchOptions{ .limit = limit, .allow = allow, .tuning = .{ .settle_after = std.math.maxInt(u32) } };
                const walked = try index.search(arena.allocator(), text, options);
                options.tuning.settle_after = 0;
                const settled = try index.search(arena.allocator(), text, options);
                try std.testing.expectEqualSlices(u32, walked.docs, settled.docs);
                try std.testing.expectEqualSlices(Score, walked.scores, settled.scores);
                try std.testing.expectEqual(walked.exhaustive, settled.exhaustive);
            }
        }
    }
}

test "ordered runs are sorted by putting them together" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var random_source = std.Random.DefaultPrng.init(6);
    const random = random_source.random();
    const score = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
    for ([_]usize{ 0, 1, 2, 3, 5, 8, 16, 17, 40 }) |runs| {
        for ([_]bool{ false, true }) |newest_first| {
            const order = HitOrder{ .newest_first = newest_first };
            var found: std.ArrayList(Found) = .empty;
            for (0..runs) |_| {
                const first = found.items.len;
                for (0..random.uintLessThan(usize, 60)) |_| try found.append(arena.allocator(), .{ .key = random.uintLessThan(u64, 4), .doc = random.uintLessThan(u32, 200), .score = score });
                std.sort.pdq(Found, found.items[first..], order, Found.before);
            }
            const wanted = try arena.allocator().dupe(Found, found.items);
            std.sort.pdq(Found, wanted, order, Found.before);
            try sortRuns(arena.allocator(), found.items, order);
            for (wanted, found.items) |a, b| try std.testing.expect(a.key == b.key and a.doc == b.doc);
        }
    }
}

test "a word is found while it is typed, whatever its stem is" {
    var index = try TestIndex.init(&.{ "running shoes|", "national park|", "happiness|", "the universities|", "runner bean|" }, .{ .stem = .english });
    defer index.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, u32 }{
        .{ "running shoes", 0 }, .{ "national", 1 }, .{ "happiness", 2 }, .{ "universities", 3 },
    }) |case| {
        for (3..case[0].len + 1) |end| {
            const typed = case[0][0..end];
            if (typed[end - 1] == ' ') continue;
            const got = try index.segment.search(arena, typed, .{ .limit = 10, .typos = 0 });
            var there = false;
            for (got.docs) |doc| there = there or doc == case[1];
            if (!there) {
                std.debug.print("not found by \"{s}\"\n", .{typed});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "typos and unfinished words can be for some fields only" {
    var index = try TestIndex.init(&.{ "copper|lantern", "lantern|copper", "coppers|x" }, .{});
    defer index.deinit();
    try index.expect("coper", .{ .limit = 10 }, &.{ 0, 2, 1 });
    try index.expect("coper", .{ .limit = 10, .field_typos = &.{ 1, 0 }, .prefix = false, .typos = 1 }, &.{0});
    try index.expect("coper", .{ .limit = 10, .field_typos = &.{ 0, 2 }, .prefix = false }, &.{1});
    try index.expect("copp", .{ .limit = 10, .typos = 0, .field_prefix = &.{ false, true } }, &.{1});
    try index.expect("copp", .{ .limit = 10, .typos = 0, .field_prefix = &.{ true, false } }, &.{ 0, 2 });
    try index.expect("lantern co", .{ .limit = 10, .typos = 0, .drop_words = false, .field_prefix = &.{ true, false } }, &.{0});
    // More than there is room for is not asked of a field.
    try index.expect("coper", .{ .limit = 10, .typos = 0, .field_typos = &.{ 2, 2 }, .prefix = false }, &.{});
}

test "patterns in any script, with a sign for one character" {
    var index = try TestIndex.init(&.{ "Москва|", "Müller|", "мост|", "miller|", "мода|" }, .{});
    defer index.deinit();
    try index.expect("МОС*", .{ .limit = 10 }, &.{ 0, 2 });
    try index.expect("м?ст", .{ .limit = 10 }, &.{2});
    try index.expect("мо??", .{ .limit = 10 }, &.{ 2, 4 });
    try index.expect("*ква", .{ .limit = 10 }, &.{0});
    try index.expect("мо?", .{ .limit = 10, .typos = 0 }, &.{});
    try index.expect("Mü?ler", .{ .limit = 10 }, &.{1});
    try index.expect("m?ller", .{ .limit = 10 }, &.{ 1, 3 });
}
