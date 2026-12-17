//! A whole query on one segment: text, a filter, an order, facets, grouping and a page.
//!
//! What happens, in order:
//!
//! 1. The filter decides which documents exist for this query. The text search goes as if the
//!    others were not in the index, so typos are allowed and words are left out by what is
//!    left after filtering. Text with no words in it matches every document.
//! 2. Facets are counted over every document that matches.
//! 3. The matches are put in order: by each of `sort` in turn, then by document id. With no
//!    `sort` that is by relevance. A document with no value for a sort comes after those that
//!    have one, whichever way the sort goes.
//! 4. With `group_by`, documents with the same value in that column are gathered behind the
//!    first of them, at most `group_limit` each. A document with no value is a group alone.
//! 5. `offset` and `limit` take a page: of groups when grouping, else of documents.
const std = @import("std");
const analysis = @import("analysis.zig");
const columns = @import("columns.zig");
const filter_mod = @import("filter.zig");
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Segment = segment.Segment;
const Score = segment.Score;

pub const SortBy = union(enum) {
    /// Best match first.
    relevance,
    column: struct { name: []const u8, descending: bool = false },
    /// How far the document's point in a geo column is from a point, nearest first.
    distance: struct { column: []const u8, from: [2]f64, descending: bool = false },
};

pub const FacetRequest = struct {
    column: []const u8,
    /// How many of the most common values to return.
    limit: usize = 10,
};

pub const Options = struct {
    /// How the text is searched. Its `limit` and `allow` are not used: see `limit` and `filter`.
    search: segment.SearchOptions = .{},
    filter: ?filter_mod.Expr = null,
    sort: []const SortBy = &.{},
    facets: []const FacetRequest = &.{},
    group_by: ?[]const u8 = null,
    group_limit: usize = 1,
    offset: usize = 0,
    limit: usize = 10,
    /// Count every match even when the page could be had for less.
    count: bool = false,
};

pub const Group = struct {
    /// The group's documents are `docs[first..][0..len]`.
    first: usize,
    len: usize,
};

pub const FacetValue = struct {
    value: union(enum) { keyword: []const u8, int: i64, float: f64 },
    count: u64,
};

pub const Stats = struct {
    count: u64 = 0,
    min: f64 = 0,
    max: f64 = 0,
    sum: f64 = 0,
};

pub const Facet = struct {
    column: []const u8,
    /// The most common values, most common first; of two as common, the smaller first.
    values: []const FacetValue,
    /// How many different values the matching documents have.
    distinct: usize,
    /// For a column of numbers.
    stats: ?Stats = null,
};

pub const Result = struct {
    /// The page, in order.
    docs: []const u32,
    scores: []const Score,
    /// With `group_by`: the page's groups.
    groups: []const Group = &.{},
    /// How many documents match. When `found_exact` is false there are at least this many.
    found: usize,
    found_exact: bool,
    /// With `group_by`: how many groups there are in all.
    found_groups: usize = 0,
    facets: []const Facet = &.{},
};

pub const Error = filter_mod.Error || error{ InvalidRules, TooManyFields };

