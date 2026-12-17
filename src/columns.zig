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
const geo_scale = 1e7;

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

    pub fn init(allocator: Allocator, kind: Kind) Writer {
        return .{ .allocator = allocator, .kind = kind, .arena = std.heap.ArenaAllocator.init(allocator) };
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
                    .geo => |point| point: {
                        if (!(@abs(point[0]) <= 90 and @abs(point[1]) <= 180)) return error.InvalidPoint;
                        break :point .{ @intFromFloat(@round(point[0] * geo_scale)), @intFromFloat(@round(point[1] * geo_scale)) };
                    },
                    else => return error.WrongKind,
                });
            },
            .keyword => {
                try self.starts.append(self.allocator, @intCast(self.held.items.len));
                switch (value) {
                    .none => {},
                    .keyword => |text| try self.hold(text),
                    .keywords => |texts| for (texts) |text| try self.hold(text),
                    else => return error.WrongKind,
                }
            },
        }
    }

    /// Notes one string of the document being added, once.
    fn hold(self: *Writer, text: []const u8) !void {
        const entry = try self.strings.getOrPut(self.allocator, text);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.arena.allocator().dupe(u8, text);
            entry.value_ptr.* = @intCast(self.texts.items.len);
            try self.texts.append(self.allocator, entry.key_ptr.*);
        }
        const first = self.starts.items[self.starts.items.len - 1];
        for (self.held.items[first..]) |already| {
            if (already == entry.value_ptr.*) return;
        }
        try self.held.append(self.allocator, entry.value_ptr.*);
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
                for (self.ints.items, self.present.items) |number, here| {
                    try putWidth(allocator, out, if (here) @bitCast(number -% least) else 0, width);
                }
                if (any_missing) try self.putPresent(out);
            },
            .float => {
                try out.append(allocator, flags);
                for (self.floats.items) |number| try putInt(allocator, out, u64, @bitCast(number));
                if (any_missing) try self.putPresent(out);
            },
            .geo => {
                try out.append(allocator, flags);
                for (self.points.items) |point| {
                    try putInt(allocator, out, i32, point[0]);
                    try putInt(allocator, out, i32, point[1]);
                }
                if (any_missing) try self.putPresent(out);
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

    fn finishKeyword(self: *Writer, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        // Strings are numbered in sorted order, so that comparing numbers compares strings.
        const sorted = try allocator.alloc(u32, self.texts.items.len);
        defer allocator.free(sorted);
        for (sorted, 0..) |*slot, i| slot.* = @intCast(i);
        std.mem.sort(u32, sorted, self.texts.items, struct {
            fn lessThan(texts: []const []const u8, a: u32, b: u32) bool {
                return std.mem.lessThan(u8, texts[a], texts[b]);
            }
        }.lessThan);
        const number_of = try allocator.alloc(u32, sorted.len);
        defer allocator.free(number_of);
        for (sorted, 0..) |seen_as, number| number_of[seen_as] = @intCast(number);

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
            for (self.starts.items, 0..) |first, doc| {
                const end = if (doc + 1 < self.starts.items.len) self.starts.items[doc + 1] else self.held.items.len;
                try putWidth(allocator, out, if (end > first) number_of[self.held.items[first]] + 1 else 0, width);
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
            std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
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

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    const bytes = try out.addManyAsSlice(allocator, @sizeOf(T));
    std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
}

fn putWidth(allocator: Allocator, out: *std.ArrayList(u8), value: u64, width: u8) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try out.appendSlice(allocator, bytes[0..width]);
}

fn takeWidth(bytes: []const u8, index: usize, width: u8) u64 {
    var whole: [8]u8 = @splat(0);
    @memcpy(whole[0..width], bytes[index * width ..][0..width]);
    return std.mem.readInt(u64, &whole, .little);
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
        return self;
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

    /// Latitude and longitude in degrees.
    pub fn geo(self: *const Column, doc: u32) ?[2]f64 {
        std.debug.assert(self.kind == .geo);
        if (!self.has(doc)) return null;
        const at = self.values[@as(usize, doc) * 8 ..];
        return .{
            @as(f64, @floatFromInt(std.mem.readInt(i32, at[0..4], .little))) / geo_scale,
            @as(f64, @floatFromInt(std.mem.readInt(i32, at[4..8], .little))) / geo_scale,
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
    const bits: u64 = @bitCast(value);
    return if (bits >> 63 == 0) bits | 1 << 63 else ~bits;
}

/// Metres between two points, along the surface of a round Earth.
pub fn distance(from: [2]f64, to: [2]f64) f64 {
    const earth_radius = 6_371_008.8;
    const rad = std.math.rad_per_deg;
    const lat1 = from[0] * rad;
    const lat2 = to[0] * rad;
    const half_lat = (lat2 - lat1) / 2;
    const half_lng = (to[1] - from[1]) * rad / 2;
    const a = std.math.sin(half_lat) * std.math.sin(half_lat) +
        std.math.cos(lat1) * std.math.cos(lat2) * std.math.sin(half_lng) * std.math.sin(half_lng);
    return 2 * earth_radius * std.math.asin(@min(1.0, @sqrt(a)));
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
