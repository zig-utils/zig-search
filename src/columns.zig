//! Columns: one typed value (or a few) per document, stored so that the value of any document is
//! read in constant time. Filters, sorting, facets, grouping and geo search all read columns;
//! the text index is never involved.
//!
//! Four kinds:
//!
//! - `int`: one signed integer. Booleans are integers 0 and 1.
//! - `float`: one 64-bit float.
//! - `keyword`: any number of short strings, compared as whole values and never split into
//!   words. Each distinct string is stored once, sorted, and a document holds its number.
//! - `geo`: one point, as latitude and longitude in degrees.
//!
//! A document may have no value in any column.
//!
//! Layout of one column, after a byte for its kind:
//!
//!     int:      flags, least value (i64), bytes per value, the values less the least value,
//!               then one bit per document if any has no value
//!     float:    flags, the values (f64), then the bits
//!     geo:      flags, latitude and longitude (i32 each, in 1e-7 degrees), then the bits
//!     keyword:  how many distinct strings, where each starts, the strings, then
//!               one per document:  a 0, bytes per number, each document's number plus one
//!               several:           a 1, bytes per number, bytes per offset, where each
//!                                  document's numbers start, the numbers
//!               then, for each string, where its posting list starts, and the lists: the
//!               documents that have the string
//!
//! Buckets. After an `int`, `float` or `geo` column come its buckets: the documents that have
//! a value, cut into runs of about equally many by value (for points: by place, along a curve
//! that keeps near points together). A bucket knows its least and greatest value (for points:
//! the box around them) and has a posting list of its documents. Every `fan` buckets in a row
//! are a group, which has one list of all their documents. A filter on a range or an area
//! reads the buckets that can hold a match instead of every document, and a sort reads them
//! in order and stops when it has enough.
//!
//!     buckets:  how many, the fan, how many documents with a value are in no bucket (floats
//!               that are not numbers), the bounds of each bucket (16 bytes), where each list
//!               starts (buckets, then groups), the lists
const std = @import("std");
const postings = @import("postings.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{InvalidColumn};

pub const Kind = enum(u8) { int, float, keyword, geo };

pub const Spec = struct {
    name: []const u8,
    kind: Kind,
};

/// What a document has in one column.
pub const Value = union(enum) {
    none,
    int: i64,
    float: f64,
    keyword: []const u8,
    keywords: []const []const u8,
    /// Latitude, then longitude, in degrees.
    geo: [2]f64,
};

/// A value with no document: what sorts after every real value.
pub const missing_key: u64 = std.math.maxInt(u64);

const has_missing: u8 = 1;
pub const geo_scale = 1e7;

/// Collects one column's values, a document at a time, and writes the column.
pub const Writer = struct {
    allocator: Allocator,
    kind: Kind,
    /// Owns the distinct strings of a keyword column.
    arena: std.heap.ArenaAllocator,
    docs: u32 = 0,
    ints: std.ArrayList(i64) = .empty,
    floats: std.ArrayList(f64) = .empty,
    points: std.ArrayList([2]i32) = .empty,
    present: std.ArrayList(bool) = .empty,
    /// Keyword: each distinct string, by the order it was first seen.
    strings: std.StringHashMapUnmanaged(u32) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
    /// Keyword: every document's strings one after another, and where each document starts.
    held: std.ArrayList(u32) = .empty,
    starts: std.ArrayList(u32) = .empty,
    /// Keyword: for each distinct string, how many documents there were when it was last held.
    last_doc: std.ArrayList(u32) = .empty,
    /// Documents in a bucket: 0 picks a size that makes at most `most_buckets` of them.
    bucket_docs: u32 = 0,
    /// Buckets in a group.
    bucket_fan: u32 = 64,

    const most_buckets = 4096;
    const least_bucket_docs = 256;

    pub fn init(allocator: Allocator, kind: Kind) Writer {
        return .{ .allocator = allocator, .kind = kind, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    /// Makes room for this many documents in all, when that is known.
    pub fn reserve(self: *Writer, docs: usize) !void {
        const allocator = self.allocator;
        switch (self.kind) {
            .int => try self.ints.ensureTotalCapacityPrecise(allocator, docs),
            .float => try self.floats.ensureTotalCapacityPrecise(allocator, docs),
            .geo => try self.points.ensureTotalCapacityPrecise(allocator, docs),
            .keyword => {
                // At least one each, for most columns exactly.
                try self.held.ensureTotalCapacityPrecise(allocator, docs);
                try self.starts.ensureTotalCapacityPrecise(allocator, docs + 1);
                return;
            },
        }
        try self.present.ensureTotalCapacityPrecise(allocator, docs);
    }

    pub fn deinit(self: *Writer) void {
        self.ints.deinit(self.allocator);
        self.floats.deinit(self.allocator);
        self.points.deinit(self.allocator);
        self.present.deinit(self.allocator);
        self.strings.deinit(self.allocator);
        self.texts.deinit(self.allocator);
        self.held.deinit(self.allocator);
        self.starts.deinit(self.allocator);
        self.last_doc.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Whether `add` would take the value: an error when it would not.
    pub fn check(self: *const Writer, value: Value) !void {
        const fits = switch (value) {
            .none => true,
            .int => self.kind == .int or self.kind == .float,
            .float => self.kind == .float,
            .keyword, .keywords => self.kind == .keyword,
            .geo => |point| fits: {
                if (self.kind != .geo) break :fits false;
                if (!(@abs(point[0]) <= 90 and @abs(point[1]) <= 180)) return error.InvalidPoint;
                break :fits true;
            },
        };
        if (!fits) return error.WrongKind;
    }

    /// Adds the next document's value. A value of another kind than the column's is an error,
    /// except that an integer is taken for a float column.
    pub fn add(self: *Writer, value: Value) !void {
        try self.check(value);
        return self.addUnchecked(value);
    }

    /// Adds a value already validated by `check`, avoiding a redundant check per document.
    pub fn addUnchecked(self: *Writer, value: Value) !void {
        self.docs += 1;
        switch (self.kind) {
            .int => {
                try self.present.append(self.allocator, value != .none);
                try self.ints.append(self.allocator, switch (value) {
                    .none => 0,
                    .int => |number| number,
                    else => return error.WrongKind,
                });
            },
            .float => {
                try self.present.append(self.allocator, value != .none);
                try self.floats.append(self.allocator, switch (value) {
                    .none => 0,
                    .float => |number| number,
                    .int => |number| @floatFromInt(number),
                    else => return error.WrongKind,
                });
            },
            .geo => {
                try self.present.append(self.allocator, value != .none);
                try self.points.append(self.allocator, switch (value) {
                    .none => .{ 0, 0 },
                    .geo => |point| .{ @intFromFloat(@round(point[0] * geo_scale)), @intFromFloat(@round(point[1] * geo_scale)) },
                    else => return error.WrongKind,
                });
            },
            .keyword => {
                try self.starts.append(self.allocator, @intCast(self.held.items.len));
                switch (value) {
                    .none => {},
                    .keyword => |text| try self.holdSingle(text),
                    .keywords => |texts| for (texts) |text| try self.hold(text),
                    else => return error.WrongKind,
                }
            },
        }
    }

    /// Directly appends a raw pre-scaled `[2]i32` geo point (for segment merging without `i32->f64->i32`).
    pub fn addRawGeo(self: *Writer, point: ?[2]i32) !void {
        self.docs += 1;
        try self.present.append(self.allocator, point != null);
        try self.points.append(self.allocator, point orelse .{ 0, 0 });
    }

    /// Interns a keyword string once and returns its internal writer ID (for zero-hash merging).
    pub fn internKeyword(self: *Writer, text: []const u8) !u32 {
        const entry = try self.strings.getOrPut(self.allocator, text);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.arena.allocator().dupe(u8, text);
            entry.value_ptr.* = @intCast(self.texts.items.len);
            try self.texts.append(self.allocator, entry.key_ptr.*);
        }
        return entry.value_ptr.*;
    }

    /// Appends a document with a single already-interned keyword ID (or null for missing).
    pub fn addKeywordId(self: *Writer, id: ?u32) !void {
        self.docs += 1;
        try self.starts.append(self.allocator, @intCast(self.held.items.len));
        if (id) |v| try self.held.append(self.allocator, v);
    }

    /// Appends a document with multiple already-interned distinct keyword IDs.
    pub fn addKeywordIds(self: *Writer, ids: []const u32) !void {
        self.docs += 1;
        try self.starts.append(self.allocator, @intCast(self.held.items.len));
        if (ids.len > 0) try self.held.appendSlice(self.allocator, ids);
    }

    /// Single-keyword fast path: no duplicate scan against prior values of the same document.
    fn holdSingle(self: *Writer, text: []const u8) !void {
        const id = try self.internKeyword(text);
        try self.held.append(self.allocator, id);
    }

    /// Notes one string of the document being added, once.
    fn hold(self: *Writer, text: []const u8) !void {
        const id = try self.internKeyword(text);
        // The last document each string was held for, by its number: a document may have a
        // great many of them.
        if (self.last_doc.items.len < self.texts.items.len) {
            try self.last_doc.appendNTimes(self.allocator, 0, self.texts.items.len - self.last_doc.items.len);
        }
        if (self.last_doc.items[id] == self.docs) return;
        self.last_doc.items[id] = self.docs;
        try self.held.append(self.allocator, id);
    }

    /// Appends the column to `out`.
    pub fn finish(self: *Writer, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        try out.append(allocator, @backingInt(self.kind));
        var any_missing = false;
        for (self.present.items) |here| any_missing = any_missing or !here;
        const flags: u8 = if (any_missing) has_missing else 0;

        switch (self.kind) {
            .int => {
                var least: i64 = std.math.maxInt(i64);
                var most: i64 = std.math.minInt(i64);
                for (self.ints.items, self.present.items) |number, here| {
                    if (!here) continue;
                    least = @min(least, number);
                    most = @max(most, number);
                }
                if (least > most) {
                    least = 0;
                    most = 0;
                }
                const span: u64 = @bitCast(most -% least);
                const width = bytesFor(span);
                try out.append(allocator, flags);
                try putInt(allocator, out, i64, least);
                try out.append(allocator, width);
                const dst = try out.addManyAsSlice(allocator, self.ints.items.len * width);
                switch (width) {
                    0 => {},
                    1 => for (self.ints.items, self.present.items, 0..) |number, here, i| {
                        dst[i] = if (here) @truncate(@as(u64, @bitCast(number -% least))) else 0;
                    },
                    2 => for (self.ints.items, self.present.items, 0..) |number, here, i| {
                        const v: u16 = if (here) @truncate(@as(u64, @bitCast(number -% least))) else 0;
                        std.mem.writeInt(u16, dst[i * 2 ..][0..2], v, .little);
                    },
                    4 => for (self.ints.items, self.present.items, 0..) |number, here, i| {
                        const v: u32 = if (here) @truncate(@as(u64, @bitCast(number -% least))) else 0;
                        std.mem.writeInt(u32, dst[i * 4 ..][0..4], v, .little);
                    },
                    8 => for (self.ints.items, self.present.items, 0..) |number, here, i| {
                        const v: u64 = if (here) @bitCast(number -% least) else 0;
                        std.mem.writeInt(u64, dst[i * 8 ..][0..8], v, .little);
                    },
                    else => for (self.ints.items, self.present.items, 0..) |number, here, i| {
                        var tmp: [8]u8 = undefined;
                        std.mem.writeInt(u64, &tmp, if (here) @bitCast(number -% least) else 0, .little);
                        @memcpy(dst[i * width ..][0..width], tmp[0..width]);
                    },
                }
                if (any_missing) try self.putPresent(out);
                try self.putBuckets(out);
            },
            .float => {
                try out.append(allocator, flags);
                const dst = try out.addManyAsSlice(allocator, self.floats.items.len * 8);
                for (self.floats.items, 0..) |number, i| {
                    std.mem.writeInt(u64, dst[i * 8 ..][0..8], @bitCast(number), .little);
                }
                if (any_missing) try self.putPresent(out);
                try self.putBuckets(out);
            },
            .geo => {
                try out.append(allocator, flags);
                const dst = try out.addManyAsSlice(allocator, self.points.items.len * 8);
                for (self.points.items, 0..) |point, i| {
                    std.mem.writeInt(i32, dst[i * 8 ..][0..4], point[0], .little);
                    std.mem.writeInt(i32, dst[i * 8 + 4 ..][0..4], point[1], .little);
                }
                if (any_missing) try self.putPresent(out);
                try self.putBuckets(out);
            },
            .keyword => try self.finishKeyword(out),
        }
    }

    fn putPresent(self: *Writer, out: *std.ArrayList(u8)) !void {
        const bits = try out.addManyAsSlice(self.allocator, (self.present.items.len + 7) / 8);
        @memset(bits, 0);
        for (self.present.items, 0..) |here, doc| {
            if (here) bits[doc / 8] |= @as(u8, 1) << @intCast(doc % 8);
        }
    }

    /// A number that puts the documents of a bucketed column in the order the buckets are cut
    /// in.
    fn bucketKey(self: *const Writer, doc: usize) u64 {
        return switch (self.kind) {
            .int => @as(u64, @bitCast(self.ints.items[doc])) ^ (1 << 63),
            .float => floatKey(self.floats.items[doc]),
            .geo => curveKey(self.points.items[doc]),
            .keyword => unreachable,
        };
    }

    fn putBuckets(self: *Writer, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        // The documents with a value, by value and then by number.
        const KeyDoc = struct { key: u64, doc: u32 };
        var pairs: std.ArrayList(KeyDoc) = .empty;
        defer pairs.deinit(allocator);
        try pairs.ensureTotalCapacity(allocator, self.present.items.len);
        var outside: u32 = 0;
        var all_present = true;
        for (self.present.items, 0..) |here, doc| {
            if (!here) {
                all_present = false;
                continue;
            }
            if (self.kind == .float and std.math.isNan(self.floats.items[doc])) {
                outside += 1;
                all_present = false;
                continue;
            }
            pairs.appendAssumeCapacity(.{ .key = self.bucketKey(@intCast(doc)), .doc = @intCast(doc) });
        }

        const n = pairs.items.len;
        const order = try allocator.alloc(u32, n);
        defer allocator.free(order);
        if (n >= 256) {
            // Stable 8-bit LSD radix sort over `{key, doc}`: linear O(N), zero indirect cache
            // misses, preserves ascending `doc` tie-breaking, and skips invariant byte passes.
            const scratch = try allocator.alloc(KeyDoc, n);
            defer allocator.free(scratch);
            var src: []KeyDoc = pairs.items;
            var dst: []KeyDoc = scratch;
            var counts: [8][256]u32 = @splat(@splat(0));
            for (src) |item| {
                inline for (0..8) |b| {
                    counts[b][@as(u8, @truncate(item.key >> @intCast(b * 8)))] += 1;
                }
            }
            inline for (0..8) |b| {
                const first_byte: u8 = @truncate(src[0].key >> @intCast(b * 8));
                if (counts[b][first_byte] != n) {
                    var sum: u32 = 0;
                    for (&counts[b]) |*c| {
                        const tmp = c.*;
                        c.* = sum;
                        sum += tmp;
                    }
                    for (src) |item| {
                        const bucket: u8 = @truncate(item.key >> @intCast(b * 8));
                        dst[counts[b][bucket]] = item;
                        counts[b][bucket] += 1;
                    }
                    std.mem.swap([]KeyDoc, &src, &dst);
                }
            }
            for (order, src) |*slot, item| slot.* = item.doc;
        } else {
            std.sort.pdq(KeyDoc, pairs.items, {}, struct {
                fn lt(_: void, a: KeyDoc, b: KeyDoc) bool {
                    return if (a.key != b.key) a.key < b.key else a.doc < b.doc;
                }
            }.lt);
            for (order, pairs.items) |*slot, item| slot.* = item.doc;
        }
        // Not needed while the lists are packed.
        pairs.clearAndFree(allocator);

        const size: usize = if (self.bucket_docs > 0)
            self.bucket_docs
        else
            @max(least_bucket_docs, (n + most_buckets - 1) / most_buckets);
        const fan: usize = @max(self.bucket_fan, 1);
        const count = (n + size - 1) / size;
        const groups = (count + fan - 1) / fan;
        try putInt(allocator, out, u32, @intCast(count));
        try putInt(allocator, out, u32, @intCast(fan));
        try putInt(allocator, out, u32, outside);

        for (0..count) |bucket| {
            const run = order[bucket * size .. @min((bucket + 1) * size, n)];
            switch (self.kind) {
                .int => {
                    try putInt(allocator, out, i64, self.ints.items[run[0]]);
                    try putInt(allocator, out, i64, self.ints.items[run[run.len - 1]]);
                },
                .float => {
                    try putInt(allocator, out, u64, @bitCast(self.floats.items[run[0]]));
                    try putInt(allocator, out, u64, @bitCast(self.floats.items[run[run.len - 1]]));
                },
                .geo => {
                    var box = [4]i32{ std.math.maxInt(i32), std.math.minInt(i32), std.math.maxInt(i32), std.math.minInt(i32) };
                    for (run) |doc| {
                        const point = self.points.items[doc];
                        box[0] = @min(box[0], point[0]);
                        box[1] = @max(box[1], point[0]);
                        box[2] = @min(box[2], point[1]);
                        box[3] = @max(box[3], point[1]);
                    }
                    for (box) |edge| try putInt(allocator, out, i32, edge);
                },
                .keyword => unreachable,
            }
        }

        var lists: std.ArrayList(u8) = .empty;
        defer lists.deinit(allocator);
        // The bucket of each document. Dealing the documents out by it, in order, leaves every
        // bucket and then every group sorted without sorting any of them.
        const nowhere = std.math.maxInt(u32);
        const bucket_of = try allocator.alloc(u32, self.docs);
        defer allocator.free(bucket_of);
        @memset(bucket_of, nowhere);
        for (order, 0..) |doc, at| bucket_of[doc] = @intCast(at / size);
        const nexts = try allocator.alloc(u32, count);
        defer allocator.free(nexts);
        // A bucket's list, then a group's: `per` buckets each.
        for ([_]usize{ 1, fan }, [_]usize{ count, groups }) |per, lists_of| {
            for (nexts[0..lists_of], 0..) |*next, at| next.* = @intCast(at * per * size);
            for (bucket_of, 0..) |bucket, doc| {
                if (bucket == nowhere) continue;
                const next = &nexts[bucket / per];
                order[next.*] = @intCast(doc);
                next.* += 1;
            }
            for (0..lists_of) |at| {
                try putInt(allocator, out, u64, lists.items.len);
                try postings.encode(allocator, order[at * per * size .. @min((at + 1) * per * size, n)], &lists);
            }
        }
        try putInt(allocator, out, u64, lists.items.len);
        try out.appendSlice(allocator, lists.items);
    }

    fn finishKeyword(self: *Writer, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        // Strings are numbered in sorted order, so that comparing numbers compares strings.
        const KwRef = struct {
            text: []const u8,
            idx: u32,
            fn lt(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.text, b.text);
            }
        };
        const refs = try allocator.alloc(KwRef, self.texts.items.len);
        defer allocator.free(refs);
        for (refs, self.texts.items, 0..) |*slot, text, i| slot.* = .{ .text = text, .idx = @intCast(i) };
        std.sort.pdq(KwRef, refs, {}, KwRef.lt);
        const sorted = try allocator.alloc(u32, refs.len);
        defer allocator.free(sorted);
        const number_of = try allocator.alloc(u32, sorted.len);
        defer allocator.free(number_of);
        for (refs, sorted, 0..) |ref, *s_slot, number| {
            s_slot.* = ref.idx;
            number_of[ref.idx] = @intCast(number);
        }

        try putInt(allocator, out, u32, @intCast(sorted.len));
        var at: u32 = 0;
        for (sorted) |seen_as| {
            try putInt(allocator, out, u32, at);
            at += @intCast(self.texts.items[seen_as].len);
        }
        try putInt(allocator, out, u32, at);
        for (sorted) |seen_as| try out.appendSlice(allocator, self.texts.items[seen_as]);

        var several = false;
        for (self.starts.items, 0..) |first, doc| {
            const end = if (doc + 1 < self.starts.items.len) self.starts.items[doc + 1] else self.held.items.len;
            several = several or end - first > 1;
        }
        const width = bytesFor(sorted.len);
        try out.append(allocator, @intFromBool(several));
        try out.append(allocator, width);
        if (!several) {
            const n_docs = self.starts.items.len;
            const dst = try out.addManyAsSlice(allocator, n_docs * width);
            const held = self.held.items;
            const starts = self.starts.items;
            switch (width) {
                0 => {},
                1 => for (0..n_docs) |doc| {
                    const first = starts[doc];
                    const end = if (doc + 1 < n_docs) starts[doc + 1] else held.len;
                    dst[doc] = if (end > first) @intCast(number_of[held[first]] + 1) else 0;
                },
                2 => for (0..n_docs) |doc| {
                    const first = starts[doc];
                    const end = if (doc + 1 < n_docs) starts[doc + 1] else held.len;
                    const v: u16 = if (end > first) @intCast(number_of[held[first]] + 1) else 0;
                    std.mem.writeInt(u16, dst[doc * 2 ..][0..2], v, .little);
                },
                4 => for (0..n_docs) |doc| {
                    const first = starts[doc];
                    const end = if (doc + 1 < n_docs) starts[doc + 1] else held.len;
                    const v: u32 = if (end > first) number_of[held[first]] + 1 else 0;
                    std.mem.writeInt(u32, dst[doc * 4 ..][0..4], v, .little);
                },
                else => for (0..n_docs) |doc| {
                    const first = starts[doc];
                    const end = if (doc + 1 < n_docs) starts[doc + 1] else held.len;
                    var tmp: [8]u8 = undefined;
                    std.mem.writeInt(u64, &tmp, if (end > first) number_of[held[first]] + 1 else 0, .little);
                    @memcpy(dst[doc * width ..][0..width], tmp[0..width]);
                },
            }
            return self.putLists(out, sorted);
        }
        const offset_width = bytesFor(self.held.items.len);
        try out.append(allocator, offset_width);
        for (self.starts.items) |first| try putWidth(allocator, out, first, offset_width);
        try putWidth(allocator, out, self.held.items.len, offset_width);
        // A document's numbers are kept sorted.
        var numbers: std.ArrayList(u32) = .empty;
        defer numbers.deinit(allocator);
        for (self.starts.items, 0..) |first, doc| {
            const end = if (doc + 1 < self.starts.items.len) self.starts.items[doc + 1] else self.held.items.len;
            numbers.clearRetainingCapacity();
            for (self.held.items[first..end]) |seen_as| try numbers.append(allocator, number_of[seen_as]);
            std.sort.pdq(u32, numbers.items, {}, std.sort.asc(u32));
            for (numbers.items) |number| try putWidth(allocator, out, number, width);
        }
        try self.putLists(out, sorted);
    }

    /// For each string, in sorted order, the documents that have it.
    fn putLists(self: *Writer, out: *std.ArrayList(u8), sorted: []const u32) !void {
        const allocator = self.allocator;
        // The documents of each string, by the order the string was first seen: counted, then
        // filled, so that they sit in one array.
        const firsts = try allocator.alloc(u32, self.texts.items.len + 1);
        defer allocator.free(firsts);
        @memset(firsts, 0);
        for (self.held.items) |seen_as| firsts[seen_as + 1] += 1;
        for (firsts[1..], firsts[0 .. firsts.len - 1]) |*end, before| end.* += before;
        const docs = try allocator.alloc(u32, self.held.items.len);
        defer allocator.free(docs);
        const filled = try allocator.dupe(u32, firsts[0..self.texts.items.len]);
        defer allocator.free(filled);
        for (self.starts.items, 0..) |first, doc| {
            const end = if (doc + 1 < self.starts.items.len) self.starts.items[doc + 1] else self.held.items.len;
            for (self.held.items[first..end]) |seen_as| {
                docs[filled[seen_as]] = @intCast(doc);
                filled[seen_as] += 1;
            }
        }

        var lists: std.ArrayList(u8) = .empty;
        defer lists.deinit(allocator);
        for (sorted) |seen_as| {
            try putInt(allocator, out, u64, lists.items.len);
            try postings.encode(allocator, docs[firsts[seen_as]..firsts[seen_as + 1]], &lists);
        }
        try putInt(allocator, out, u64, lists.items.len);
        try out.appendSlice(allocator, lists.items);
    }
};

/// How many bytes hold every number up to `most`.
fn bytesFor(most: u64) u8 {
    var width: u8 = 0;
    var rest = most;
    while (rest != 0) : (rest >>= 8) width += 1;
    return width;
}

/// A number that keeps near points near: the bits of the latitude and the longitude, taken in
/// turn.
fn curveKey(point: [2]i32) u64 {
    const lat: u32 = @intCast(@as(i64, point[0]) + 900_000_000);
    const lng: u32 = @intCast(@as(i64, point[1]) + 1_800_000_000);
    return spread(lat) << 1 | spread(lng);
}

/// The bits of a number with a zero bit between each.
fn spread(value: u32) u64 {
    var x: u64 = value;
    x = (x | x << 16) & 0x0000ffff0000ffff;
    x = (x | x << 8) & 0x00ff00ff00ff00ff;
    x = (x | x << 4) & 0x0f0f0f0f0f0f0f0f;
    x = (x | x << 2) & 0x3333333333333333;
    x = (x | x << 1) & 0x5555555555555555;
    return x;
}

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    const bytes = try out.addManyAsSlice(allocator, @sizeOf(T));
    std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
}

fn putWidth(allocator: Allocator, out: *std.ArrayList(u8), value: u64, width: u8) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try out.appendSlice(allocator, bytes[0..width]);
}

