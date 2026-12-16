//! A segment: an immutable piece of an index, written once and then only read.
//!
//! A segment holds a set of documents, and for each indexed field a term dictionary and the
//! posting lists it points at. It is one contiguous run of bytes that is read in place, so a
//! segment file can be memory-mapped and searched without loading it.
//!
//! Layout:
//!
//!     magic
//!     stored documents, back to back
//!     one u64 offset per document, plus one for the end
//!     for each field: its posting lists, then its term dictionary
//!     footer: how text was split, the document count, and where each part above lives
//!     footer length (u32), magic
//!
//! Document ids are positions: the first document added is 0. Search returns ids in ascending
//! order, so documents should be added best first.
const std = @import("std");
const analysis = @import("analysis.zig");
const fst = @import("fst.zig");
const postings = @import("postings.zig");

const Allocator = std.mem.Allocator;

const magic = "ZSEG0001";

pub const Error = error{InvalidSegment};

/// Collects documents in memory and writes them out as one segment.
pub const Builder = struct {
    allocator: Allocator,
    /// Owns field names and term strings.
    arena: std.heap.ArenaAllocator,
    config: analysis.Config,
    fields: []Field,
    stored: std.ArrayList(u8) = .empty,
    offsets: std.ArrayList(u64) = .empty,

    const Field = struct {
        name: []const u8,
        terms: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    };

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
        };
        // The arena is copied into the result last, once nothing more is allocated through `a`.
        return .{ .allocator = allocator, .arena = arena, .config = kept, .fields = fields };
    }

    pub fn deinit(self: *Builder) void {
        for (self.fields) |*field| {
            var lists = field.terms.valueIterator();
            while (lists.next()) |list| list.deinit(self.allocator);
            field.terms.deinit(self.allocator);
        }
        self.stored.deinit(self.allocator);
        self.offsets.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn count(self: *const Builder) u32 {
        return @intCast(self.offsets.items.len);
    }

    /// Adds a document and returns its id. `stored` is kept as it is and handed back for a hit;
    /// `values[i]` is the text of field `i` (empty when the document has none).
    pub fn add(self: *Builder, stored: []const u8, values: []const []const u8) !u32 {
        std.debug.assert(values.len == self.fields.len);
        if (self.offsets.items.len >= postings.no_more) return error.TooManyDocuments;
        const doc: u32 = @intCast(self.offsets.items.len);
        try self.offsets.append(self.allocator, self.stored.items.len);
        try self.stored.appendSlice(self.allocator, stored);

        var buf: [analysis.max_token_len]u8 = undefined;
        for (self.fields, values) |*field, value| {
            var tokenizer = analysis.Tokenizer.init(value, self.config);
            while (tokenizer.next(&buf)) |token| {
                const entry = try field.terms.getOrPut(self.allocator, token.text);
                if (!entry.found_existing) {
                    entry.key_ptr.* = try self.arena.allocator().dupe(u8, token.text);
                    entry.value_ptr.* = .empty;
                }
                const docs = entry.value_ptr;
                if (docs.items.len == 0 or docs.items[docs.items.len - 1] != doc) {
                    try docs.append(self.allocator, doc);
                }
            }
        }
        return doc;
    }

    /// Writes the segment and returns its bytes, which the caller owns. The builder can be
    /// thrown away afterwards.
    pub fn finish(self: *Builder) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var footer: std.ArrayList(u8) = .empty;
        defer footer.deinit(self.allocator);

        try out.appendSlice(self.allocator, magic);

        try putInt(self.allocator, &footer, u8, @backingInt(self.config.split));
        try putBytes(self.allocator, &footer, self.config.separators);
        try putBytes(self.allocator, &footer, self.config.index_symbols);
        try putInt(self.allocator, &footer, u32, self.count());

        try putInt(self.allocator, &footer, u64, out.items.len);
        try putInt(self.allocator, &footer, u64, self.stored.items.len);
        try out.appendSlice(self.allocator, self.stored.items);

        try putInt(self.allocator, &footer, u64, out.items.len);
        for (self.offsets.items) |offset| try putInt(self.allocator, &out, u64, offset);
        try putInt(self.allocator, &out, u64, self.stored.items.len);

        try putInt(self.allocator, &footer, u32, @intCast(self.fields.len));
        var terms: std.ArrayList([]const u8) = .empty;
        defer terms.deinit(self.allocator);
        for (self.fields) |*field| {
            terms.clearRetainingCapacity();
            var keys = field.terms.keyIterator();
            while (keys.next()) |key| try terms.append(self.allocator, key.*);
            std.mem.sort([]const u8, terms.items, {}, lessThan);

            const postings_start = out.items.len;
            var dictionary = try fst.Builder.init(self.allocator, .{});
            defer dictionary.deinit();
            for (terms.items) |term| {
                try dictionary.insert(term, out.items.len - postings_start);
                try postings.encode(self.allocator, field.terms.get(term).?.items, &out);
            }
            const postings_len = out.items.len - postings_start;

            const dictionary_bytes = try dictionary.finish();
            defer self.allocator.free(dictionary_bytes);
            const dictionary_start = out.items.len;
            try out.appendSlice(self.allocator, dictionary_bytes);

            try putBytes(self.allocator, &footer, field.name);
            try putInt(self.allocator, &footer, u64, postings_start);
            try putInt(self.allocator, &footer, u64, postings_len);
            try putInt(self.allocator, &footer, u64, dictionary_start);
            try putInt(self.allocator, &footer, u64, dictionary_bytes.len);
        }

        try out.appendSlice(self.allocator, footer.items);
        try putInt(self.allocator, &out, u32, @intCast(footer.items.len));
        try out.appendSlice(self.allocator, magic);
        return out.toOwnedSlice(self.allocator);
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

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

pub const SearchOptions = struct {
    /// Fields to search. Empty means every indexed field.
    fields: []const []const u8 = &.{},
    /// Treat the last word of the query as the start of a word, as someone still typing it.
    prefix: bool = true,
    limit: usize = 10,
};

pub const SearchResult = struct {
    /// Matching document ids in ascending order, at most `limit` of them.
    docs: []u32,
    /// True when every match is in `docs`; false when the limit cut the list short.
    complete: bool,
};

/// A segment opened for reading.
pub const Segment = struct {
    data: []const u8,
    config: analysis.Config,
    doc_count: u32,
    stored: []const u8,
    offsets: []const u8,
    fields: []Field,

    pub const Field = struct {
        name: []const u8,
        postings: []const u8,
        dictionary: fst.Fst,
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

        const split = std.enums.fromInt(analysis.Split, try footer.int(u8)) orelse return error.InvalidSegment;
        const separators = try footer.bytes();
        const index_symbols = try footer.bytes();
        const doc_count = try footer.int(u32);
        const stored = try part(data, try footer.int(u64), try footer.int(u64));
        const offsets = try part(data, try footer.int(u64), (@as(u64, doc_count) + 1) * 8);

        const fields = try allocator.alloc(Field, try footer.int(u32));
        errdefer allocator.free(fields);
        for (fields) |*slot| {
            const name = try footer.bytes();
            const field_postings = try part(data, try footer.int(u64), try footer.int(u64));
            const dictionary = try part(data, try footer.int(u64), try footer.int(u64));
            slot.* = .{
                .name = name,
                .postings = field_postings,
                .dictionary = fst.Fst.init(dictionary) catch return error.InvalidSegment,
            };
        }
        return .{
            .data = data,
            .config = .{ .split = split, .separators = separators, .index_symbols = index_symbols },
            .doc_count = doc_count,
            .stored = stored,
            .offsets = offsets,
            .fields = fields,
        };
    }

    pub fn deinit(self: *Segment, allocator: Allocator) void {
        allocator.free(self.fields);
        self.* = undefined;
    }

    /// The bytes stored for a document.
    pub fn document(self: *const Segment, doc: u32) []const u8 {
        const start = std.mem.readInt(u64, self.offsets[@as(usize, doc) * 8 ..][0..8], .little);
        const end = std.mem.readInt(u64, self.offsets[(@as(usize, doc) + 1) * 8 ..][0..8], .little);
        return self.stored[@intCast(start)..@intCast(end)];
    }

    pub fn field(self: *const Segment, name: []const u8) ?*const Field {
        for (self.fields) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }

    /// Documents that contain every word of the query, in any of the searched fields. Memory
    /// for the search and for the result comes from `arena`: free it all at once afterwards.
    pub fn search(self: *const Segment, arena: Allocator, query: []const u8, options: SearchOptions) !SearchResult {
        const none = SearchResult{ .docs = &.{}, .complete = true };

        var searched: std.ArrayList(*const Field) = .empty;
        if (options.fields.len == 0) {
            for (self.fields) |*candidate| try searched.append(arena, candidate);
        } else {
            for (options.fields) |name| {
                if (self.field(name)) |found| try searched.append(arena, found);
            }
        }
        if (searched.items.len == 0) return none;

        var words: std.ArrayList([]const u8) = .empty;
        var tokenizer = analysis.Tokenizer.init(query, self.config);
        var buf: [analysis.max_token_len]u8 = undefined;
        while (tokenizer.next(&buf)) |token| try words.append(arena, try arena.dupe(u8, token.text));
        if (words.items.len == 0) return none;

        // One union per word: every posting list, in every searched field, of a term the word
        // matches. A document has to be in all of the unions.
        const unions = try arena.alloc(Union, words.items.len);
        for (unions, words.items, 0..) |*word_union, word, i| {
            var lists: std.ArrayList(postings.Iterator) = .empty;
            const as_prefix = options.prefix and i == words.items.len - 1;
            for (searched.items) |candidate| {
                if (as_prefix) {
                    const automaton = fst.Prefix{ .prefix = word };
                    var stream = candidate.dictionary.search(&automaton);
                    while (stream.next()) |entry| {
                        try lists.append(arena, postings.Iterator.init(candidate.postings[@intCast(entry.value)..]));
                    }
                } else if (candidate.dictionary.get(word)) |offset| {
                    try lists.append(arena, postings.Iterator.init(candidate.postings[@intCast(offset)..]));
                }
            }
            if (lists.items.len == 0) return none;
            word_union.* = try Union.init(arena, lists.items);
        }
        // Lead with the rarest word: it rules documents out fastest.
        std.mem.sort(Union, unions, {}, Union.cheaper);

        var docs: std.ArrayList(u32) = .empty;
        const lead = &unions[0];
        var candidate = lead.current();
        next_candidate: while (candidate != postings.no_more) {
            for (unions[1..]) |*other| {
                const reached = other.advance(candidate);
                if (reached != candidate) {
                    candidate = lead.advance(reached);
                    continue :next_candidate;
                }
            }
            if (docs.items.len == options.limit) return .{ .docs = docs.items, .complete = false };
            try docs.append(arena, candidate);
            candidate = lead.advance(candidate + 1);
        }
        return .{ .docs = docs.items, .complete = true };
    }
};

/// The documents in any of several posting lists, in order, without duplicates. A min-heap keeps
/// the list with the smallest current document on top.
const Union = struct {
    lists: []postings.Iterator,
    /// Indexes into `lists`, ordered as a heap on each list's current document.
    heap: []u32,
    heap_len: usize,
    /// Total length of the lists: an upper bound on how many documents the union holds.
    cost: u64,

    fn init(arena: Allocator, lists: []postings.Iterator) !Union {
        const heap = try arena.alloc(u32, lists.len);
        var self = Union{ .lists = lists, .heap = heap, .heap_len = 0, .cost = 0 };
        for (lists, 0..) |*list, i| {
            self.cost += list.len();
            if (list.next() == postings.no_more) continue;
            heap[self.heap_len] = @intCast(i);
            self.heap_len += 1;
        }
        var i = self.heap_len / 2;
        while (i > 0) {
            i -= 1;
            self.siftDown(i);
        }
        return self;
    }

    fn cheaper(_: void, a: Union, b: Union) bool {
        return a.cost < b.cost;
    }

    fn docAt(self: *const Union, slot: usize) u32 {
        return self.lists[self.heap[slot]].doc;
    }

    fn siftDown(self: *Union, start: usize) void {
        var parent = start;
        while (true) {
            var smallest = parent;
            const left = 2 * parent + 1;
            const right = left + 1;
            if (left < self.heap_len and self.docAt(left) < self.docAt(smallest)) smallest = left;
            if (right < self.heap_len and self.docAt(right) < self.docAt(smallest)) smallest = right;
            if (smallest == parent) return;
            std.mem.swap(u32, &self.heap[parent], &self.heap[smallest]);
            parent = smallest;
        }
    }

    /// The document the union is on, or `no_more`.
    fn current(self: *const Union) u32 {
        return if (self.heap_len == 0) postings.no_more else self.docAt(0);
    }

    /// Moves to the first document at or after `target`.
    fn advance(self: *Union, target: u32) u32 {
        while (self.heap_len > 0 and self.docAt(0) < target) {
            if (self.lists[self.heap[0]].advance(target) == postings.no_more) {
                self.heap_len -= 1;
                self.heap[0] = self.heap[self.heap_len];
            }
            self.siftDown(0);
        }
        return self.current();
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
    }
};

const streets = [_][]const u8{
    "Main Street|Springfield",
    "Rue de la Paix|Paris",
    "Hauptstraße|Berlin",
    "Main Avenue|Paris",
    "Unter den Linden|Berlin",
    "Rue de Rivoli|Paris",
    "Mainzer Landstraße|Frankfurt am Main",
};

test "documents come back as stored" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, streets.len), index.segment.doc_count);
    for (streets, 0..) |doc, i| try std.testing.expectEqualStrings(doc, index.segment.document(@intCast(i)));
}