pub fn run(arena: Allocator, index: *const Segment, text: []const u8, options: Options) !Result {
    var compiled: ?filter_mod.Filter = null;
    if (options.filter) |expr| {
        // A filter that passes everything is no filter.
        if (expr.nodes[expr.root] != .all) compiled = try filter_mod.Filter.init(arena, expr, index);
    }

    // Checked before any work, so that a query that cannot be answered always says so.
    const sort_columns = try arena.alloc(?*const columns.Column, options.sort.len);
    for (options.sort, sort_columns) |by, *slot| {
        slot.* = switch (by) {
            .relevance => null,
            .column => |it| column: {
                const column = index.column(it.name) orelse return error.UnknownColumn;
                if (column.kind == .geo) return error.WrongType;
                break :column column;
            },
            .distance => |it| column: {
                const column = index.column(it.column) orelse return error.UnknownColumn;
                if (column.kind != .geo) return error.WrongType;
                break :column column;
            },
        };
    }
    const facet_columns = try arena.alloc(*const columns.Column, options.facets.len);
    for (options.facets, facet_columns) |request, *slot| {
        slot.* = index.column(request.column) orelse return error.UnknownColumn;
        if (slot.*.kind == .geo) return error.WrongType;
    }
    var group_column: ?*const columns.Column = null;
    if (options.group_by) |name| {
        group_column = index.column(name) orelse return error.UnknownColumn;
        if (group_column.?.kind == .geo) return error.WrongType;
    }

    const by_relevance = options.sort.len == 0 or (options.sort.len == 1 and options.sort[0] == .relevance);
    const everything = !by_relevance or options.facets.len > 0 or group_column != null or options.count;
    const page_end = options.offset +| options.limit;

    var words = analysis.Tokenizer.init(text, index.config);
    var buf: [analysis.max_token_len]u8 = undefined;
    const has_words = words.next(&buf) != null;

    var docs: []const u32 = &.{};
    var scores: []const Score = &.{};
    var exact = true;
    // How many match, when that is known without reading them all.
    var known: ?usize = null;
    if (has_words) {
        var search = options.search;
        // Typos are decided by the page asked for, however many matches are read.
        search.typos_below = @min(search.typos_below, @max(page_end, 1));
        search.limit = if (everything) std.math.maxInt(usize) else page_end;
        search.allow = if (compiled) |*made| made.allow() else null;
        const result = try index.search(arena, text, search);
        docs = result.docs;
        scores = result.scores;
        exact = result.exhaustive;
    } else {
        const all = try segment.everyDocument(
            arena,
            index.doc_count,
            if (compiled) |*made| made.allow() else null,
            if (everything) std.math.maxInt(usize) else page_end,
        );
        // With no filter every document matches, however few are read.
        if (all.more) {
            if (compiled == null) known = index.doc_count else exact = false;
        }
        docs = all.docs;
        const none = try arena.alloc(Score, docs.len);
        @memset(none, .{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 });
        scores = none;
    }

    var result = Result{ .docs = &.{}, .scores = &.{}, .found = known orelse docs.len, .found_exact = exact };

    const facets = try arena.alloc(Facet, options.facets.len);
    for (options.facets, facet_columns, facets) |request, column, *slot| slot.* = try facet(arena, column, request, docs);
    result.facets = facets;

    // The order to return them in, as places in `docs`.
    var order = try arena.alloc(u32, docs.len);
    for (order, 0..) |*slot, i| slot.* = @intCast(i);
    if (!by_relevance) {
        const keys = try arena.alloc(u128, docs.len * options.sort.len);
        for (docs, scores, 0..) |doc, score, i| {
            for (options.sort, sort_columns, 0..) |by, column, k| {
                keys[i * options.sort.len + k] = sortKey(by, column, doc, score, options.search.rules);
            }
        }
        const Context = struct {
            keys: []const u128,
            width: usize,
            docs: []const u32,

            fn before(self: @This(), a: u32, b: u32) bool {
                const left = self.keys[a * self.width ..][0..self.width];
                const right = self.keys[b * self.width ..][0..self.width];
                for (left, right) |x, y| {
                    if (x != y) return x < y;
                }
                return self.docs[a] < self.docs[b];
            }
        };
        const context = Context{ .keys = keys, .width = options.sort.len, .docs = docs };
        if (group_column == null and page_end < order.len) {
            // Only the page needs to be in order: keep the best `page_end` in a heap with the
            // worst of them on top, then sort those.
            const heap = order[0..page_end];
            var i = heap.len / 2;
            while (i > 0) {
                i -= 1;
                siftDown(heap, i, context);
            }
            for (order[page_end..]) |place| {
                if (heap.len == 0 or !context.before(place, heap[0])) continue;
                heap[0] = place;
                siftDown(heap, 0, context);
            }
            order = heap;
        }
        std.sort.pdq(u32, order, context, Context.before);
    }

    var out_docs: std.ArrayList(u32) = .empty;
    var out_scores: std.ArrayList(Score) = .empty;
    if (group_column) |column| {
        const Members = struct { places: std.ArrayList(u32) = .empty };
        var groups: std.ArrayList(Members) = .empty;
        var by_value: std.StringHashMapUnmanaged(u32) = .empty;
        var key: std.ArrayList(u8) = .empty;
        for (order) |place| {
            key.clearRetainingCapacity();
            try groupKey(arena, column, docs[place], &key);
            if (key.items.len == 0) {
                try groups.append(arena, .{});
                try groups.items[groups.items.len - 1].places.append(arena, place);
                continue;
            }
            const entry = try by_value.getOrPut(arena, key.items);
            if (!entry.found_existing) {
                entry.key_ptr.* = try arena.dupe(u8, key.items);
                entry.value_ptr.* = @intCast(groups.items.len);
                try groups.append(arena, .{});
            }
            const members = &groups.items[entry.value_ptr.*];
            if (members.places.items.len < options.group_limit) try members.places.append(arena, place);
        }
        result.found_groups = groups.items.len;
        var page: std.ArrayList(Group) = .empty;
        const first = @min(options.offset, groups.items.len);
        const end = @min(page_end, groups.items.len);
        for (groups.items[first..end]) |members| {
            try page.append(arena, .{ .first = out_docs.items.len, .len = members.places.items.len });
            for (members.places.items) |place| {
                try out_docs.append(arena, docs[place]);
                try out_scores.append(arena, scores[place]);
            }
        }
        result.groups = page.items;
    } else {
        const first = @min(options.offset, order.len);
        const end = @min(page_end, order.len);
        for (order[first..end]) |place| {
            try out_docs.append(arena, docs[place]);
            try out_scores.append(arena, scores[place]);
        }
    }
    result.docs = out_docs.items;
    result.scores = out_scores.items;
    return result;
}