inline fn takeWidth(bytes: []const u8, index: usize, width: u8) u64 {
    const off = index * width;
    return switch (width) {
        0 => 0,
        1 => bytes[off],
        2 => std.mem.readInt(u16, bytes[off..][0..2], .little),
        3 => @as(u64, bytes[off]) | (@as(u64, bytes[off + 1]) << 8) | (@as(u64, bytes[off + 2]) << 16),
        4 => std.mem.readInt(u32, bytes[off..][0..4], .little),
        8 => std.mem.readInt(u64, bytes[off..][0..8], .little),
        else => blk: {
            var whole: [8]u8 = @splat(0);
            @memcpy(whole[0..width], bytes[off..][0..width]);
            break :blk std.mem.readInt(u64, &whole, .little);
        },
    };
}

/// A column opened for reading.
pub const Column = struct {
    kind: Kind,
    docs: u32,
    /// The values, in the layout of the kind.
    values: []const u8 = &.{},
    /// One bit per document, or empty when every document has a value.
    present: []const u8 = &.{},
    least: i64 = 0,
    width: u8 = 0,
    // Keyword only.
    count: u32 = 0,
    starts: []const u8 = &.{},
    strings: []const u8 = &.{},
    several: bool = false,
    offset_width: u8 = 0,
    offsets: []const u8 = &.{},
    list_starts: []const u8 = &.{},
    lists: []const u8 = &.{},
    // Buckets: not for keywords.
    buckets: u32 = 0,
    bucket_fan: u32 = 1,
    /// Documents that have a value and are in no bucket.
    outside: u32 = 0,
    bounds: []const u8 = &.{},
    bucket_starts: []const u8 = &.{},
    bucket_lists: []const u8 = &.{},

    /// `data` is one column as `Writer.finish` wrote it, for `docs` documents.
    pub fn init(data: []const u8, docs: u32) Error!Column {
        if (data.len < 1) return error.InvalidColumn;
        const kind = std.enums.fromInt(Kind, data[0]) orelse return error.InvalidColumn;
        var self = Column{ .kind = kind, .docs = docs };
        var rest = data[1..];
        const count: usize = docs;
        if (kind == .keyword) {
            self.count = try takeInt(&rest, u32);
            self.starts = try take(&rest, (@as(usize, self.count) + 1) * 4);
            const strings_len = std.mem.readInt(u32, self.starts[@as(usize, self.count) * 4 ..][0..4], .little);
            self.strings = try take(&rest, strings_len);
            self.several = (try takeInt(&rest, u8)) != 0;
            self.width = try takeInt(&rest, u8);
            if (self.width > 4) return error.InvalidColumn;
            if (!self.several) {
                self.values = try take(&rest, count * self.width);
            } else {
                self.offset_width = try takeInt(&rest, u8);
                if (self.offset_width > 8) return error.InvalidColumn;
                self.offsets = try take(&rest, (count + 1) * self.offset_width);
                const total = takeWidth(self.offsets, count, self.offset_width);
                const numbers_len = std.math.mul(u64, total, self.width) catch return error.InvalidColumn;
                self.values = try take(&rest, std.math.cast(usize, numbers_len) orelse return error.InvalidColumn);
            }
            self.list_starts = try take(&rest, (@as(usize, self.count) + 1) * 8);
            const lists_len = std.mem.readInt(u64, self.list_starts[@as(usize, self.count) * 8 ..][0..8], .little);
            self.lists = try take(&rest, std.math.cast(usize, lists_len) orelse return error.InvalidColumn);
            return self;
        }
        const flags = try takeInt(&rest, u8);
        switch (kind) {
            .int => {
                self.least = try takeInt(&rest, i64);
                self.width = try takeInt(&rest, u8);
                if (self.width > 8) return error.InvalidColumn;
                self.values = try take(&rest, count * self.width);
            },
            .float, .geo => self.values = try take(&rest, count * 8),
            .keyword => unreachable,
        }
        if (flags & has_missing != 0) self.present = try take(&rest, (count + 7) / 8);
        self.buckets = try takeInt(&rest, u32);
        self.bucket_fan = try takeInt(&rest, u32);
        if (self.bucket_fan == 0) return error.InvalidColumn;
        self.outside = try takeInt(&rest, u32);
        self.bounds = try take(&rest, @as(usize, self.buckets) * 16);
        const lists_count = @as(usize, self.buckets) + self.groups();
        self.bucket_starts = try take(&rest, (lists_count + 1) * 8);
        const lists_len = std.mem.readInt(u64, self.bucket_starts[lists_count * 8 ..][0..8], .little);
        self.bucket_lists = try take(&rest, std.math.cast(usize, lists_len) orelse return error.InvalidColumn);
        return self;
    }

    /// How many groups of buckets there are.
    pub fn groups(self: *const Column) u32 {
        return (self.buckets + self.bucket_fan - 1) / self.bucket_fan;
    }

    fn listAt(self: *const Column, at: usize) []const u8 {
        const first = std.mem.readInt(u64, self.bucket_starts[at * 8 ..][0..8], .little);
        const end = std.mem.readInt(u64, self.bucket_starts[(at + 1) * 8 ..][0..8], .little);
        return self.bucket_lists[@intCast(first)..@intCast(end)];
    }

    /// The posting list of the documents in a bucket.
    pub fn bucketDocs(self: *const Column, bucket: u32) []const u8 {
        return self.listAt(bucket);
    }

    /// The posting list of the documents in a group of buckets.
    pub fn groupDocs(self: *const Column, group: u32) []const u8 {
        return self.listAt(@as(usize, self.buckets) + group);
    }

    /// The least and the greatest value in a bucket of an `int` column.
    pub fn bucketInts(self: *const Column, bucket: u32) [2]i64 {
        std.debug.assert(self.kind == .int);
        const at = self.bounds[@as(usize, bucket) * 16 ..];
        return .{ std.mem.readInt(i64, at[0..8], .little), std.mem.readInt(i64, at[8..16], .little) };
    }

    /// The least and the greatest value in a bucket of an `int` or a `float` column.
    pub fn bucketNumbers(self: *const Column, bucket: u32) [2]f64 {
        if (self.kind == .int) {
            const ints = self.bucketInts(bucket);
            return .{ @floatFromInt(ints[0]), @floatFromInt(ints[1]) };
        }
        std.debug.assert(self.kind == .float);
        const at = self.bounds[@as(usize, bucket) * 16 ..];
        return .{ @bitCast(std.mem.readInt(u64, at[0..8], .little)), @bitCast(std.mem.readInt(u64, at[8..16], .little)) };
    }

    /// The box around the points of a bucket of a `geo` column: its south-west corner, then
    /// its north-east one. It never crosses the date line.
    /// The least and the greatest latitude in a bucket, then longitude, as points are kept.
    pub fn bucketEdges(self: *const Column, bucket: u32) [4]i32 {
        std.debug.assert(self.kind == .geo);
        const at = self.bounds[@as(usize, bucket) * 16 ..][0..16];
        var edges: [4]i32 = undefined;
        for (&edges, 0..) |*edge, i| edge.* = std.mem.readInt(i32, at[i * 4 ..][0..4], .little);
        return edges;
    }

    pub fn bucketBox(self: *const Column, bucket: u32) [2][2]f64 {
        std.debug.assert(self.kind == .geo);
        const at = self.bounds[@as(usize, bucket) * 16 ..];
        var edges: [4]f64 = undefined;
        for (&edges, 0..) |*edge, i| edge.* = @as(f64, @floatFromInt(std.mem.readInt(i32, at[i * 4 ..][0..4], .little))) / geo_scale;
        return .{ .{ edges[0], edges[2] }, .{ edges[1], edges[3] } };
    }

    fn take(rest: *[]const u8, len: usize) Error![]const u8 {
        if (rest.len < len) return error.InvalidColumn;
        defer rest.* = rest.*[len..];
        return rest.*[0..len];
    }

    fn takeInt(rest: *[]const u8, comptime T: type) Error!T {
        const bytes = try take(rest, @sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    /// Whether the document has a value.
    pub fn has(self: *const Column, doc: u32) bool {
        if (self.kind == .keyword) return self.numbers(doc).len() > 0;
        if (self.present.len == 0) return true;
        return self.present[doc / 8] >> @intCast(doc % 8) & 1 != 0;
    }

    pub fn int(self: *const Column, doc: u32) ?i64 {
        std.debug.assert(self.kind == .int);
        if (!self.has(doc)) return null;
        return self.least +% @as(i64, @bitCast(takeWidth(self.values, doc, self.width)));
    }

    pub fn float(self: *const Column, doc: u32) ?f64 {
        std.debug.assert(self.kind == .float);
        if (!self.has(doc)) return null;
        return @bitCast(std.mem.readInt(u64, self.values[@as(usize, doc) * 8 ..][0..8], .little));
    }

    /// The document's value as a float, from an `int` or a `float` column.
    pub fn number(self: *const Column, doc: u32) ?f64 {
        return switch (self.kind) {
            .int => if (self.int(doc)) |value| @floatFromInt(value) else null,
            .float => self.float(doc),
            else => null,
        };
    }

    /// Raw fixed-point latitude and longitude (`degrees * geo_scale`).
    pub inline fn geoRaw(self: *const Column, doc: u32) ?[2]i32 {
        std.debug.assert(self.kind == .geo);
        if (!self.has(doc)) return null;
        const at = self.values[@as(usize, doc) * 8 ..];
        return .{
            std.mem.readInt(i32, at[0..4], .little),
            std.mem.readInt(i32, at[4..8], .little),
        };
    }

    /// Latitude and longitude in degrees.
    pub fn geo(self: *const Column, doc: u32) ?[2]f64 {
        const raw = self.geoRaw(doc) orelse return null;
        return .{
            @as(f64, @floatFromInt(raw[0])) / geo_scale,
            @as(f64, @floatFromInt(raw[1])) / geo_scale,
        };
    }

    /// The numbers of a document's strings in a keyword column, smallest first.
    pub const Numbers = struct {
        column: *const Column,
        first: usize,
        end: usize,
        /// For a column with one string per document: that string's number, if any.
        only: ?u32 = null,

        pub fn len(self: Numbers) usize {
            return if (self.column.several) self.end - self.first else @intFromBool(self.only != null);
        }

        pub fn next(self: *Numbers) ?u32 {
            if (!self.column.several) {
                defer self.only = null;
                return self.only;
            }
            if (self.first == self.end) return null;
            defer self.first += 1;
            return @intCast(takeWidth(self.column.values, self.first, self.column.width));
        }
    };

    pub fn numbers(self: *const Column, doc: u32) Numbers {
        std.debug.assert(self.kind == .keyword);
        if (!self.several) {
            const stored = takeWidth(self.values, doc, self.width);
            return .{ .column = self, .first = 0, .end = 0, .only = if (stored == 0) null else @intCast(stored - 1) };
        }
        return .{
            .column = self,
            .first = @intCast(takeWidth(self.offsets, doc, self.offset_width)),
            .end = @intCast(takeWidth(self.offsets, @as(usize, doc) + 1, self.offset_width)),
        };
    }

    /// The string with this number.
    pub fn text(self: *const Column, number_of: u32) []const u8 {
        const first = std.mem.readInt(u32, self.starts[@as(usize, number_of) * 4 ..][0..4], .little);
        const end = std.mem.readInt(u32, self.starts[(@as(usize, number_of) + 1) * 4 ..][0..4], .little);
        return self.strings[first..end];
    }

    /// The posting list of the documents that have the string with this number.
    pub fn docsWith(self: *const Column, number_of: u32) []const u8 {
        const first = std.mem.readInt(u64, self.list_starts[@as(usize, number_of) * 8 ..][0..8], .little);
        const end = std.mem.readInt(u64, self.list_starts[(@as(usize, number_of) + 1) * 8 ..][0..8], .little);
        return self.lists[@intCast(first)..@intCast(end)];
    }

    /// The number of the first string that is not less than `wanted`: `count` when all are.
    pub fn lowerBound(self: *const Column, wanted: []const u8) u32 {
        var low: u32 = 0;
        var high: u32 = self.count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (std.mem.lessThan(u8, self.text(middle), wanted)) low = middle + 1 else high = middle;
        }
        return low;
    }

    /// The number of a string, if any document has it.
    pub fn numberOf(self: *const Column, wanted: []const u8) ?u32 {
        const at = self.lowerBound(wanted);
        return if (at < self.count and std.mem.eql(u8, self.text(at), wanted)) at else null;
    }

    /// A number that orders documents by this column, smallest value first: `missing_key` for
    /// a document with no value. A keyword column orders by a document's first string.
    pub fn sortKey(self: *const Column, doc: u32) u64 {
        switch (self.kind) {
            .int => {
                if (!self.has(doc)) return missing_key;
                return takeWidth(self.values, doc, self.width);
            },
            .float => return if (self.float(doc)) |value| floatKey(value) else missing_key,
            .keyword => {
                var all = self.numbers(doc);
                return if (all.next()) |first| first else missing_key;
            },
            .geo => return missing_key,
        }
    }
};

/// A number that orders floats the way the floats are ordered. NaN comes after everything else.
pub fn floatKey(value: f64) u64 {
    if (std.math.isNan(value)) return missing_key - 1;
    const canon: f64 = if (value == 0) 0.0 else value;
    const bits: u64 = @bitCast(canon);
    return if (bits >> 63 == 0) bits | 1 << 63 else ~bits;
}

/// Inverts a sort key for descending order while keeping NaN floats last (just before `missing_key`).
pub inline fn invertSortKey(kind: Kind, raw: u64) u64 {
    if (kind == .float and raw == missing_key - 1) return raw;
    return ~raw;
}

/// Metres between two points, along the surface of a round Earth.
pub fn distance(from: [2]f64, to: [2]f64) f64 {
    const lat1 = from[0] * std.math.rad_per_deg;
    return metresFrom(lat1, @cos(lat1), from[1], to);
}

/// `distance`, from a point whose `lat1_rad` and `cos_lat1` are already worked out: the same
/// metres, bit for bit. It is what documents are ordered by when they are ordered by distance,
/// whichever way they are read, so that two documents the same metres away are equal in the
/// order and come in the order of their numbers. (The value under it, `haversineA`, tells
/// apart points that are the same metres away: every point at a pole, say.)
pub inline fn metresFrom(lat1_rad: f64, cos_lat1: f64, lng1_deg: f64, to: [2]f64) f64 {
    const a = haversineA(lat1_rad, cos_lat1, lng1_deg, to);
    return 2 * earth_radius * std.math.asin(@min(1.0, @sqrt(a)));
}

inline fn fastSinSmall(x: f64) f64 {
    const x2 = x * x;
    return x * (1.0 + x2 * (-1.0 / 6.0 + x2 * (1.0 / 120.0 + x2 * (-1.0 / 5040.0 + x2 * (1.0 / 362880.0)))));
}

/// The haversine value `a = sin²(dlat/2) + cos(lat1)*cos(lat2)*sin²(dlng/2)` in `[0, 1]`, of a
/// point given as `lat1_rad`, `cos_lat1` and its longitude in degrees, and another. It grows
/// with `distance`, which is made from it, so it orders by distance with no `sqrt` or `asin`.
///
/// It is worked out one way only, and that way gives two points that mirror each other across
/// the one asked from the same value (the longitudes are taken from each other before anything
/// else is done to them). A radius is tested with it; an order is not made of it: see
/// `metresFrom`.
pub inline fn haversineA(lat1_rad: f64, cos_lat1: f64, lng1_deg: f64, to: [2]f64) f64 {
    const rad = std.math.rad_per_deg;
    const lat2 = to[0] * rad;
    const half_lat = (lat2 - lat1_rad) / 2;
    // The shorter way round, so that the same angle east and west is the same number.
    var turn = to[1] - lng1_deg;
    if (turn > 180) turn -= 360;
    if (turn < -180) turn += 360;
    const half_lng = @abs(turn) * rad / 2;
    const sin_lat = @sin(half_lat);
    const sin_lng = @sin(half_lng);
    return sin_lat * sin_lat + cos_lat1 * @cos(lat2) * sin_lng * sin_lng;
}

/// `haversineA`, for the callers that also keep `sin(lat1)`: the same value, bit for bit.
pub inline fn haversineAFast(lat1_rad: f64, sin_lat1: f64, cos_lat1: f64, lng1_deg: f64, to: [2]f64) f64 {
    _ = sin_lat1;
    return haversineA(lat1_rad, cos_lat1, lng1_deg, to);
}

/// Tight 2D spherical lower bound on `haversineA(from, p)` for every point `p` in `box`,
/// computed directly in `a`-space using hoisted `cos_lat1` with zero `asin` round-trips.
pub fn atLeastAFast(from: [2]f64, cos_lat1: f64, box: [2][2]f64) f64 {
    const rad = std.math.rad_per_deg;
    const dlat_deg = @max(0.0, @max(box[0][0] - from[0], from[0] - box[1][0]));
    var dlng_deg: f64 = 0;
    if (from[1] < box[0][1] or from[1] > box[1][1]) {
        const east = @mod(box[0][1] - from[1], 360.0);
        const west = @mod(from[1] - box[1][1], 360.0);
        dlng_deg = @min(east, west);
    }
    if (dlat_deg == 0 and dlng_deg == 0) return 0;
    var a: f64 = 0;
    if (dlat_deg > 0) {
        const hl = dlat_deg * rad * 0.5;
        const sl = if (hl <= 0.1) fastSinSmall(hl) else @sin(hl);
        a += sl * sl;
    }
    if (dlng_deg > 0) {
        const max_abs_lat = @max(@abs(box[0][0]), @abs(box[1][0]));
        const cos_lat_min = @max(0.0, @cos(max_abs_lat * rad));
        const hg = dlng_deg * rad * 0.5;
        const sg = if (hg <= 0.1) fastSinSmall(hg) else @sin(hg);
        a += cos_lat1 * cos_lat_min * (sg * sg);
    }
    return @max(0.0, a * (1.0 - 1e-11) - 1e-15);
}

/// Safe lower bound on `haversineA(from, p)` for every point `p` in `box`.
pub fn atLeastA(from: [2]f64, box: [2][2]f64) f64 {
    return atLeastAFast(from, @cos(from[0] * std.math.rad_per_deg), box);
}

pub const earth_radius = 6_371_008.8;

/// A box that holds every point within `metres` of `centre`, and more: its south-west corner,
/// then its north-east one. When the east edge is west of the west edge, it crosses the date
/// line.
pub fn boxAround(centre: [2]f64, metres: f64) [2][2]f64 {
    // A little more than the true angle, to stay on the safe side of rounding.
    const angle = metres / earth_radius * (1 + 1e-9) + 1e-9;
    const degrees = angle * std.math.deg_per_rad;
    const south = centre[0] - degrees;
    const north = centre[0] + degrees;
    const around = [2][2]f64{ .{ @max(south, -90), -180 }, .{ @min(north, 90), 180 } };
    // Over a pole, or nearly: every longitude.
    if (!(angle < std.math.pi / 2.0) or south <= -90 or north >= 90) return around;
    const ratio = std.math.sin(angle) / std.math.cos(centre[0] * std.math.rad_per_deg);
    if (!(ratio < 1)) return around;
    const reach = std.math.asin(ratio) * std.math.deg_per_rad * (1 + 1e-9) + 1e-7;
    if (!(reach < 180)) return around;
    var west = centre[1] - reach;
    var east = centre[1] + reach;
    if (west < -180) west += 360;
    if (east > 180) east -= 360;
    return .{ .{ south, west }, .{ north, east } };
}

/// Whether a box that does not cross the date line shares a point with an area that may.
pub fn boxesMeet(box: [2][2]f64, area: [2][2]f64) bool {
    if (box[0][0] > area[1][0] or box[1][0] < area[0][0]) return false;
    if (area[0][1] <= area[1][1]) return box[0][1] <= area[1][1] and box[1][1] >= area[0][1];
    return box[1][1] >= area[0][1] or box[0][1] <= area[1][1];
}

/// Metres that every point of a box is at least away from `from`. The box does not cross the
/// date line.
pub fn atLeast(from: [2]f64, box: [2][2]f64) f64 {
    const rad = std.math.rad_per_deg;
    const lat_gap = @max(0.0, @max(box[0][0] - from[0], from[0] - box[1][0]));
    var lng_gap: f64 = 0;
    if (from[1] < box[0][1] or from[1] > box[1][1]) {
        // Going east to the box's west edge, or west to its east edge.
        const east = @mod(box[0][1] - from[1], 360.0);
        const west = @mod(from[1] - box[1][1], 360.0);
        lng_gap = @min(@min(east, west), 90.0);
    }
    // To get that far round, a point must cross the meridian there.
    const across = std.math.asin(@min(1.0, std.math.cos(from[0] * rad) * std.math.sin(lng_gap * rad)));
    const angle = @max(lat_gap * rad, across);
    return @max(0.0, earth_radius * angle * (1 - 1e-9) - 1e-3);
}

fn roundTrip(kind: Kind, values: []const Value, bytes: *std.ArrayList(u8)) !Column {
    var writer = Writer.init(std.testing.allocator, kind);
    defer writer.deinit();
    for (values) |value| try writer.add(value);
    try writer.finish(bytes);
    return Column.init(bytes.items, @intCast(values.len));
}

test "integers come back, with and without gaps" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const column = try roundTrip(.int, &.{ .{ .int = -5 }, .none, .{ .int = 70_000 }, .{ .int = 0 } }, &bytes);
    try std.testing.expectEqual(@as(?i64, -5), column.int(0));
    try std.testing.expectEqual(@as(?i64, null), column.int(1));
    try std.testing.expectEqual(@as(?i64, 70_000), column.int(2));
    try std.testing.expectEqual(@as(?i64, 0), column.int(3));
    try std.testing.expect(column.sortKey(0) < column.sortKey(3));
    try std.testing.expect(column.sortKey(3) < column.sortKey(2));
    try std.testing.expectEqual(missing_key, column.sortKey(1));

    bytes.clearRetainingCapacity();
    const wide = try roundTrip(.int, &.{ .{ .int = std.math.minInt(i64) }, .{ .int = std.math.maxInt(i64) } }, &bytes);
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), wide.int(0));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), wide.int(1));
    try std.testing.expect(wide.sortKey(0) < wide.sortKey(1));

    bytes.clearRetainingCapacity();
    const same = try roundTrip(.int, &.{ .{ .int = 7 }, .{ .int = 7 } }, &bytes);
    try std.testing.expectEqual(@as(?i64, 7), same.int(1));
}