test "every word of the query must match" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    const exact = SearchOptions{ .prefix = false };
    try index.expect("main", exact, &.{ 0, 3, 6 });
    try index.expect("main paris", exact, &.{3});
    try index.expect("paris main", exact, &.{3});
    try index.expect("rue paris", exact, &.{ 1, 5 });
    try index.expect("rue berlin", exact, &.{});
    try index.expect("nothing", exact, &.{});
    try index.expect("", exact, &.{});
    try index.expect(" ,; ", exact, &.{});
}

test "the last word is a prefix" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("mai", .{}, &.{ 0, 3, 6 });
    try index.expect("main", .{}, &.{ 0, 3, 6 }); // "mainzer" too
    try index.expect("mainz", .{}, &.{6});
    try index.expect("rue de r", .{}, &.{ 1, 5 }); // "r" starts "rue" as well as "rivoli"
    try index.expect("rue de ri", .{}, &.{5});
    try index.expect("r", .{}, &.{ 1, 5 });
    // Only the last word is a prefix.
    try index.expect("mai paris", .{}, &.{});
    try index.expect("mai", .{ .prefix = false }, &.{});
}

test "accents and case do not matter" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    try index.expect("HAUPTSTRASSE", .{ .prefix = false }, &.{2});
    try index.expect("hauptstraße", .{ .prefix = false }, &.{2});
    try index.expect("landstrasse frankfurt", .{}, &.{6});
}