/// Restores a heap whose top is the entry that comes last, after the entry at `start` changed.
fn siftDown(heap: []u32, start: usize, context: anytype) void {
    var at = start;
    while (true) {
        var last = at;
        for ([_]usize{ 2 * at + 1, 2 * at + 2 }) |child| {
            if (child < heap.len and context.before(heap[last], heap[child])) last = child;
        }
        if (last == at) return;
        std.mem.swap(u32, &heap[at], &heap[last]);
        at = last;
    }
}

/// A number that orders documents by one sort: smaller comes first, and a document with no
/// value comes after every document that has one.
fn sortKey(by: SortBy, column: ?*const columns.Column, doc: u32, score: Score, rules: [5]segment.Rule) u128 {
    const missing: u128 = @as(u128, 1) << 64;
    switch (by) {
        .relevance => return score.keyBy(rules),
        .column => |it| {
            if (!column.?.has(doc)) return missing;
            const key = column.?.sortKey(doc);
            return if (it.descending) ~key else key;
        },
        .distance => |it| {
            const point = column.?.geo(doc) orelse return missing;
            const key = columns.floatKey(columns.distance(it.from, point));
            return if (it.descending) ~key else key;
        },
    }
}

/// What makes two documents the same group: empty for a document with no value.
fn groupKey(arena: Allocator, column: *const columns.Column, doc: u32, key: *std.ArrayList(u8)) !void {
    switch (column.kind) {
        .keyword => {
            var numbers = column.numbers(doc);
            while (numbers.next()) |number| try key.appendSlice(arena, std.mem.asBytes(&number));
        },
        .int => if (column.int(doc)) |value| try key.appendSlice(arena, std.mem.asBytes(&value)),
        .float => if (column.float(doc)) |value| try key.appendSlice(arena, std.mem.asBytes(&value)),
        .geo => unreachable,
    }
}