test "floats and points come back" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const column = try roundTrip(.float, &.{ .{ .float = -1.5 }, .{ .int = 2 }, .none, .{ .float = 0 } }, &bytes);
    try std.testing.expectEqual(@as(?f64, -1.5), column.float(0));
    try std.testing.expectEqual(@as(?f64, 2), column.float(1));
    try std.testing.expectEqual(@as(?f64, null), column.float(2));
    try std.testing.expect(column.sortKey(0) < column.sortKey(3));
    try std.testing.expect(column.sortKey(3) < column.sortKey(1));
    try std.testing.expect(column.sortKey(1) < column.sortKey(2));

    bytes.clearRetainingCapacity();
    const points = try roundTrip(.geo, &.{ .{ .geo = .{ 55.6761, 12.5683 } }, .none }, &bytes);
    const copenhagen = points.geo(0).?;
    try std.testing.expectApproxEqAbs(@as(f64, 55.6761), copenhagen[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 12.5683), copenhagen[1], 1e-6);
    try std.testing.expectEqual(@as(?[2]f64, null), points.geo(1));
    // Copenhagen to Oslo is about 483 km.
    try std.testing.expectApproxEqAbs(@as(f64, 483_000), distance(copenhagen, .{ 59.9139, 10.7522 }), 3_000);
}