test "a search can be limited to some fields" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    const exact = SearchOptions{ .prefix = false };
    try index.expect("main", .{ .prefix = false, .fields = &.{"name"} }, &.{ 0, 3 });
    try index.expect("main", .{ .prefix = false, .fields = &.{"city"} }, &.{6});
    try index.expect("main", .{ .prefix = false, .fields = &.{"missing"} }, &.{});
    try index.expect("paris", exact, &.{ 1, 3, 5 });
}

test "the limit cuts the list and says so" {
    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cut = try index.segment.search(arena.allocator(), "paris", .{ .limit = 2 });
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, cut.docs);
    try std.testing.expect(!cut.complete);
    const whole = try index.segment.search(arena.allocator(), "paris", .{ .limit = 3 });
    try std.testing.expectEqual(@as(usize, 3), whole.docs.len);
    try std.testing.expect(whole.complete);
}

test "the way text was split is kept with the segment" {
    var index = try TestIndex.init(&.{"O'Brien Road|Cork"}, .{ .split = .whitespace });
    defer index.deinit();
    try index.expect("obrien", .{ .prefix = false }, &.{0});
    try index.expect("o'brien", .{ .prefix = false }, &.{0});
    try index.expect("brien", .{ .prefix = false }, &.{});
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
    const result = try segment.search(arena.allocator(), "common rare", .{ .prefix = false, .limit = 1000 });
    try std.testing.expectEqual(@as(usize, 667), result.docs.len);
    for (result.docs, 0..) |doc, i| try std.testing.expectEqual(@as(u32, @intCast(i * 3)), doc);
    try std.testing.expect(result.complete);
}

test "bytes that are not a segment are refused" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, ""));
    try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, "ZSEG0001 but nothing else of use ZSEG0001"));

    var index = try TestIndex.init(&streets, .{});
    defer index.deinit();
    // Cutting the file anywhere must fail cleanly.
    var len: usize = 0;
    while (len < index.bytes.len) : (len += 7) {
        try std.testing.expectError(error.InvalidSegment, Segment.init(allocator, index.bytes[0..len]));
    }
}