fn facet(arena: Allocator, column: *const columns.Column, request: FacetRequest, docs: []const u32) !Facet {
    var values: std.ArrayList(FacetValue) = .empty;
    var stats: ?Stats = null;
    switch (column.kind) {
        .keyword => {
            const counts = try arena.alloc(u64, column.count);
            @memset(counts, 0);
            for (docs) |doc| {
                var numbers = column.numbers(doc);
                while (numbers.next()) |number| counts[number] += 1;
            }
            for (counts, 0..) |count, number| {
                if (count > 0) try values.append(arena, .{ .value = .{ .keyword = column.text(@intCast(number)) }, .count = count });
            }
        },
        .int, .float => {
            // Keyed by the bits of the value, which tells every value apart.
            var counts: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty;
            var all = Stats{};
            for (docs) |doc| {
                const number = column.number(doc) orelse continue;
                const bits: u64 = if (column.kind == .int) @bitCast(column.int(doc).?) else @bitCast(number);
                const entry = try counts.getOrPut(arena, bits);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += 1;
                all.min = if (all.count == 0) number else @min(all.min, number);
                all.max = if (all.count == 0) number else @max(all.max, number);
                all.sum += number;
                all.count += 1;
            }
            stats = all;
            for (counts.keys(), counts.values()) |bits, count| {
                try values.append(arena, .{
                    .value = if (column.kind == .int) .{ .int = @bitCast(bits) } else .{ .float = @bitCast(bits) },
                    .count = count,
                });
            }
        },
        .geo => unreachable,
    }
    std.mem.sort(FacetValue, values.items, {}, facetBefore);
    return .{
        .column = request.column,
        .values = values.items[0..@min(request.limit, values.items.len)],
        .distinct = values.items.len,
        .stats = stats,
    };
}

fn facetBefore(_: void, a: FacetValue, b: FacetValue) bool {
    if (a.count != b.count) return a.count > b.count;
    return switch (a.value) {
        .keyword => |text| std.mem.lessThan(u8, text, b.value.keyword),
        .int => |number| number < b.value.int,
        .float => |number| columns.floatKey(number) < columns.floatKey(b.value.float),
    };
}

const TestIndex = struct {
    bytes: []u8,
    index: Segment,
    arena: std.heap.ArenaAllocator,

    fn init() !TestIndex {
        const allocator = std.testing.allocator;
        var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
        defer builder.deinit();
        try builder.setColumns(&.{
            .{ .name = "country", .kind = .keyword },
            .{ .name = "rank", .kind = .int },
            .{ .name = "at", .kind = .geo },
        });
        _ = try builder.addWith("0", &.{"Main Street"}, &.{ .{ .keyword = "dk" }, .{ .int = 5 }, .{ .geo = .{ 55.6761, 12.5683 } } });
        _ = try builder.addWith("1", &.{"Main Road"}, &.{ .{ .keyword = "no" }, .{ .int = 9 }, .{ .geo = .{ 59.9139, 10.7522 } } });
        _ = try builder.addWith("2", &.{"Old Main Street"}, &.{ .{ .keyword = "dk" }, .none, .{ .geo = .{ 56.1629, 10.2039 } } });
        _ = try builder.addWith("3", &.{"Harbour Road"}, &.{ .{ .keyword = "se" }, .{ .int = 5 }, .none });
        _ = try builder.addWith("4", &.{"Main"}, &.{ .none, .{ .int = 1 }, .{ .geo = .{ 55.7, 12.6 } } });
        const bytes = try builder.finish();
        errdefer allocator.free(bytes);
        return .{ .bytes = bytes, .index = try Segment.init(allocator, bytes), .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *TestIndex) void {
        self.arena.deinit();
        self.index.deinit(std.testing.allocator);
        std.testing.allocator.free(self.bytes);
    }

    fn query(self: *TestIndex, text: []const u8, filter_text: []const u8, options: Options) !Result {
        var with = options;
        with.filter = try filter_mod.parse(self.arena.allocator(), filter_text, null);
        return run(self.arena.allocator(), &self.index, text, with);
    }
};

test "a filter, an order and a page" {
    var index = try TestIndex.init();
    defer index.deinit();

    const ranked = try index.query("main", "", .{});
    try std.testing.expectEqualSlices(u32, &.{ 4, 0, 1, 2 }, ranked.docs);
    try std.testing.expectEqual(@as(usize, 4), ranked.found);
    try std.testing.expect(ranked.found_exact);

    const danish = try index.query("main", "country = dk", .{});
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, danish.docs);

    const by_rank = try index.query("main", "", .{ .sort = &.{.{ .column = .{ .name = "rank" } }} });
    try std.testing.expectEqualSlices(u32, &.{ 4, 0, 1, 2 }, by_rank.docs);
    const by_rank_down = try index.query("main", "", .{ .sort = &.{.{ .column = .{ .name = "rank", .descending = true } }} });
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 4, 2 }, by_rank_down.docs);
    const by_country = try index.query("", "", .{ .sort = &.{ .{ .column = .{ .name = "country" } }, .{ .column = .{ .name = "rank", .descending = true } } } });
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1, 3, 4 }, by_country.docs);

    const nearest = try index.query("", "", .{ .sort = &.{.{ .distance = .{ .column = "at", .from = .{ 55.68, 12.57 } } }} });
    try std.testing.expectEqualSlices(u32, &.{ 0, 4, 2, 1, 3 }, nearest.docs);

    const second = try index.query("", "", .{ .offset = 2, .limit = 2 });
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, second.docs);
    try std.testing.expectEqual(@as(usize, 5), second.found);
    const first = try index.query("", "rank >= 5", .{ .limit = 1 });
    try std.testing.expectEqualSlices(u32, &.{0}, first.docs);
    try std.testing.expect(!first.found_exact);
    const counted = try index.query("", "rank >= 5", .{ .limit = 1, .count = true });
    try std.testing.expectEqual(@as(usize, 3), counted.found);
    try std.testing.expect(counted.found_exact);
    const past = try index.query("main", "", .{ .offset = 10 });
    try std.testing.expectEqual(@as(usize, 0), past.docs.len);
}