test "keywords are numbered in sorted order" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const one_each = try roundTrip(.keyword, &.{ .{ .keyword = "no" }, .{ .keyword = "dk" }, .none, .{ .keyword = "no" } }, &bytes);
    try std.testing.expect(!one_each.several);
    try std.testing.expectEqual(@as(u32, 2), one_each.count);
    try std.testing.expectEqualStrings("dk", one_each.text(0));
    try std.testing.expectEqual(@as(?u32, 1), one_each.numberOf("no"));
    try std.testing.expectEqual(@as(?u32, null), one_each.numberOf("se"));
    var first = one_each.numbers(0);
    try std.testing.expectEqual(@as(?u32, 1), first.next());
    try std.testing.expectEqual(@as(?u32, null), first.next());
    try std.testing.expect(!one_each.has(2));

    bytes.clearRetainingCapacity();
    const several = try roundTrip(.keyword, &.{ .{ .keywords = &.{ "b", "a", "b" } }, .none, .{ .keyword = "c" } }, &bytes);
    try std.testing.expect(several.several);
    var both = several.numbers(0);
    try std.testing.expectEqual(@as(usize, 2), both.len());
    try std.testing.expectEqual(@as(?u32, 0), both.next());
    try std.testing.expectEqual(@as(?u32, 1), both.next());
    try std.testing.expectEqual(@as(?u32, null), both.next());
    try std.testing.expect(!several.has(1));
    try std.testing.expectEqual(@as(u32, 1), several.lowerBound("ab"));
    try std.testing.expectEqual(missing_key, several.sortKey(1));
    try std.testing.expectEqual(@as(u64, 2), several.sortKey(2));
}

test "a cut-off column is refused" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    _ = try roundTrip(.keyword, &.{ .{ .keyword = "no" }, .{ .keyword = "dk" } }, &bytes);
    for (0..bytes.items.len) |len| {
        try std.testing.expectError(error.InvalidColumn, Column.init(bytes.items[0..len], 2));
    }
}

test "buckets cut the documents by value, and groups gather buckets" {
    const allocator = std.testing.allocator;
    var writer = Writer.init(allocator, .int);
    defer writer.deinit();
    writer.bucket_docs = 2;
    writer.bucket_fan = 2;
    // Documents 0..6 with values 50, none, 10, 40, 10, 30, 20.
    for ([_]Value{ .{ .int = 50 }, .none, .{ .int = 10 }, .{ .int = 40 }, .{ .int = 10 }, .{ .int = 30 }, .{ .int = 20 } }) |value| try writer.add(value);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try writer.finish(&bytes);
    const column = try Column.init(bytes.items, 7);
    try std.testing.expectEqual(@as(u32, 3), column.buckets);
    try std.testing.expectEqual(@as(u32, 2), column.groups());
    try std.testing.expectEqual(@as(u32, 0), column.outside);
    try std.testing.expectEqual([2]i64{ 10, 10 }, column.bucketInts(0));
    try std.testing.expectEqual([2]i64{ 20, 30 }, column.bucketInts(1));
    try std.testing.expectEqual([2]i64{ 40, 50 }, column.bucketInts(2));

    const expected = [_][]const u32{ &.{ 2, 4 }, &.{ 5, 6 }, &.{ 0, 3 } };
    for (expected, 0..) |docs, bucket| {
        var list = postings.Iterator.init(column.bucketDocs(@intCast(bucket)));
        for (docs) |doc| try std.testing.expectEqual(doc, list.next());
        try std.testing.expectEqual(postings.no_more, list.next());
    }
    var first = postings.Iterator.init(column.groupDocs(0));
    for ([_]u32{ 2, 4, 5, 6 }) |doc| try std.testing.expectEqual(doc, first.next());
    try std.testing.expectEqual(postings.no_more, first.next());
    var second = postings.Iterator.init(column.groupDocs(1));
    for ([_]u32{ 0, 3 }) |doc| try std.testing.expectEqual(doc, second.next());
    try std.testing.expectEqual(postings.no_more, second.next());
}