test "facets count every match" {
    var index = try TestIndex.init();
    defer index.deinit();
    const result = try index.query("main", "", .{ .limit = 1, .facets = &.{ .{ .column = "country", .limit = 1 }, .{ .column = "rank" } } });
    try std.testing.expectEqual(@as(usize, 1), result.docs.len);
    try std.testing.expectEqual(@as(usize, 4), result.found);

    const country = result.facets[0];
    try std.testing.expectEqual(@as(usize, 2), country.distinct);
    try std.testing.expectEqual(@as(usize, 1), country.values.len);
    try std.testing.expectEqualStrings("dk", country.values[0].value.keyword);
    try std.testing.expectEqual(@as(u64, 2), country.values[0].count);

    const rank = result.facets[1];
    try std.testing.expectEqual(@as(usize, 3), rank.distinct);
    try std.testing.expectEqual(@as(i64, 1), rank.values[0].value.int);
    try std.testing.expectEqual(@as(u64, 3), rank.stats.?.count);
    try std.testing.expectEqual(@as(f64, 1), rank.stats.?.min);
    try std.testing.expectEqual(@as(f64, 9), rank.stats.?.max);
    try std.testing.expectEqual(@as(f64, 15), rank.stats.?.sum);
}

test "groups gather behind their best document" {
    var index = try TestIndex.init();
    defer index.deinit();
    const result = try index.query("", "", .{ .group_by = "country", .group_limit = 2 });
    try std.testing.expectEqual(@as(usize, 4), result.found_groups);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1, 3, 4 }, result.docs);
    try std.testing.expectEqual(@as(usize, 2), result.groups[0].len);
    try std.testing.expectEqual(@as(usize, 2), result.groups[1].first);

    const one_each = try index.query("", "", .{ .group_by = "rank", .offset = 1, .limit = 2 });
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, one_each.docs);
    try std.testing.expectEqual(@as(usize, 4), one_each.found_groups);
}

test "what cannot be asked" {
    var index = try TestIndex.init();
    defer index.deinit();
    try std.testing.expectError(error.UnknownColumn, index.query("", "", .{ .sort = &.{.{ .column = .{ .name = "nowhere" } }} }));
    try std.testing.expectError(error.WrongType, index.query("", "", .{ .sort = &.{.{ .column = .{ .name = "at" } }} }));
    try std.testing.expectError(error.WrongType, index.query("", "", .{ .sort = &.{.{ .distance = .{ .column = "rank", .from = .{ 0, 0 } } }} }));
    try std.testing.expectError(error.UnknownColumn, index.query("", "", .{ .facets = &.{.{ .column = "nowhere" }} }));
    try std.testing.expectError(error.WrongType, index.query("", "", .{ .group_by = "at" }));
    try std.testing.expectError(error.UnknownColumn, index.query("", "nowhere = 1", .{}));
}