test "a float that is not a number is in no bucket" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const column = try roundTrip(.float, &.{ .{ .float = 2.5 }, .{ .float = std.math.nan(f64) }, .{ .float = -1 } }, &bytes);
    try std.testing.expectEqual(@as(u32, 1), column.buckets);
    try std.testing.expectEqual(@as(u32, 1), column.outside);
    try std.testing.expectEqual([2]f64{ -1, 2.5 }, column.bucketNumbers(0));
}

test "a bucket of points knows its box, and how far away it is" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    const column = try roundTrip(.geo, &.{ .{ .geo = .{ 55.6, 12.5 } }, .{ .geo = .{ 59.9, 10.7 } }, .none }, &bytes);
    try std.testing.expectEqual(@as(u32, 1), column.buckets);
    const box = column.bucketBox(0);
    try std.testing.expectEqual([2][2]f64{ .{ 55.6, 10.7 }, .{ 59.9, 12.5 } }, box);

    // Inside the box nothing is known to be far.
    try std.testing.expectEqual(@as(f64, 0), atLeast(.{ 57, 11 }, box));
    // From outside, no corner is nearer than the bound says.
    for ([_][2]f64{ .{ 40, 11 }, .{ 57, -30 }, .{ 70, 40 }, .{ -80, 179 }, .{ 57, -170 } }) |from| {
        const bound = atLeast(from, box);
        try std.testing.expect(bound > 0);
        for ([_][2]f64{ box[0], box[1], .{ box[0][0], box[1][1] }, .{ box[1][0], box[0][1] } }) |corner| {
            try std.testing.expect(distance(from, corner) >= bound);
        }
    }
}

test "the box around a point holds everything that near" {
    const centre = [2]f64{ 60, 179.5 };
    const area = boxAround(centre, 100_000);
    // It crosses the date line.
    try std.testing.expect(area[0][1] > area[1][1]);
    try std.testing.expect(boxesMeet(.{ .{ 60, -179.9 }, .{ 60, -179.8 } }, area));
    try std.testing.expect(boxesMeet(.{ .{ 60.5, 178 }, .{ 61, 179 } }, area));
    try std.testing.expect(!boxesMeet(.{ .{ 60, 170 }, .{ 60, 171 } }, area));
    try std.testing.expect(!boxesMeet(.{ .{ 62, 179 }, .{ 63, 180 } }, area));
    // Near a pole it is every longitude.
    const polar = boxAround(.{ 89.9, 0 }, 50_000);
    try std.testing.expectEqual(@as(f64, -180), polar[0][1]);
    try std.testing.expectEqual(@as(f64, 180), polar[1][1]);
}

test "points as far away as each other are ordered by one value, however they are read" {
    const rad = std.math.rad_per_deg;
    const froms = [_][2]f64{ .{ 55.5, 12.25 }, .{ -33.75, 151.0 }, .{ 0, 0 }, .{ 64.25, -21.75 } };
    for (froms) |from| {
        const lat1 = from[0] * rad;
        var last: ?[2]f64 = null;
        var step: usize = 0;
        while (step < 400) : (step += 1) {
            const away = @as(f64, @floatFromInt(step)) * 0.125;
            const north = @as(f64, @floatFromInt(step % 7)) * 0.25;
            // Mirrored across the meridian of the point asked from: as far away as each other.
            const east = [2]f64{ from[0] + north, from[1] + away };
            const west = [2]f64{ from[0] + north, from[1] - away };
            const a_east = haversineA(lat1, @cos(lat1), from[1], east);
            const a_west = haversineA(lat1, @cos(lat1), from[1], west);
            try std.testing.expectEqual(a_east, a_west);
            try std.testing.expectEqual(distance(from, east), distance(from, west));
            try std.testing.expectEqual(distance(from, east), metresFrom(lat1, @cos(lat1), from[1], east));
            // The other way of reading gives the same value, bit for bit.
            try std.testing.expectEqual(a_east, haversineAFast(lat1, @sin(lat1), @cos(lat1), from[1], east));
            // And the value never says one point is nearer when the distance says it is further.
            if (last) |before| {
                const a_before = haversineA(lat1, @cos(lat1), from[1], before);
                if (a_before < a_east) try std.testing.expect(distance(from, before) <= distance(from, east));
                if (a_before > a_east) try std.testing.expect(distance(from, before) >= distance(from, east));
            }
            last = east;
        }
    }
}
