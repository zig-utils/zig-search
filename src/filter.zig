//! Filters: which documents a search may return, decided from their columns.
//!
//! A filter is written as text, parsed into an `Expr` (a small tree that names columns), and
//! compiled against one segment into a `Filter` that answers `passes(doc)`. Other ways of
//! writing a filter build the same `Expr`.
//!
//! The text:
//!
//!     country = dk AND population >= 10000
//!     kind IN [street, square] OR NOT (rank < 3)
//!     name = "Store Kongensgade" AND postcode EXISTS
//!     geo_radius(location, 55.6761, 12.5683, 2000)
//!     geo_box(location, 55.6, 12.4, 55.8, 12.7)
//!
//! - Comparisons are `=`, `!=`, `<`, `<=`, `>`, `>=`. `IN [a, b]` is `= a OR = b`.
//! - `AND`, `OR`, `NOT`, `IN` and `EXISTS` are read in any case. `NOT` binds tightest, then
//!   `AND`, then `OR`; brackets change that.
//! - A value is a number or a string. A string needs quotes (`"` or `'`, with `\` before a
//!   quote or a backslash inside) only when it has a space or one of `()[],=!<>'"` in it.
//! - A keyword column is compared as whole strings, by their bytes. One with several values
//!   passes a comparison when any of its values does.
//! - A document with no value in a column passes no comparison on it. `!=` is exactly the
//!   opposite of `=`, so it does pass a document with no value.
//! - In an integer column `true` and `false` are 1 and 0.
//! - `number(column) >= 5` and `number(column, 5, 7)` read the values of a keyword column as
//!   numbers, for one that keeps lists of them: it passes when any of its values does.
//! - A collection reads `id = x`, `id != x` and `id IN [x, y]` as the ids of its documents,
//!   when it has no column of that name.
//! - `geo_radius(column, latitude, longitude, metres)` passes points at most that far away.
//!   `geo_box(column, lat1, lng1, lat2, lng2)` passes points with a latitude between the two
//!   and a longitude from `lng1` eastwards to `lng2`, so a box may cross the date line.
const std = @import("std");
const analysis = @import("analysis.zig");
const columns = @import("columns.zig");
const postings = @import("postings.zig");
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The text is not a filter. `parse` says where it stopped.
    InvalidFilter,
    /// The filter names a column the segment does not have.
    UnknownColumn,
    /// A value cannot be compared with its column: text with a number, say.
    WrongType,
    TooComplex,
};

pub const Op = enum { eq, ne, lt, le, gt, ge };

/// A value as it was written. What it is depends on the column it is compared with.
pub const Literal = struct {
    text: []const u8,
    quoted: bool = false,
};

pub const Node = union(enum) {
    /// Passes every document.
    all,
    all_of: []const u32,
    any_of: []const u32,
    not: u32,
    compare: struct { column: []const u8, op: Op, value: Literal },
    in: struct { column: []const u8, values: []const Literal },
    exists: []const u8,
    /// By what a document has in place of a value, which a column does not keep: `null`, or a
    /// list, an object or a text with nothing in it; or whether it has the member at all.
    member: struct { column: []const u8, what: Member },
    /// A searched field that has every word of `text`, each as a whole word, anywhere in it.
    has: struct { field: []const u8, text: []const u8 },
    /// A searched field with a value that is the words of `text` and no others, in that order.
    is: struct { field: []const u8, text: []const u8 },
    /// Centre as latitude and longitude in degrees.
    geo_radius: struct { column: []const u8, centre: [2]f64, metres: f64 },
    geo_box: struct { column: []const u8, from: [2]f64, to: [2]f64 },
    geo_polygon: struct { column: []const u8, vertices: []const [2]f64 },
    /// A keyword column having at least one value starting with `prefix`.
    starts_with: struct { column: []const u8, prefix: []const u8 },
    /// A keyword column having at least one value containing `needle`.
    contains: struct { column: []const u8, needle: []const u8 },
    /// A keyword column with at least one value that is a number and compares so.
    number: struct { column: []const u8, op: Op, value: f64 },
    /// A keyword column with at least one value that is a number from `low` to `high`.
    number_range: struct { column: []const u8, low: f64, high: f64 },
    /// Documents someone has already found in each segment, smallest first: see
    /// `Collection.placeIds`.
    placed: []const Placed,
};

pub const Member = enum { null, empty, any };

pub const Placed = struct { index: *const segment.Segment, docs: []const u32 };

/// A filter that is not yet tied to a segment. `root` is an index into `nodes`, as are the
/// numbers inside a node.
pub const Expr = struct {
    nodes: []const Node,
    root: u32,

    pub const everything = Expr{ .nodes = &.{.all}, .root = 0 };
};

const max_depth = 64;
const max_nodes = 4096;

/// Parses a filter. Empty text passes every document. When the text is not a filter and
/// `failed_at` is given, it is set to the byte where reading stopped.
pub fn parse(arena: Allocator, text: []const u8, failed_at: ?*usize) (Error || Allocator.Error)!Expr {
    var parser = Parser{ .arena = arena, .text = text };
    errdefer if (failed_at) |at| {
        at.* = parser.token_start;
    };
    try parser.advance();
    if (parser.token == .end) return Expr.everything;
    const root = try parser.either(0);
    if (parser.token != .end) return error.InvalidFilter;
    return .{ .nodes = parser.nodes.items, .root = root };
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,
    token: Token = .end,
    token_start: usize = 0,
    nodes: std.ArrayList(Node) = .empty,

    const Token = union(enum) {
        end,
        open,
        close,
        open_list,
        close_list,
        comma,
        op: Op,
        /// A run of characters without quotes.
        word: []const u8,
        string: []const u8,
    };

    const Failure = Error || Allocator.Error;

    fn advance(self: *Parser) Failure!void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
        self.token_start = self.pos;
        if (self.pos == self.text.len) {
            self.token = .end;
            return;
        }
        const c = self.text[self.pos];
        const followed_by_equals = self.pos + 1 < self.text.len and self.text[self.pos + 1] == '=';
        switch (c) {
            '(' => self.single(.open),
            ')' => self.single(.close),
            '[' => self.single(.open_list),
            ']' => self.single(.close_list),
            ',' => self.single(.comma),
            '=' => self.single(.{ .op = .eq }),
            '!' => {
                if (!followed_by_equals) return error.InvalidFilter;
                self.pos += 2;
                self.token = .{ .op = .ne };
            },
            '<', '>' => {
                self.pos += if (followed_by_equals) 2 else 1;
                self.token = .{ .op = if (c == '<') (if (followed_by_equals) .le else .lt) else if (followed_by_equals) .ge else .gt };
            },
            '"', '\'' => {
                var out: std.ArrayList(u8) = .empty;
                self.pos += 1;
                while (true) {
                    if (self.pos == self.text.len) return error.InvalidFilter;
                    const next = self.text[self.pos];
                    self.pos += 1;
                    if (next == c) break;
                    if (next == '\\') {
                        if (self.pos == self.text.len) return error.InvalidFilter;
                        try out.append(self.arena, self.text[self.pos]);
                        self.pos += 1;
                    } else {
                        try out.append(self.arena, next);
                    }
                }
                self.token = .{ .string = out.items };
            },
            // A name with spaces or signs in it.
            '`' => {
                const end = std.mem.indexOfScalarPos(u8, self.text, self.pos + 1, '`') orelse return error.InvalidFilter;
                self.token = .{ .word = self.text[self.pos + 1 .. end] };
                self.pos = end + 1;
            },
            else => {
                const start = self.pos;
                while (self.pos < self.text.len and !std.ascii.isWhitespace(self.text[self.pos]) and
                    std.mem.indexOfScalar(u8, "()[],=!<>'\"", self.text[self.pos]) == null) self.pos += 1;
                self.token = .{ .word = self.text[start..self.pos] };
            },
        }
    }

    fn single(self: *Parser, token: Token) void {
        self.pos += 1;
        self.token = token;
    }

    fn isWord(self: *const Parser, word: []const u8) bool {
        return self.token == .word and std.ascii.eqlIgnoreCase(self.token.word, word);
    }

    fn add(self: *Parser, node: Node) Failure!u32 {
        if (self.nodes.items.len == max_nodes) return error.TooComplex;
        try self.nodes.append(self.arena, node);
        return @intCast(self.nodes.items.len - 1);
    }

    fn expect(self: *Parser, comptime tag: std.meta.Tag(Token)) Failure!void {
        if (self.token != tag) return error.InvalidFilter;
        try self.advance();
    }

    fn either(self: *Parser, depth: usize) Failure!u32 {
        if (depth > max_depth) return error.TooComplex;
        var parts: std.ArrayList(u32) = .empty;
        try parts.append(self.arena, try self.both(depth + 1));
        while (self.isWord("or")) {
            try self.advance();
            try parts.append(self.arena, try self.both(depth + 1));
        }
        return if (parts.items.len == 1) parts.items[0] else self.add(.{ .any_of = parts.items });
    }

    fn both(self: *Parser, depth: usize) Failure!u32 {
        var parts: std.ArrayList(u32) = .empty;
        try parts.append(self.arena, try self.negated(depth + 1));
        while (self.isWord("and")) {
            try self.advance();
            try parts.append(self.arena, try self.negated(depth + 1));
        }
        return if (parts.items.len == 1) parts.items[0] else self.add(.{ .all_of = parts.items });
    }

    fn negated(self: *Parser, depth: usize) Failure!u32 {
        if (depth > max_depth) return error.TooComplex;
        if (self.isWord("not")) {
            try self.advance();
            return self.add(.{ .not = try self.negated(depth + 1) });
        }
        if (self.token == .open) {
            try self.advance();
            const inner = try self.either(depth + 1);
            try self.expect(.close);
            return inner;
        }
        if (self.token != .word) return error.InvalidFilter;
        const name = self.token.word;
        try self.advance();

        if (self.token == .open) {
            const radius = std.ascii.eqlIgnoreCase(name, "geo_radius");
            const box = std.ascii.eqlIgnoreCase(name, "geo_box");
            const polygon = std.ascii.eqlIgnoreCase(name, "geo_polygon");
            if (std.ascii.eqlIgnoreCase(name, "number")) return self.numbered();
            for ([_][]const u8{ "is_null", "is_empty", "has_member" }, [_]Member{ .null, .empty, .any }) |known, what| {
                if (!std.ascii.eqlIgnoreCase(name, known)) continue;
                try self.advance();
                if (self.token != .word) return error.InvalidFilter;
                const column = self.token.word;
                try self.advance();
                try self.expect(.close);
                return self.add(.{ .member = .{ .column = column, .what = what } });
            }
            if (!radius and !box and !polygon) return error.InvalidFilter;
            try self.advance();
            if (self.token != .word) return error.InvalidFilter;
            const column = self.token.word;
            try self.advance();
            if (polygon) {
                var coords: std.ArrayList(f64) = .empty;
                while (self.token == .comma) {
                    try self.advance();
                    if (self.token != .word) return error.InvalidFilter;
                    const v = std.fmt.parseFloat(f64, self.token.word) catch return error.InvalidFilter;
                    if (!std.math.isFinite(v)) return error.InvalidFilter;
                    try coords.append(self.arena, v);
                    try self.advance();
                }
                try self.expect(.close);
                if (coords.items.len < 6 or (coords.items.len % 2) != 0) return error.InvalidFilter;
                const verts = try self.arena.alloc([2]f64, coords.items.len / 2);
                for (verts, 0..) |*slot, vi| slot.* = .{ coords.items[vi * 2], coords.items[vi * 2 + 1] };
                return self.add(.{ .geo_polygon = .{ .column = column, .vertices = verts } });
            }
            var numbers: [4]f64 = undefined;
            const wanted: usize = if (radius) 3 else 4;
            for (numbers[0..wanted]) |*slot| {
                try self.expect(.comma);
                if (self.token != .word) return error.InvalidFilter;
                slot.* = std.fmt.parseFloat(f64, self.token.word) catch return error.InvalidFilter;
                if (!std.math.isFinite(slot.*)) return error.InvalidFilter;
                try self.advance();
            }
            try self.expect(.close);
            if (radius) {
                if (@abs(numbers[0]) > 90) return error.InvalidFilter;
                // A map that was turned past the date line says 190 for -170.
                return self.add(.{ .geo_radius = .{ .column = column, .centre = .{ numbers[0], turned(numbers[1]) }, .metres = numbers[2] } });
            }
            return self.add(.{ .geo_box = .{ .column = column, .from = .{ numbers[0], numbers[1] }, .to = .{ numbers[2], numbers[3] } } });
        }
        if (self.isWord("exists")) {
            try self.advance();
            return self.add(.{ .exists = name });
        }
        if (self.isWord("starts")) {
            try self.advance();
            if (!self.isWord("with")) return error.InvalidFilter;
            try self.advance();
            const lit = try self.literal();
            return self.add(.{ .starts_with = .{ .column = name, .prefix = lit.text } });
        }
        if (self.isWord("contains")) {
            try self.advance();
            const lit = try self.literal();
            return self.add(.{ .contains = .{ .column = name, .needle = lit.text } });
        }
        if (self.isWord("has")) {
            try self.advance();
            const words = try self.literal();
            return self.add(.{ .has = .{ .field = name, .text = words.text } });
        }
        if (self.isWord("is")) {
            try self.advance();
            const words = try self.literal();
            return self.add(.{ .is = .{ .field = name, .text = words.text } });
        }
        if (self.isWord("in")) {
            try self.advance();
            try self.expect(.open_list);
            var values: std.ArrayList(Literal) = .empty;
            while (self.token != .close_list) {
                if (values.items.len > 0) try self.expect(.comma);
                try values.append(self.arena, try self.literal());
            }
            try self.advance();
            return self.add(.{ .in = .{ .column = name, .values = values.items } });
        }
        if (self.token != .op) return error.InvalidFilter;
        const op = self.token.op;
        try self.advance();
        return self.add(.{ .compare = .{ .column = name, .op = op, .value = try self.literal() } });
    }

    /// What follows `number`: `(column) > 5` or `(column, 5, 7)`.
    fn numbered(self: *Parser) Failure!u32 {
        try self.advance();
        if (self.token != .word) return error.InvalidFilter;
        const column = self.token.word;
        try self.advance();
        if (self.token == .comma) {
            try self.advance();
            const low = try self.finite();
            try self.expect(.comma);
            const high = try self.finite();
            try self.expect(.close);
            return self.add(.{ .number_range = .{ .column = column, .low = low, .high = high } });
        }
        try self.expect(.close);
        if (self.token != .op) return error.InvalidFilter;
        const op = self.token.op;
        try self.advance();
        return self.add(.{ .number = .{ .column = column, .op = op, .value = try self.finite() } });
    }

    fn finite(self: *Parser) Failure!f64 {
        if (self.token != .word) return error.InvalidFilter;
        const value = std.fmt.parseFloat(f64, self.token.word) catch return error.InvalidFilter;
        if (!std.math.isFinite(value)) return error.InvalidFilter;
        try self.advance();
        return value;
    }

    fn literal(self: *Parser) Failure!Literal {
        const value: Literal = switch (self.token) {
            .word => |text| .{ .text = text },
            .string => |text| .{ .text = text, .quoted = true },
            else => return error.InvalidFilter,
        };
        try self.advance();
        return value;
    }
};

/// Those of `docs`, which have every word, where the words one after the other are the whole
/// of one value. `words` holds each word's posting lists and `forward` the field's record of
/// where its values end.
fn wholeValue(arena: Allocator, forward: []const u8, doc_count: u32, words: []const []const []const u8, docs: []const u32) ![]const u32 {
    const Reader = struct { list: postings.Iterator, at: u32 = 0, started: bool = false };
    const readers = try arena.alloc([]Reader, words.len);
    for (readers, words) |*slot, lists| {
        slot.* = try arena.alloc(Reader, lists.len);
        for (slot.*, lists) |*reader, list| reader.* = .{ .list = postings.Iterator.init(list) };
    }
    const places = try arena.alloc(std.ArrayList(u32), words.len);
    for (places) |*place| place.* = .empty;
    var in_field: std.ArrayList(segment.Forward.Start) = .empty;
    var kept: std.ArrayList(u32) = .empty;
    const n: u32 = @intCast(words.len);
    for (docs) |doc| {
        for (readers, places) |word, *place| {
            place.clearRetainingCapacity();
            for (word) |*reader| {
                if (!reader.started or reader.at < doc) {
                    reader.at = reader.list.advance(doc);
                    reader.started = true;
                }
                if (reader.at == doc) try reader.list.positions(arena, place);
            }
            std.sort.pdq(u32, place.items, {}, std.sort.asc(u32));
        }
        in_field.clearRetainingCapacity();
        try segment.Forward.read(arena, try segment.Forward.record(forward, doc_count, doc), &in_field);
        const all = in_field.items;
        const there = for (places[0].items) |start| {
            const follows = for (places[1..], 1..) |place, nth| {
                if (std.mem.indexOfScalar(u32, place.items, start + @as(u32, @intCast(nth))) == null) break false;
            } else true;
            if (!follows) continue;
            // The word before is in another value, and so is the word after.
            const at = for (all, 0..) |word, i| {
                if (word.place == start) break i;
            } else continue;
            if (at > 0 and all[at].place - all[at - 1].place == 1) continue;
            const last = at + n - 1;
            if (last >= all.len) continue;
            if (last + 1 < all.len and all[last + 1].place - all[last].place == 1) continue;
            break true;
        } else false;
        if (there) try kept.append(arena, doc);
    }
    return kept.items;
}

pub const Filter = struct {
    tests: []const Test,
    root: u32,
    /// Groups of posting lists: every document that passes is in a list of each group. A
    /// search starts from these instead of trying every document. See `segment.Allow`.
    required: []const []const []const u8 = &.{},
    /// True when a document passes exactly when it is in a list of every group of `required`
    /// and in none of `excluded`.
    required_exact: bool = false,
    /// Lists of documents that do not pass, as of `country != FR`. Only with `required_exact`.
    excluded: []const []const u8 = &.{},
    /// Optional direct column check for dense single-column filters (`country = FR`, `country != FR`, `x 500..800`).
    fast_filter: ?segment.FastFilter = null,

    /// A keyword test of more values than this is not turned into lists.
    pub const most_lists = 64;
    const most_groups = 4;

    const Test = union(enum) {
        all,
        none,
        all_of: []const u32,
        any_of: []const u32,
        not: u32,
        exists: *const columns.Column,
        int: struct { column: *const columns.Column, op: Op, value: i64 },
        /// Inclusive integer range `[low, high]`, folded from `>=` / `>` and `<=` / `<` in `AND`.
        int_range: struct { column: *const columns.Column, low: i64, high: i64 },
        /// Sorted distinct integers for `col IN [...]`: 1 column read per document.
        int_set: struct { column: *const columns.Column, values: []const i64 },
        number: struct { column: *const columns.Column, op: Op, value: f64 },
        /// A keyword column with a value whose number is from `low` up to, not including, `high`.
        keyword: struct { column: *const columns.Column, low: u32, high: u32 },
        /// Sorted distinct keyword numbers for `col IN [...]`: 1 column read per document.
        keyword_set: struct { column: *const columns.Column, values: []const u32 },
        geo_radius: struct {
            column: *const columns.Column,
            centre: [2]f64,
            metres: f64,
            box: [2][2]f64,
            lat_lo: i32,
            lat_hi: i32,
            lng_lo: i32,
            lng_hi: i32,
            wraps_dateline: bool,
            lat1_rad: f64,
            cos_lat1: f64,
            lng1_deg: f64,
            a_min: f64,
            a_max: f64,
        },
        geo_box: struct { column: *const columns.Column, from: [2]f64, to: [2]f64 },
        geo_polygon: struct { column: *const columns.Column, vertices: []const [2]f64, box: [2][2]f64, across: bool },
        /// The documents that pass, smallest first: read once from the words' own lists.
        /// `groups` are those lists, one group for each word: a document that passes is in a
        /// list of every group.
        docs: struct { docs: []const u32, groups: []const []const []const u8 = &.{} },
    };

    /// The documents that pass, smallest first, when the whole filter is one list of them.
    pub fn listed(self: *const Filter) ?[]const u32 {
        return switch (self.tests[self.root]) {
            .docs => |it| it.docs,
            else => null,
        };
    }

    pub fn init(arena: Allocator, expr: Expr, index: *const segment.Segment) (Error || Allocator.Error)!Filter {
        return initWith(arena, expr, index, most_lists);
    }

    /// Like `init`, with another limit than `most_lists` on the lists of one group.
    pub fn initWith(arena: Allocator, expr: Expr, index: *const segment.Segment, lists: usize) (Error || Allocator.Error)!Filter {
        var tests: std.ArrayList(Test) = .empty;
        const root = try build(arena, &tests, expr, expr.root, index);
        const fast_filter = buildFastFilter(tests.items, root);

        // The whole filter as lists, when it can be said with nothing but them.
        var exact = Exact{ .arena = arena, .tests = tests.items, .most = lists };
        if (try exact.with(root) and exact.groups.items.len <= most_groups) {
            return .{ .tests = tests.items, .root = root, .required = exact.groups.items, .required_exact = true, .excluded = exact.excluded.items, .fast_filter = fast_filter };
        }

        var required: []const []const []const u8 = (try requiredOf(arena, tests.items, root, lists)) orelse &.{};
        if (required.len > most_groups) {
            // Pick the `most_groups` most selective groups (fewest total docs) rather than the first 4.
            const Ranked = struct {
                group: []const []const u8,
                docs: u64,
                fn lt(_: void, a: @This(), b: @This()) bool {
                    return a.docs < b.docs;
                }
            };
            const ranked = try arena.alloc(Ranked, required.len);
            for (ranked, required) |*slot, group| {
                var total: u64 = 0;
                for (group) |list| total += postings.Iterator.init(list).len();
                slot.* = .{ .group = group, .docs = total };
            }
            std.sort.pdq(Ranked, ranked, {}, Ranked.lt);
            const picked = try arena.alloc([]const []const u8, most_groups);
            for (picked, ranked[0..most_groups]) |*slot, item| slot.* = item.group;
            required = picked;
        }
        return .{ .tests = tests.items, .root = root, .required = required, .fast_filter = fast_filter };
    }

    fn buildFastFilter(tests: []const Test, root: u32) ?segment.FastFilter {
        switch (tests[root]) {
            .keyword => |it| {
                if (!it.column.several and (it.column.width == 1 or it.column.width == 2) and it.high == it.low + 1) {
                    return .{ .kw_eq = .{ .col = it.column, .code = it.low + 1 } };
                }
            },
            .int => |it| if (it.op == .ne) return intOtherThan(it.column, it.value),
            .not => |inner| {
                if (tests[inner] == .int and tests[inner].int.op == .eq) return intOtherThan(tests[inner].int.column, tests[inner].int.value);
                if (tests[inner] == .keyword) {
                    const it = tests[inner].keyword;
                    if (!it.column.several and (it.column.width == 1 or it.column.width == 2) and it.high == it.low + 1) {
                        return .{ .kw_ne = .{ .col = it.column, .code = it.low + 1 } };
                    }
                }
            },
            .int_range => |it| {
                const col = it.column;
                if (col.present.len == 0 and (col.width == 1 or col.width == 2 or col.width == 4 or col.width == 8)) {
                    if (it.high < col.least) return null;
                    const eff_low = @max(it.low, col.least);
                    if (eff_low > it.high) return null;
                    const low_off = @as(u64, @bitCast(eff_low)) -% @as(u64, @bitCast(col.least));
                    const span = @as(u64, @bitCast(it.high)) -% @as(u64, @bitCast(eff_low));
                    return .{ .int_range = .{ .col = col, .low_off = low_off, .span = span } };
                }
            },
            else => {},
        }
        return null;
    }

    /// `column != value`, read straight from the column. Null when some document has no value,
    /// since what is stored for it says nothing.
    fn intOtherThan(column: *const columns.Column, value: i64) ?segment.FastFilter {
        if (column.present.len != 0) return null;
        return switch (column.width) {
            1, 2, 4, 8 => .{ .int_ne = .{ .col = column, .off = @as(u64, @bitCast(value)) -% @as(u64, @bitCast(column.least)) } },
            else => null,
        };
    }

    /// A filter put as posting lists alone: a document passes when it is in a list of every
    /// group and in none that is excluded. Every part of an `AND` adds to one or the other, so
    /// `country = DK AND NOT kind = path` needs no document looked at.
    const Exact = struct {
        arena: Allocator,
        tests: []const Test,
        /// No more lists than this in a group, nor excluded in all.
        most: usize,
        groups: std.ArrayList([]const []const u8) = .empty,
        excluded: std.ArrayList([]const u8) = .empty,

        /// Adds what a document needs to pass the test at `at`. False when lists cannot say it,
        /// and then what was gathered means nothing.
        fn with(self: *Exact, at: u32) Allocator.Error!bool {
            switch (self.tests[at]) {
                .all => return true,
                .none => {
                    try self.groups.append(self.arena, &.{});
                    return true;
                },
                .all_of => |parts| {
                    for (parts) |part| {
                        if (!try self.with(part)) return false;
                    }
                    return true;
                },
                .not => |inner| return self.without(inner),
                else => {
                    const group = (try self.listsOf(at)) orelse return false;
                    try self.groups.append(self.arena, group);
                    return true;
                },
            }
        }

        /// Adds what a document needs to fail the test at `at`.
        fn without(self: *Exact, at: u32) Allocator.Error!bool {
            switch (self.tests[at]) {
                .all => {
                    try self.groups.append(self.arena, &.{});
                    return true;
                },
                .none => return true,
                // Not one or the other is neither.
                .any_of => |parts| {
                    for (parts) |part| {
                        if (!try self.without(part)) return false;
                    }
                    return true;
                },
                .not => |inner| return self.with(inner),
                else => {
                    const group = (try self.listsOf(at)) orelse return false;
                    if (self.excluded.items.len + group.len > self.most) return false;
                    try self.excluded.appendSlice(self.arena, group);
                    return true;
                },
            }
        }

        /// The lists that together hold the documents passing a test and no others, or null.
        fn listsOf(self: *Exact, at: u32) Allocator.Error!?[]const []const u8 {
            switch (self.tests[at]) {
                .none => return &.{},
                .keyword, .keyword_set => {
                    const groups = (try requiredOf(self.arena, self.tests, at, self.most)) orelse return null;
                    return groups[0];
                },
                .any_of => |parts| {
                    var lists: std.ArrayList([]const u8) = .empty;
                    for (parts) |part| {
                        const more = (try self.listsOf(part)) orelse return null;
                        if (lists.items.len + more.len > self.most) return null;
                        try lists.appendSlice(self.arena, more);
                    }
                    return lists.items;
                },
                else => return null,
            }
        }
    };

    /// The groups of lists that a test needs a document to be in, or null when it is not
    /// known to need any.
    fn requiredOf(arena: Allocator, tests: []const Test, at: u32, most: usize) Allocator.Error!?[]const []const []const u8 {
        switch (tests[at]) {
            .none => return try arena.dupe([]const []const u8, &.{&.{}}),
            .docs => |it| return if (it.groups.len == 0) null else it.groups,
            .keyword => |it| {
                if (it.high > it.low and it.high - it.low > most) return null;
                var lists: std.ArrayList([]const u8) = .empty;
                var number = it.low;
                while (number < it.high) : (number += 1) try lists.append(arena, it.column.docsWith(number));
                return try arena.dupe([]const []const u8, &.{lists.items});
            },
            .keyword_set => |it| {
                if (it.values.len == 0) return try arena.dupe([]const []const u8, &.{&.{}});
                if (it.values.len > most) return null;
                const lists = try arena.alloc([]const u8, it.values.len);
                for (it.values, lists) |number, *slot| slot.* = it.column.docsWith(number);
                return try arena.dupe([]const []const u8, &.{lists});
            },
            .all_of => |parts| {
                var groups: std.ArrayList([]const []const u8) = .empty;
                for (parts) |part| {
                    if (try requiredOf(arena, tests, part, most)) |more| try groups.appendSlice(arena, more);
                }
                return if (groups.items.len == 0) null else groups.items;
            },
            .any_of => |parts| {
                // A document passes one of them, so it is in a list of one of them: that is one
                // group, as long as each of them is.
                var lists: std.ArrayList([]const u8) = .empty;
                for (parts) |part| {
                    const groups = (try requiredOf(arena, tests, part, most)) orelse return null;
                    if (groups.len != 1) return null;
                    try lists.appendSlice(arena, groups[0]);
                    if (lists.items.len > most) return null;
                }
                return try arena.dupe([]const []const u8, &.{lists.items});
            },
            .int => |it| return if (it.op == .ne) null else bucketLists(arena, tests[at], most),
            .int_range => return bucketLists(arena, tests[at], most),
            .int_set => return bucketLists(arena, tests[at], most),
            .number => |it| return if (it.op == .ne) null else bucketLists(arena, tests[at], most),
            .geo_radius, .geo_box, .geo_polygon => return bucketLists(arena, tests[at], most),
            else => return null,
        }
    }

    /// The lists of the buckets that can hold a document passing a test on numbers or
    /// points, as one group. When too many buckets can, the lists of their groups; null when
    /// even that is more than is worth reading.
    fn bucketLists(arena: Allocator, made: Test, most: usize) Allocator.Error!?[]const []const []const u8 {
        const column = switch (made) {
            inline .int, .int_range, .int_set, .number, .geo_radius, .geo_box, .geo_polygon => |it| it.column,
            else => unreachable,
        };
        const area: [2][2]f64 = switch (made) {
            .geo_radius => |it| it.box,
            .geo_box => |it| .{ .{ @min(it.from[0], it.to[0]), it.from[1] }, .{ @max(it.from[0], it.to[0]), it.to[1] } },
            .geo_polygon => |it| it.box,
            else => undefined,
        };
        var can: std.ArrayList(u32) = .empty;
        for (0..column.buckets) |at| {
            const bucket: u32 = @intCast(at);
            const may = switch (made) {
                .int => |it| reaches(i64, column.bucketInts(bucket), it.op, it.value),
                .int_range => |it| blk: {
                    const b = column.bucketInts(bucket);
                    break :blk b[1] >= it.low and b[0] <= it.high;
                },
                .int_set => |it| blk: {
                    const b = column.bucketInts(bucket);
                    var hit = false;
                    for (it.values) |v| {
                        if (b[0] <= v and v <= b[1]) {
                            hit = true;
                            break;
                        }
                    }
                    break :blk hit;
                },
                .number => |it| reaches(f64, column.bucketNumbers(bucket), it.op, it.value),
                .geo_radius, .geo_box, .geo_polygon => columns.boxesMeet(column.bucketBox(bucket), area),
                else => unreachable,
            };
            if (may) try can.append(arena, bucket);
        }
        // If more than a quarter of all buckets can match (and more than 4 buckets),
        // scanning buckets is rarely narrower than evaluating the column directly.
        if (can.items.len > 4 and can.items.len * 4 > column.buckets) return null;
        var lists: std.ArrayList([]const u8) = .empty;
        if (can.items.len <= most) {
            for (can.items) |bucket| try lists.append(arena, column.bucketDocs(bucket));
        } else {
            var last: ?u32 = null;
            for (can.items) |bucket| {
                const group = bucket / column.bucket_fan;
                if (last == group) continue;
                last = group;
                try lists.append(arena, column.groupDocs(group));
            }
            if (lists.items.len > most) return null;
        }
        return try arena.dupe([]const []const u8, &.{lists.items});
    }

    fn put(arena: Allocator, tests: *std.ArrayList(Test), made: Test) !u32 {
        try tests.append(arena, made);
        return @intCast(tests.items.len - 1);
    }

    fn find(index: *const segment.Segment, name: []const u8) Error!*const columns.Column {
        return index.column(name) orelse error.UnknownColumn;
    }

    fn build(arena: Allocator, tests: *std.ArrayList(Test), expr: Expr, at: u32, index: *const segment.Segment) (Error || Allocator.Error)!u32 {
        switch (expr.nodes[at]) {
            .all => return put(arena, tests, .all),
            .all_of, .any_of => |parts| {
                const made = try arena.alloc(u32, parts.len);
                for (parts, made) |part, *slot| slot.* = try build(arena, tests, expr, part, index);
                if (expr.nodes[at] == .all_of and made.len >= 2) {
                    // Fold same-column integer lower+upper bounds (e.g., `x >= 500 AND x <= 800`)
                    // into a single `int_range` test (1 column read + 1 unsigned compare per doc).
                    var folded: std.ArrayList(u32) = .empty;
                    const used = try arena.alloc(bool, made.len);
                    @memset(used, false);
                    for (made, 0..) |id_a, i| {
                        if (used[i]) continue;
                        if (tests.items[id_a] == .int) {
                            const ta = tests.items[id_a].int;
                            if (ta.op == .ge or ta.op == .gt or ta.op == .le or ta.op == .lt) {
                                var low: i64 = std.math.minInt(i64);
                                var high: i64 = std.math.maxInt(i64);
                                var empty_range = false;
                                var count_same: usize = 0;
                                for (made[i..], i..) |id_b, j| {
                                    if (used[j] or tests.items[id_b] != .int) continue;
                                    const tb = tests.items[id_b].int;
                                    if (tb.column != ta.column) continue;
                                    switch (tb.op) {
                                        .ge => low = @max(low, tb.value),
                                        .gt => {
                                            if (tb.value == std.math.maxInt(i64)) empty_range = true else low = @max(low, tb.value + 1);
                                        },
                                        .le => high = @min(high, tb.value),
                                        .lt => {
                                            if (tb.value == std.math.minInt(i64)) empty_range = true else high = @min(high, tb.value - 1);
                                        },
                                        else => continue,
                                    }
                                    used[j] = true;
                                    count_same += 1;
                                }
                                if (count_same >= 2) {
                                    if (empty_range or low > high) return put(arena, tests, .none);
                                    try folded.append(arena, try put(arena, tests, .{ .int_range = .{ .column = ta.column, .low = low, .high = high } }));
                                    continue;
                                }
                                used[i] = false;
                            }
                        }
                        used[i] = true;
                        try folded.append(arena, id_a);
                    }
                    if (folded.items.len == 1) return folded.items[0];
                    return put(arena, tests, .{ .all_of = folded.items });
                }
                return put(arena, tests, if (expr.nodes[at] == .all_of) .{ .all_of = made } else .{ .any_of = made });
            },
            .not => |inner| return put(arena, tests, .{ .not = try build(arena, tests, expr, inner, index) }),
            .exists => |name| return put(arena, tests, .{ .exists = try find(index, name) }),
            .member => |it| {
                const column = try find(index, it.column);
                const lacking = index.lacking(it.column, column) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFilter;
                const docs = switch (it.what) {
                    .null => lacking.nulls,
                    .empty => lacking.empties,
                    .any => lacking.named,
                };
                const known = try put(arena, tests, if (docs.len == 0) .none else .{ .docs = .{ .docs = docs } });
                if (it.what != .any) return known;
                const both = try arena.dupe(u32, &.{ try put(arena, tests, .{ .exists = column }), known });
                return put(arena, tests, .{ .any_of = both });
            },
            .has => |has| {
                if (index.field(has.field) == null) return error.UnknownColumn;
                const docs = index.matching(arena, has.text, .{
                    .fields = &.{has.field},
                    .prefix = false,
                    .typos = 0,
                    .drop_words = false,
                    .split_join = false,
                    .parse_phrases = false,
                    .parse_syntax = false,
                    .limit = std.math.maxInt(usize),
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidFilter,
                };
                const found = docs orelse return put(arena, tests, .none);
                // Each word's lists in the field, for a search with no words of its own to
                // start from.
                var groups: std.ArrayList([]const []const u8) = .empty;
                const field = index.field(has.field).?;
                var words = analysis.Tokenizer.init(has.text, index.config);
                var buf: [analysis.max_token_len]u8 = undefined;
                while (words.next(&buf)) |word| {
                    const offset = field.dictionary.get(word.text) orelse continue;
                    var lists: std.ArrayList([]const u8) = .empty;
                    for (segment.entryLists(field.postings, offset)) |maybe| {
                        if (maybe) |list| try lists.append(arena, list);
                    }
                    if (lists.items.len > 0 and groups.items.len < most_groups) try groups.append(arena, lists.items);
                }
                return put(arena, tests, .{ .docs = .{ .docs = found, .groups = groups.items } });
            },
            .is => |is| {
                const field = index.field(is.field) orelse return error.UnknownColumn;
                var all: std.ArrayList([]const []const u8) = .empty;
                var words = analysis.Tokenizer.init(is.text, index.config);
                var buf: [analysis.max_token_len]u8 = undefined;
                while (words.next(&buf)) |word| {
                    const offset = field.dictionary.get(word.text) orelse return put(arena, tests, .none);
                    var lists: std.ArrayList([]const u8) = .empty;
                    for (segment.entryLists(field.postings, offset)) |maybe| {
                        if (maybe) |list| try lists.append(arena, list);
                    }
                    if (all.items.len == 0) {
                        // The first of a word's lists is of the documents where it is a whole
                        // value, which for one word is the answer.
                        const whole = segment.entryLists(field.postings, offset)[0];
                        try all.append(arena, if (whole) |list| try arena.dupe([]const u8, &.{list}) else &.{});
                    }
                    try all.append(arena, lists.items);
                }
                if (all.items.len == 0) return put(arena, tests, .none);
                var docs: std.ArrayList(u32) = .empty;
                if (all.items.len == 2) {
                    const whole = all.items[0];
                    if (whole.len == 0) return put(arena, tests, .none);
                    var list = postings.Iterator.init(whole[0]);
                    var doc = list.next();
                    while (doc != postings.no_more) : (doc = list.next()) try docs.append(arena, doc);
                    return put(arena, tests, .{ .docs = .{ .docs = docs.items, .groups = try arena.dupe([]const []const u8, &.{whole}) } });
                }
                const found = index.matching(arena, is.text, .{
                    .fields = &.{is.field},
                    .prefix = false,
                    .typos = 0,
                    .drop_words = false,
                    .split_join = false,
                    .parse_phrases = false,
                    .parse_syntax = false,
                    .limit = std.math.maxInt(usize),
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidFilter,
                } orelse return put(arena, tests, .none);
                const exact = wholeValue(arena, field.forward, index.doc_count, all.items[1..], found) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidFilter,
                };
                if (exact.len == 0) return put(arena, tests, .none);
                return put(arena, tests, .{ .docs = .{ .docs = exact, .groups = all.items[1..@min(all.items.len, 1 + most_groups)] } });
            },
            .compare => |compare| return comparison(arena, tests, try find(index, compare.column), compare.op, compare.value),
            .in => |in| {
                const column = try find(index, in.column);
                if (column.kind == .keyword and in.values.len >= 2) {
                    var nums: std.ArrayList(u32) = .empty;
                    try nums.ensureTotalCapacity(arena, in.values.len);
                    for (in.values) |lit| {
                        const lower = column.lowerBound(lit.text);
                        if (lower < column.count and std.mem.eql(u8, column.text(lower), lit.text)) {
                            nums.appendAssumeCapacity(lower);
                        }
                    }
                    if (nums.items.len == 0) return put(arena, tests, .none);
                    std.sort.pdq(u32, nums.items, {}, std.sort.asc(u32));
                    var uniq: usize = 1;
                    for (nums.items[1..]) |v| {
                        if (v != nums.items[uniq - 1]) {
                            nums.items[uniq] = v;
                            uniq += 1;
                        }
                    }
                    if (uniq == 1) return put(arena, tests, .{ .keyword = .{ .column = column, .low = nums.items[0], .high = nums.items[0] + 1 } });
                    return put(arena, tests, .{ .keyword_set = .{ .column = column, .values = nums.items[0..uniq] } });
                }
                if (column.kind == .int and in.values.len >= 2) {
                    var ints: std.ArrayList(i64) = .empty;
                    try ints.ensureTotalCapacity(arena, in.values.len);
                    var all_int = true;
                    for (in.values) |lit| {
                        if (lit.quoted) return error.WrongType;
                        if (std.ascii.eqlIgnoreCase(lit.text, "true")) {
                            ints.appendAssumeCapacity(1);
                        } else if (std.ascii.eqlIgnoreCase(lit.text, "false")) {
                            ints.appendAssumeCapacity(0);
                        } else if (std.fmt.parseInt(i64, lit.text, 10)) |whole| {
                            ints.appendAssumeCapacity(whole);
                        } else |_| {
                            all_int = false;
                            break;
                        }
                    }
                    if (all_int) {
                        std.sort.pdq(i64, ints.items, {}, std.sort.asc(i64));
                        var uniq: usize = 1;
                        for (ints.items[1..]) |v| {
                            if (v != ints.items[uniq - 1]) {
                                ints.items[uniq] = v;
                                uniq += 1;
                            }
                        }
                        if (uniq == 1) return put(arena, tests, .{ .int = .{ .column = column, .op = .eq, .value = ints.items[0] } });
                        return put(arena, tests, .{ .int_set = .{ .column = column, .values = ints.items[0..uniq] } });
                    }
                }
                const made = try arena.alloc(u32, in.values.len);
                for (in.values, made) |value, *slot| slot.* = try comparison(arena, tests, column, .eq, value);
                return put(arena, tests, .{ .any_of = made });
            },
            .geo_radius => |geo| {
                const column = try find(index, geo.column);
                if (column.kind != .geo) return error.WrongType;
                const lat1_rad = geo.centre[0] * std.math.rad_per_deg;
                const lng1_deg = geo.centre[1];
                const a_min: f64, const a_max: f64 = if (geo.metres < 0)
                    .{ -1.0, -1.0 }
                else if (geo.metres == 0)
                    .{ -1.0, 1e-11 }
                else if (geo.metres >= std.math.pi * columns.earth_radius)
                    .{ 2.0, 2.0 }
                else blk: {
                    const s = @sin(geo.metres / (2.0 * columns.earth_radius));
                    const a_t = s * s;
                    break :blk .{ a_t - 1e-11, a_t + 1e-11 };
                };
                const box = columns.boxAround(geo.centre, geo.metres);
                return put(arena, tests, .{ .geo_radius = .{
                    .column = column,
                    .centre = geo.centre,
                    .metres = geo.metres,
                    .box = box,
                    .lat_lo = clampGeoI32(@floor(box[0][0] * columns.geo_scale) - 1.0, -900_000_000, 900_000_000),
                    .lat_hi = clampGeoI32(@ceil(box[1][0] * columns.geo_scale) + 1.0, -900_000_000, 900_000_000),
                    .lng_lo = clampGeoI32(@floor(box[0][1] * columns.geo_scale) - 1.0, -1_800_000_000, 1_800_000_000),
                    .lng_hi = clampGeoI32(@ceil(box[1][1] * columns.geo_scale) + 1.0, -1_800_000_000, 1_800_000_000),
                    .wraps_dateline = box[0][1] > box[1][1],
                    .lat1_rad = lat1_rad,
                    .cos_lat1 = @cos(lat1_rad),
                    .lng1_deg = lng1_deg,
                    .a_min = a_min,
                    .a_max = a_max,
                } });
            },
            .geo_box => |geo| {
                const column = try find(index, geo.column);
                if (column.kind != .geo) return error.WrongType;
                return put(arena, tests, .{ .geo_box = .{ .column = column, .from = geo.from, .to = geo.to } });
            },
            .geo_polygon => |geo| {
                const column = try find(index, geo.column);
                if (column.kind != .geo) return error.WrongType;
                if (geo.vertices.len < 3) return error.InvalidFilter;
                var min_lat = geo.vertices[0][0];
                var max_lat = geo.vertices[0][0];
                var min_lng = geo.vertices[0][1];
                var max_lng = geo.vertices[0][1];
                for (geo.vertices[1..]) |v| {
                    min_lat = @min(min_lat, v[0]);
                    max_lat = @max(max_lat, v[0]);
                    min_lng = @min(min_lng, v[1]);
                    max_lng = @max(max_lng, v[1]);
                }
                // One over the date line goes on past 180, or -180: 170 to 190.
                const across = min_lng < -180 or max_lng > 180;
                const west: f64 = if (!across) min_lng else if (max_lng - min_lng >= 360) -180 else turned(min_lng);
                const east: f64 = if (!across) max_lng else if (max_lng - min_lng >= 360) 180 else turned(max_lng);
                return put(arena, tests, .{ .geo_polygon = .{
                    .column = column,
                    .vertices = geo.vertices,
                    .across = across,
                    .box = .{ .{ min_lat, west }, .{ max_lat, east } },
                } });
            },
            .starts_with => |sw| {
                const column = try find(index, sw.column);
                if (column.kind != .keyword) return error.WrongType;
                const low = column.lowerBound(sw.prefix);
                var high = low;
                while (high < column.count and std.mem.startsWith(u8, column.text(high), sw.prefix)) : (high += 1) {}
                if (low >= high) return put(arena, tests, .none);
                return put(arena, tests, .{ .keyword = .{ .column = column, .low = low, .high = high } });
            },
            .placed => |all| {
                for (all) |one| {
                    if (one.index == index and one.docs.len > 0) return put(arena, tests, .{ .docs = .{ .docs = one.docs } });
                }
                return put(arena, tests, .none);
            },
            .number => |it| {
                const column = try find(index, it.column);
                if (column.kind != .keyword) return error.WrongType;
                // As with `=` and `!=`: exactly the documents the other does not pass.
                if (it.op == .ne) return put(arena, tests, .{ .not = try numeric(arena, tests, column, .eq, it.value, it.value) });
                return numeric(arena, tests, column, it.op, it.value, it.value);
            },
            .number_range => |it| {
                const column = try find(index, it.column);
                if (column.kind != .keyword) return error.WrongType;
                return numeric(arena, tests, column, null, it.low, it.high);
            },
            .contains => |ct| {
                const column = try find(index, ct.column);
                if (column.kind != .keyword) return error.WrongType;
                if (ct.needle.len == 0) return put(arena, tests, .{ .exists = column });
                var nums: std.ArrayList(u32) = .empty;
                for (0..column.count) |i| {
                    const id: u32 = @intCast(i);
                    if (std.mem.indexOf(u8, column.text(id), ct.needle) != null) {
                        try nums.append(arena, id);
                    }
                }
                if (nums.items.len == 0) return put(arena, tests, .none);
                if (nums.items.len == 1) return put(arena, tests, .{ .keyword = .{ .column = column, .low = nums.items[0], .high = nums.items[0] + 1 } });
                return put(arena, tests, .{ .keyword_set = .{ .column = column, .values = nums.items } });
            },
        }
    }

    /// The values of a keyword column that are numbers and compare so with `low`, or without
    /// an `op` are from `low` to `high`.
    fn numeric(arena: Allocator, tests: *std.ArrayList(Test), column: *const columns.Column, op: ?Op, low: f64, high: f64) (Error || Allocator.Error)!u32 {
        var found: std.ArrayList(u32) = .empty;
        for (0..column.count) |i| {
            const id: u32 = @intCast(i);
            const value = std.fmt.parseFloat(f64, column.text(id)) catch continue;
            const passes_it = if (op) |how| holds(f64, value, how, low) else value >= low and value <= high;
            if (passes_it) try found.append(arena, id);
        }
        if (found.items.len == 0) return put(arena, tests, .none);
        if (found.items.len == 1) return put(arena, tests, .{ .keyword = .{ .column = column, .low = found.items[0], .high = found.items[0] + 1 } });
        return put(arena, tests, .{ .keyword_set = .{ .column = column, .values = found.items } });
    }

    fn comparison(arena: Allocator, tests: *std.ArrayList(Test), column: *const columns.Column, op: Op, value: Literal) (Error || Allocator.Error)!u32 {
        // For keyword columns `!=` is the opposite of `=` (multi-value semantics).
        if (op == .ne and column.kind == .keyword) return put(arena, tests, .{ .not = try comparison(arena, tests, column, .eq, value) });
        switch (column.kind) {
            .geo => return error.WrongType,
            .keyword => {
                const lower = column.lowerBound(value.text);
                const exact = lower < column.count and std.mem.eql(u8, column.text(lower), value.text);
                const after = lower + @intFromBool(exact);
                const low, const high = switch (op) {
                    .eq => .{ lower, after },
                    .lt => .{ @as(u32, 0), lower },
                    .le => .{ @as(u32, 0), after },
                    .gt => .{ after, column.count },
                    .ge => .{ lower, column.count },
                    .ne => unreachable,
                };
                if (low >= high) return put(arena, tests, .none);
                return put(arena, tests, .{ .keyword = .{ .column = column, .low = low, .high = high } });
            },
            .int, .float => {
                if (value.quoted) return error.WrongType;
                if (column.kind == .int) {
                    if (std.ascii.eqlIgnoreCase(value.text, "true")) return put(arena, tests, .{ .int = .{ .column = column, .op = op, .value = 1 } });
                    if (std.ascii.eqlIgnoreCase(value.text, "false")) return put(arena, tests, .{ .int = .{ .column = column, .op = op, .value = 0 } });
                    if (std.fmt.parseInt(i64, value.text, 10)) |whole| {
                        return put(arena, tests, .{ .int = .{ .column = column, .op = op, .value = whole } });
                    } else |_| {}
                }
                const number = std.fmt.parseFloat(f64, value.text) catch return error.WrongType;
                if (std.math.isNan(number)) return error.WrongType;
                if (column.kind == .int) {
                    // Preserve exact 64-bit integer comparisons even when the literal is decimal
                    // or out of i64 range (avoids f64 precision loss for integers > 2^53).
                    const any_present = Test{ .int = .{ .column = column, .op = .ge, .value = std.math.minInt(i64) } };
                    const hi_exclusive: f64 = 9223372036854775808.0; // 2^63
                    const lo_inclusive: f64 = -9223372036854775808.0; // -2^63
                    if (number >= hi_exclusive) {
                        return put(arena, tests, switch (op) {
                            .ne => .all,
                            .lt, .le => any_present,
                            .eq, .gt, .ge => .none,
                        });
                    }
                    if (number < lo_inclusive) {
                        return put(arena, tests, switch (op) {
                            .ne => .all,
                            .gt, .ge => any_present,
                            .eq, .lt, .le => .none,
                        });
                    }
                    const floored = @floor(number);
                    if (floored == number) {
                        return put(arena, tests, .{ .int = .{ .column = column, .op = op, .value = @intFromFloat(floored) } });
                    }
                    const ceiled = @ceil(number);
                    return put(arena, tests, switch (op) {
                        .eq => .none,
                        .ne => .all,
                        .lt, .le => .{ .int = .{ .column = column, .op = .le, .value = @intFromFloat(floored) } },
                        .gt, .ge => if (ceiled >= hi_exclusive) .none else .{ .int = .{ .column = column, .op = .ge, .value = @intFromFloat(ceiled) } },
                    });
                }
                return put(arena, tests, .{ .number = .{ .column = column, .op = op, .value = number } });
            },
        }
    }

    pub fn passes(self: *const Filter, doc: u32) bool {
        return self.check(self.root, doc);
    }

    fn check(self: *const Filter, at: u32, doc: u32) bool {
        switch (self.tests[at]) {
            .all => return true,
            .none => return false,
            .all_of => |parts| {
                for (parts) |part| {
                    if (!self.check(part, doc)) return false;
                }
                return true;
            },
            .any_of => |parts| {
                for (parts) |part| {
                    if (self.check(part, doc)) return true;
                }
                return false;
            },
            .not => |inner| return !self.check(inner, doc),
            .exists => |column| return column.has(doc),
            .docs => |it| return std.sort.binarySearch(u32, it.docs, doc, struct {
                fn order(wanted: u32, have: u32) std.math.Order {
                    return std.math.order(wanted, have);
                }
            }.order) != null,
            .int => |it| {
                const v = it.column.int(doc) orelse return it.op == .ne;
                return holds(i64, v, it.op, it.value);
            },
            .int_range => |it| {
                const v = it.column.int(doc) orelse return false;
                return (@as(u64, @bitCast(v)) -% @as(u64, @bitCast(it.low))) <= (@as(u64, @bitCast(it.high)) -% @as(u64, @bitCast(it.low)));
            },
            .int_set => |it| {
                const v = it.column.int(doc) orelse return false;
                if (it.values.len <= 8) {
                    for (it.values) |w| if (w == v) return true;
                    return false;
                }
                return std.sort.binarySearch(i64, it.values, v, struct {
                    fn order(wanted: i64, have: i64) std.math.Order {
                        return std.math.order(wanted, have);
                    }
                }.order) != null;
            },
            .number => |it| {
                const v = it.column.number(doc) orelse return it.op == .ne;
                return holds(f64, v, it.op, it.value);
            },
            .keyword => |it| {
                var numbers = it.column.numbers(doc);
                // Smallest first, so the first one that is not too small decides.
                while (numbers.next()) |number| {
                    if (number >= it.low) return number < it.high;
                }
                return false;
            },
            .keyword_set => |it| {
                var numbers = it.column.numbers(doc);
                if (it.values.len <= 8) {
                    while (numbers.next()) |number| {
                        for (it.values) |w| if (w == number) return true;
                    }
                    return false;
                }
                while (numbers.next()) |number| {
                    if (std.sort.binarySearch(u32, it.values, number, struct {
                        fn order(wanted: u32, have: u32) std.math.Order {
                            return std.math.order(wanted, have);
                        }
                    }.order) != null) return true;
                }
                return false;
            },
            .geo_radius => |it| {
                const raw = it.column.geoRaw(doc) orelse return false;
                if (raw[0] < it.lat_lo or raw[0] > it.lat_hi) return false;
                if (!it.wraps_dateline) {
                    if (raw[1] < it.lng_lo or raw[1] > it.lng_hi) return false;
                } else {
                    if (raw[1] < it.lng_lo and raw[1] > it.lng_hi) return false;
                }
                const point: [2]f64 = .{
                    @as(f64, @floatFromInt(raw[0])) / columns.geo_scale,
                    @as(f64, @floatFromInt(raw[1])) / columns.geo_scale,
                };
                if (!inBox(point, it.box[0], it.box[1])) return false;
                const a = columns.haversineA(it.lat1_rad, it.cos_lat1, it.lng1_deg, point);
                if (a <= it.a_min) return true;
                if (a > it.a_max) return false;
                return columns.distance(it.centre, point) <= it.metres;
            },
            .geo_box => |it| {
                const point = it.column.geo(doc) orelse return false;
                return inBox(point, it.from, it.to);
            },
            .geo_polygon => |it| {
                const point = it.column.geo(doc) orelse return false;
                if (!inBox(point, it.box[0], it.box[1])) return false;
                if (pointInPolygon(point, it.vertices)) return true;
                return it.across and (pointInPolygon(.{ point[0], point[1] + 360 }, it.vertices) or
                    pointInPolygon(.{ point[0], point[1] - 360 }, it.vertices));
            },
        }
    }

    /// The documents that pass, as one bit each, put together from the posting lists of values
    /// and buckets: for whoever wants to know of all of them. A bucket wholly inside a range is
    /// taken without looking at a value in it, one wholly outside is not opened, and `NOT` turns
    /// the bits over. `whole` is false when time ran out first, and then documents are missing.
    ///
    /// Null when asking about few documents is less work: when some list they must all be in is
    /// short, or the whole filter is lists already.
    pub fn bits(self: *const Filter, arena: Allocator, doc_count: u32, stop: ?*segment.Stop) Allocator.Error!?struct { bits: []u64, whole: bool } {
        if (self.required_exact or self.tests[self.root] == .docs) return null;
        const words = try arena.alloc(u64, (@as(usize, doc_count) + 63) / 64);
        if (self.tests[self.root] == .all_of) for (self.required) |group| {
            var total: u64 = 0;
            for (group) |list| total += postings.Iterator.init(list).len();
            if (total < doc_count / 64) return null;
        };
        var sets = Sets{ .arena = arena, .filter = self, .docs = doc_count, .stop = stop };
        if (Sets.adds(self.tests[self.root])) {
            // What was found in time does pass.
            @memset(words, 0);
            try sets.add(self.root, words);
        } else {
            try sets.into(self.root, words);
            if (sets.late) @memset(words, 0);
        }
        return .{ .bits = words, .whole = !sets.late };
    }

    /// Sets of documents, one bit each, for the tests of a filter.
    const Sets = struct {
        arena: Allocator,
        filter: *const Filter,
        docs: u32,
        stop: ?*segment.Stop,
        looked: usize = 0,
        /// Time ran out: the sets are not to be trusted.
        late: bool = false,

        const Reach = enum { outside, partly, inside };

        fn spent(self: *Sets, documents: usize) bool {
            self.looked += documents;
            if (self.looked >= 4096) {
                self.looked = 0;
                if (self.stop) |stop| self.late = self.late or stop.look();
            }
            return self.late;
        }

        /// Whether `add` can do a test without a set of its own.
        fn adds(made: Test) bool {
            return switch (made) {
                .all_of, .any_of, .not, .all => false,
                .int => |it| it.op != .ne,
                .number => |it| it.op != .ne,
                else => true,
            };
        }

        /// Whether a test is answered from lists, not by asking about each document.
        fn byLists(made: Test) bool {
            return switch (made) {
                .exists => |column| column.kind != .keyword,
                else => true,
            };
        }

        /// Makes `out` the documents that pass a test.
        fn into(self: *Sets, at: u32, out: []u64) Allocator.Error!void {
            const tests = self.filter.tests;
            switch (tests[at]) {
                .all => self.ones(out),
                .not => |inner| {
                    try self.into(inner, out);
                    self.flip(out);
                },
                .any_of => |parts| {
                    @memset(out, 0);
                    for (parts) |part| {
                        if (self.late) return;
                        try self.add(part, out);
                    }
                },
                .all_of => |parts| {
                    self.ones(out);
                    var other: ?[]u64 = null;
                    var left: usize = self.docs;
                    for ([_]bool{ true, false }) |lists| for (parts) |part| {
                        if (self.late) return;
                        if (byLists(tests[part]) != lists) continue;
                        if (left < self.docs / 64 or (!lists and left < self.docs)) {
                            self.keep(part, out);
                        } else if (left == self.docs) {
                            try self.into(part, out);
                        } else {
                            if (other == null) other = try self.arena.alloc(u64, out.len);
                            try self.into(part, other.?);
                            for (out, other.?) |*word, also| word.* &= also;
                        }
                        left = segment.countBits(out);
                    };
                },
                .int => |it| if (it.op == .ne) {
                    @memset(out, 0);
                    try self.ofBuckets(it.column, Test{ .int = .{ .column = it.column, .op = .eq, .value = it.value } }, out, false);
                    self.flip(out);
                } else try self.ranged(it.column, tests[at], out),
                .number => |it| if (it.op == .ne) {
                    @memset(out, 0);
                    try self.ofBuckets(it.column, Test{ .number = .{ .column = it.column, .op = .eq, .value = it.value } }, out, false);
                    self.flip(out);
                } else try self.ranged(it.column, tests[at], out),
                .int_range => |it| try self.ranged(it.column, tests[at], out),
                else => {
                    @memset(out, 0);
                    try self.add(at, out);
                },
            }
        }

        /// Adds to `out` the documents that pass a test.
        fn add(self: *Sets, at: u32, out: []u64) Allocator.Error!void {
            const made = self.filter.tests[at];
            if (!adds(made)) {
                const own = try self.arena.alloc(u64, out.len);
                try self.into(at, own);
                for (out, own) |*word, also| word.* |= also;
                return;
            }
            switch (made) {
                .none => {},
                .exists => |column| if (column.kind == .keyword) {
                    for (0..self.docs) |doc| {
                        if (doc % 4096 == 0 and self.spent(4096)) return;
                        if (column.has(@intCast(doc))) set(out, @intCast(doc));
                    }
                } else if (column.present.len == 0) {
                    self.ones(out);
                } else {
                    for (column.present, 0..) |byte, i| out[i / 8] |= @as(u64, byte) << @intCast(i % 8 * 8);
                },
                .docs => |it| for (it.docs) |doc| set(out, doc),
                .keyword => |it| for (it.low..it.high) |number| {
                    if (self.addList(it.column.docsWith(@intCast(number)), out)) return;
                },
                .keyword_set => |it| for (it.values) |number| {
                    if (self.addList(it.column.docsWith(number), out)) return;
                },
                inline .int, .int_range, .int_set, .number, .geo_radius, .geo_box, .geo_polygon => |it| try self.ofBuckets(it.column, made, out, false),
                .all, .all_of, .any_of, .not => unreachable,
            }
        }

        /// `into` for a range of numbers: when most documents are in it, what is outside is read
        /// and turned over.
        fn ranged(self: *Sets, column: *const columns.Column, made: Test, out: []u64) Allocator.Error!void {
            @memset(out, 0);
            // A document in no bucket is outside too, and would be turned over with the rest.
            if (column.present.len == 0 and column.outside == 0) {
                var inside: usize = 0;
                for (0..column.buckets) |bucket| inside += @intFromBool(self.reachOf(column, made, @intCast(bucket)) == .inside);
                if (inside * 2 > column.buckets) {
                    try self.ofBuckets(column, made, out, true);
                    self.flip(out);
                    return;
                }
            }
            try self.ofBuckets(column, made, out, false);
        }

        /// Adds the documents with a value that passes, or with one that does not (`failing`).
        fn ofBuckets(self: *Sets, column: *const columns.Column, made: Test, out: []u64, failing: bool) Allocator.Error!void {
            const alone = Filter{ .tests = &.{made}, .root = 0 };
            for (0..column.buckets) |at| {
                const bucket: u32 = @intCast(at);
                const reach = self.reachOf(column, made, bucket);
                if (reach == if (failing) Reach.inside else Reach.outside) continue;
                const list = column.bucketDocs(bucket);
                if (reach != .partly) {
                    if (self.addList(list, out)) return;
                    continue;
                }
                var it = postings.Iterator.init(list);
                if (self.spent(it.len())) return;
                while (it.nextBlock()) |block| {
                    for (block) |doc| if (alone.check(0, doc) != failing) set(out, doc);
                }
            }
        }

        /// Whether the documents of a bucket all pass, or none does, as far as its bounds tell.
        fn reachOf(self: *const Sets, column: *const columns.Column, made: Test, bucket: u32) Reach {
            _ = self;
            switch (made) {
                .int => |it| return reachIn(i64, column.bucketInts(bucket), it.op, it.value),
                .number => |it| return reachIn(f64, column.bucketNumbers(bucket), it.op, it.value),
                .int_range => |it| {
                    const bounds = column.bucketInts(bucket);
                    if (bounds[1] < it.low or bounds[0] > it.high) return .outside;
                    return if (bounds[0] >= it.low and bounds[1] <= it.high) .inside else .partly;
                },
                .int_set => |it| {
                    const bounds = column.bucketInts(bucket);
                    for (it.values) |value| {
                        if (bounds[0] <= value and value <= bounds[1]) return if (bounds[0] == bounds[1]) .inside else .partly;
                    }
                    return .outside;
                },
                .geo_radius => |it| {
                    const box = column.bucketBox(bucket);
                    if (!columns.boxesMeet(box, it.box)) return .outside;
                    if (columns.atLeastAFast(it.centre, it.cos_lat1, box) > it.a_max) return .outside;
                    // On less than half the globe, and off the date line, the point of a box
                    // that is furthest from the centre is one of its corners.
                    if (!(it.a_min > 0 and it.a_max < 0.45) or it.wraps_dateline) return .partly;
                    if (!inBox(box[0], it.box[0], it.box[1]) or !inBox(box[1], it.box[0], it.box[1])) return .partly;
                    for ([4][2]f64{ box[0], box[1], .{ box[0][0], box[1][1] }, .{ box[1][0], box[0][1] } }) |corner| {
                        if (columns.haversineA(it.lat1_rad, it.cos_lat1, it.lng1_deg, corner) > it.a_min) return .partly;
                    }
                    return .inside;
                },
                .geo_box => |it| {
                    const box = column.bucketBox(bucket);
                    const south = @min(it.from[0], it.to[0]);
                    const north = @max(it.from[0], it.to[0]);
                    if (!columns.boxesMeet(box, .{ .{ south, it.from[1] }, .{ north, it.to[1] } })) return .outside;
                    // Across the date line both corners can be inside and the middle not.
                    if (it.from[1] > it.to[1]) return .partly;
                    return if (inBox(box[0], it.from, it.to) and inBox(box[1], it.from, it.to)) .inside else .partly;
                },
                .geo_polygon => |it| return if (columns.boxesMeet(column.bucketBox(bucket), it.box)) .partly else .outside,
                else => unreachable,
            }
        }

        fn reachIn(comptime T: type, bounds: [2]T, op: Op, wanted: T) Reach {
            if (!reaches(T, bounds, op, wanted)) return .outside;
            // The values between two that pass a comparison pass it too, except for `!=`.
            return if (op != .ne and holds(T, bounds[0], op, wanted) and holds(T, bounds[1], op, wanted)) .inside else .partly;
        }

        /// Adds a posting list. True when time ran out.
        fn addList(self: *Sets, list: []const u8, out: []u64) bool {
            var it = postings.Iterator.init(list);
            if (self.spent(it.len())) return true;
            while (it.nextBlock()) |block| {
                for (block) |doc| set(out, doc);
            }
            return false;
        }

        /// Leaves in `out` what passes a test, asking about each document there.
        fn keep(self: *Sets, at: u32, out: []u64) void {
            for (out, 0..) |*word, i| {
                var rest = word.*;
                if (rest == 0) continue;
                if (self.spent(@popCount(rest))) return;
                while (rest != 0) : (rest &= rest - 1) {
                    const bit: u6 = @intCast(@ctz(rest));
                    if (!self.filter.check(at, @intCast(i * 64 + bit))) word.* &= ~(@as(u64, 1) << bit);
                }
            }
        }

        inline fn set(out: []u64, doc: u32) void {
            out[doc / 64] |= @as(u64, 1) << @intCast(doc % 64);
        }

        fn ones(self: *const Sets, out: []u64) void {
            @memset(out, std.math.maxInt(u64));
            self.trim(out);
        }

        fn flip(self: *const Sets, out: []u64) void {
            for (out) |*word| word.* = ~word.*;
            self.trim(out);
        }

        fn trim(self: *const Sets, out: []u64) void {
            if (self.docs % 64 != 0) out[out.len - 1] &= (@as(u64, 1) << @intCast(self.docs % 64)) - 1;
        }
    };

    fn bitsOpaque(context: *const anyopaque, arena: Allocator, doc_count: u32, stop: ?*segment.Stop) Allocator.Error!?[]const u64 {
        const self: *const Filter = @ptrCast(@alignCast(context));
        const made = (try self.bits(arena, doc_count, stop)) orelse return null;
        return made.bits;
    }

    /// For `SearchOptions.allow`. The filter must outlive the search.
    pub fn allow(self: *const Filter) segment.Allow {
        return .{
            .context = self,
            .passes = passesOpaque,
            .required = self.required,
            .required_exact = self.required_exact,
            .excluded = self.excluded,
            .fast_filter = self.fast_filter,
            .whole = .{ .context = self, .bits = bitsOpaque },
        };
    }

    fn passesOpaque(context: *const anyopaque, doc: u32) bool {
        const self: *const Filter = @ptrCast(@alignCast(context));
        return self.passes(doc);
    }
};

fn clampGeoI32(scaled: f64, lo: i32, hi: i32) i32 {
    if (std.math.isNan(scaled) or scaled <= @as(f64, @floatFromInt(lo))) return lo;
    if (scaled >= @as(f64, @floatFromInt(hi))) return hi;
    return @intFromFloat(scaled);
}

/// The same longitude between -180 and 180.
pub fn turned(longitude: f64) f64 {
    if (@abs(longitude) <= 180) return longitude;
    return @mod(longitude + 180, 360) - 180;
}

/// Ray-casting point-in-polygon test in `(lat, lng)` degrees (including boundary tolerance).
fn pointInPolygon(point: [2]f64, vertices: []const [2]f64) bool {
    const py = point[0];
    const px = point[1];
    var inside = false;
    var j = vertices.len - 1;
    for (vertices, 0..) |vi, i| {
        const vj = vertices[j];
        const yi = vi[0];
        const xi = vi[1];
        const yj = vj[0];
        const xj = vj[1];
        const intersects = ((yi > py) != (yj > py)) and
            (px < (xj - xi) * (py - yi) / (yj - yi) + xi);
        if (intersects) inside = !inside;
        j = i;
    }
    return inside;
}

/// Whether a value from `bounds[0]` to `bounds[1]` can pass the comparison.
fn reaches(comptime T: type, bounds: [2]T, op: Op, wanted: T) bool {
    return switch (op) {
        .eq => bounds[0] <= wanted and wanted <= bounds[1],
        .ne => true,
        .lt => bounds[0] < wanted,
        .le => bounds[0] <= wanted,
        .gt => bounds[1] > wanted,
        .ge => bounds[1] >= wanted,
    };
}

fn holds(comptime T: type, have: T, op: Op, wanted: T) bool {
    return switch (op) {
        .eq => have == wanted,
        .ne => have != wanted,
        .lt => have < wanted,
        .le => have <= wanted,
        .gt => have > wanted,
        .ge => have >= wanted,
    };
}

/// Whether a point is in the box from one corner to the other: see the top of this file.
pub fn inBox(point: [2]f64, from: [2]f64, to: [2]f64) bool {
    if (point[0] < @min(from[0], to[0]) or point[0] > @max(from[0], to[0])) return false;
    if (from[1] <= to[1]) return point[1] >= from[1] and point[1] <= to[1];
    return point[1] >= from[1] or point[1] <= to[1];
}

test "a searched field is asked for a whole value" {
    const allocator = std.testing.allocator;
    var builder = try segment.Builder.init(allocator, &.{ "name", "also" }, .{});
    defer builder.deinit();
    _ = try builder.add("0", &.{ "Old Main Street", "" });
    _ = try builder.add("1", &.{ "Main Street", "Main" });
    _ = try builder.add("2", &.{ "Street Main", "" });
    // The words end one value and start the next.
    _ = try builder.add("3", &.{ "North Main\nStreet South", "" });
    _ = try builder.add("4", &.{ "Harbour\nMAIN street\nQuay", "" });
    _ = try builder.add("5", &.{ "Main Street Main Street", "" });
    _ = try builder.add("6", &.{ "Main\nStreet", "Main Street" });
    _ = try builder.add("7", &.{ "The Main\nMain Street West\nMáin Street", "" });
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try segment.Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, want: []const u32 }{
        .{ .text = "name IS \"main street\"", .want = &.{ 1, 4, 7 } },
        .{ .text = "name is 'Main Street'", .want = &.{ 1, 4, 7 } },
        .{ .text = "name IS main", .want = &.{6} },
        .{ .text = "name IS street", .want = &.{6} },
        .{ .text = "name IS \"street main\"", .want = &.{2} },
        .{ .text = "name IS \"main street main street\"", .want = &.{5} },
        .{ .text = "name IS \"old main street\"", .want = &.{0} },
        .{ .text = "name IS \"main street west\"", .want = &.{7} },
        .{ .text = "name IS quay", .want = &.{4} },
        .{ .text = "name IS \"north main street south\"", .want = &.{} },
        .{ .text = "name IS nothing", .want = &.{} },
        .{ .text = "name IS \"\"", .want = &.{} },
        .{ .text = "also IS \"main street\"", .want = &.{6} },
        .{ .text = "NOT name IS \"main street\"", .want = &.{ 0, 2, 3, 5, 6 } },
        .{ .text = "name IS main OR also IS main", .want = &.{ 1, 6 } },
    };
    for (cases) |case| {
        const made = try Filter.init(arena, try parse(arena, case.text, null), &index);
        var got: std.ArrayList(u32) = .empty;
        for (0..index.doc_count) |doc| if (made.passes(@intCast(doc))) try got.append(arena, @intCast(doc));
        std.testing.expectEqualSlices(u32, case.want, got.items) catch |err| {
            std.debug.print("filter: {s}\n", .{case.text});
            return err;
        };
    }
    try std.testing.expectError(error.UnknownColumn, Filter.init(arena, try parse(arena, "nowhere IS x", null), &index));
}

test "a searched field is asked for words, wherever they are in it" {
    const allocator = std.testing.allocator;
    var builder = try segment.Builder.init(allocator, &.{ "name", "town" }, .{});
    defer builder.deinit();
    _ = try builder.add("0", &.{ "Unter den Linden", "Berlin" });
    _ = try builder.add("1", &.{ "Lindenstraße", "Linden" });
    _ = try builder.add("2", &.{ "Den Haag Weg", "Unter" });
    _ = try builder.add("3", &.{ "linden den", "" });
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try segment.Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { text: []const u8, docs: []const u32 }{
        .{ .text = "name HAS linden", .docs = &.{ 0, 3 } },
        .{ .text = "name has \"den LINDEN\"", .docs = &.{ 0, 3 } },
        .{ .text = "name HAS 'unter den'", .docs = &.{0} },
        .{ .text = "town HAS linden", .docs = &.{1} },
        // Not the start of a word, and not a word with a typo.
        .{ .text = "name HAS lind", .docs = &.{} },
        .{ .text = "name HAS lindem", .docs = &.{} },
        .{ .text = "name HAS \"\"", .docs = &.{} },
        .{ .text = "NOT name HAS den", .docs = &.{1} },
        .{ .text = "name HAS weg OR town HAS berlin", .docs = &.{ 0, 2 } },
    };
    for (cases) |case| {
        const made = try Filter.init(a, try parse(a, case.text, null), &index);
        var got: std.ArrayList(u32) = .empty;
        for (0..index.doc_count) |doc| {
            if (made.passes(@intCast(doc))) try got.append(a, @intCast(doc));
        }
        std.testing.expectEqualSlices(u32, case.docs, got.items) catch |err| {
            std.debug.print("filter: {s}\n", .{case.text});
            return err;
        };
    }
    try std.testing.expectError(error.UnknownColumn, Filter.init(a, try parse(a, "nowhere HAS x", null), &index));
}

const TestIndex = struct {
    bytes: []u8,
    index: segment.Segment,

    const specs = [_]columns.Spec{
        .{ .name = "country", .kind = .keyword },
        .{ .name = "rank", .kind = .int },
        .{ .name = "area", .kind = .float },
        .{ .name = "tags", .kind = .keyword },
        .{ .name = "at", .kind = .geo },
    };

    fn init() !TestIndex {
        const allocator = std.testing.allocator;
        var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
        defer builder.deinit();
        try builder.setColumns(&specs);
        // 0: Copenhagen, 1: Aarhus, 2: Oslo, 3: nothing at all, 4: Suva (east of the date line's west).
        _ = try builder.addWith("0", &.{"a"}, &.{ .{ .keyword = "dk" }, .{ .int = 1 }, .{ .float = 86.4 }, .{ .keywords = &.{ "capital", "port" } }, .{ .geo = .{ 55.6761, 12.5683 } } });
        _ = try builder.addWith("1", &.{"b"}, &.{ .{ .keyword = "dk" }, .{ .int = 2 }, .{ .float = 91 }, .{ .keyword = "port" }, .{ .geo = .{ 56.1629, 10.2039 } } });
        _ = try builder.addWith("2", &.{"c"}, &.{ .{ .keyword = "no" }, .{ .int = -3 }, .none, .{ .keyword = "capital" }, .{ .geo = .{ 59.9139, 10.7522 } } });
        _ = try builder.add("3", &.{"d"});
        _ = try builder.addWith("4", &.{"e"}, &.{ .{ .keyword = "fj" }, .{ .int = 0 }, .{ .float = -2.5 }, .none, .{ .geo = .{ -18.1248, 178.4501 } } });
        const bytes = try builder.finish();
        errdefer allocator.free(bytes);
        return .{ .bytes = bytes, .index = try segment.Segment.init(allocator, bytes) };
    }

    fn deinit(self: *TestIndex) void {
        self.index.deinit(std.testing.allocator);
        std.testing.allocator.free(self.bytes);
    }

    fn expect(self: *const TestIndex, text: []const u8, wanted: []const u32) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const expr = try parse(arena.allocator(), text, null);
        const made = try Filter.init(arena.allocator(), expr, &self.index);
        var got: std.ArrayList(u32) = .empty;
        for (0..self.index.doc_count) |doc| {
            if (made.passes(@intCast(doc))) try got.append(arena.allocator(), @intCast(doc));
        }
        std.testing.expectEqualSlices(u32, wanted, got.items) catch |err| {
            std.debug.print("filter: {s}\n", .{text});
            return err;
        };
    }

    fn expectError(self: *const TestIndex, wanted: anyerror, text: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const expr = parse(arena.allocator(), text, null) catch |err| return std.testing.expectEqual(wanted, err);
        try std.testing.expectError(wanted, Filter.init(arena.allocator(), expr, &self.index));
    }
};

test "comparisons on each kind of column" {
    var index = try TestIndex.init();
    defer index.deinit();
    try index.expect("", &.{ 0, 1, 2, 3, 4 });
    try index.expect("country = dk", &.{ 0, 1 });
    try index.expect("country != dk", &.{ 2, 3, 4 });
    try index.expect("country > dk", &.{ 2, 4 });
    try index.expect("country >= e", &.{ 2, 4 });
    try index.expect("country < fj", &.{ 0, 1 });
    try index.expect("country <= fj", &.{ 0, 1, 4 });
    try index.expect("country = se", &.{});
    try index.expect("rank = 2", &.{1});
    try index.expect("rank < 1", &.{ 2, 4 });
    try index.expect("rank >= 0.5", &.{ 0, 1 });
    try index.expect("rank = true", &.{0});
    try index.expect("rank != -3", &.{ 0, 1, 3, 4 });
    try index.expect("area > 86.4", &.{1});
    try index.expect("area <= 91", &.{ 0, 1, 4 });
    try index.expect("area EXISTS", &.{ 0, 1, 4 });
    try index.expect("NOT area exists", &.{ 2, 3 });
    try index.expect("tags = port", &.{ 0, 1 });
    try index.expect("tags = 'capital'", &.{ 0, 2 });
    try index.expect("tags != port", &.{ 2, 3, 4 });
    try index.expect("tags in [port, capital]", &.{ 0, 1, 2 });
    try index.expect("tags IN []", &.{});
    try index.expect("at exists", &.{ 0, 1, 2, 4 });
}

test "and, or, not and brackets" {
    var index = try TestIndex.init();
    defer index.deinit();
    try index.expect("country = dk AND rank = 2", &.{1});
    try index.expect("country = no OR country = dk AND rank = 2", &.{ 1, 2 });
    try index.expect("(country = no OR country = dk) AND rank = 2", &.{1});
    try index.expect("not (country = dk or country = no)", &.{ 3, 4 });
    try index.expect("NOT country = dk AND rank EXISTS", &.{ 2, 4 });
    try index.expect("NOT NOT country = dk", &.{ 0, 1 });
}

test "points in a circle and in a box" {
    var index = try TestIndex.init();
    defer index.deinit();
    // Aarhus is about 157 km from Copenhagen.
    try index.expect("geo_radius(at, 55.6761, 12.5683, 1000)", &.{0});
    try index.expect("geo_radius(at, 55.6761, 12.5683, 160000)", &.{ 0, 1 });
    try index.expect("geo_box(at, 54, 8, 58, 13)", &.{ 0, 1 });
    try index.expect("geo_box(at, 58, 13, 54, 8)", &.{});
    // From 170 east, across the date line, to 170 west.
    try index.expect("geo_box(at, -30, 170, 0, -170)", &.{4});
    try index.expect("NOT geo_radius(at, 0, 0, 1)", &.{ 0, 1, 2, 3, 4 });
}

test "what is not a filter" {
    var index = try TestIndex.init();
    defer index.deinit();
    try index.expectError(error.InvalidFilter, "country");
    try index.expectError(error.InvalidFilter, "country = ");
    try index.expectError(error.InvalidFilter, "country = dk AND");
    try index.expectError(error.InvalidFilter, "(country = dk");
    try index.expectError(error.InvalidFilter, "country = dk)");
    try index.expectError(error.InvalidFilter, "country = 'dk");
    try index.expectError(error.InvalidFilter, "country ! dk");
    try index.expectError(error.InvalidFilter, "country IN [dk no]");
    try index.expectError(error.InvalidFilter, "geo_radius(at, 1, 2)");
    try index.expectError(error.InvalidFilter, "nearby(at, 1, 2, 3)");
    try index.expectError(error.UnknownColumn, "nowhere = 1");
    try index.expectError(error.WrongType, "rank = high");
    try index.expectError(error.WrongType, "rank = '1'");
    try index.expectError(error.WrongType, "at = 1");
    try index.expectError(error.WrongType, "geo_radius(rank, 1, 2, 3)");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: usize = 0;
    try std.testing.expectError(error.InvalidFilter, parse(arena.allocator(), "rank = 1 rank = 2", &at));
    try std.testing.expectEqual(@as(usize, 9), at);
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendNTimes(arena.allocator(), '(', 200);
    try deep.appendSlice(arena.allocator(), "rank = 1");
    try deep.appendNTimes(arena.allocator(), ')', 200);
    try std.testing.expectError(error.TooComplex, parse(arena.allocator(), deep.items, null));
}

test "keyword tests give the lists a search can start from" {
    var index = try TestIndex.init();
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const groups = struct {
        fn of(allocator: Allocator, text: []const u8, in: *const segment.Segment) ![]const []const []const u8 {
            return (try Filter.init(allocator, try parse(allocator, text, null), in)).required;
        }
    }.of;

    const one = try groups(a, "country = dk", &index.index);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqual(@as(usize, 1), one[0].len);
    // A value no document has: one group with no lists, which says nothing passes.
    const nothing = try groups(a, "country = se", &index.index);
    try std.testing.expectEqual(@as(usize, 1), nothing.len);
    try std.testing.expectEqual(@as(usize, 0), nothing[0].len);
    const either = try groups(a, "country IN [dk, no] AND tags = port AND rank > 0", &index.index);
    try std.testing.expectEqual(@as(usize, 3), either.len);
    try std.testing.expectEqual(@as(usize, 2), either[0].len);
    // A number is in a bucket, and a point too.
    try std.testing.expectEqual(@as(usize, 1), (try groups(a, "rank = 2", &index.index)).len);
    try std.testing.expectEqual(@as(usize, 1), (try groups(a, "country = dk OR rank = 2", &index.index)).len);
    try std.testing.expectEqual(@as(usize, 1), (try groups(a, "geo_radius(at, 55.6, 12.5, 1000)", &index.index)).len);
    const beyond = try groups(a, "rank > 1000000", &index.index);
    try std.testing.expectEqual(@as(usize, 1), beyond.len);
    try std.testing.expectEqual(@as(usize, 0), beyond[0].len);
    // Nothing is known from this: a document that passes need not be on any list.
    try std.testing.expectEqual(@as(usize, 0), (try groups(a, "country != dk", &index.index)).len);
}

test "a filter narrows a search" {
    var index = try TestIndex.init();
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const made = try Filter.init(arena.allocator(), try parse(arena.allocator(), "country = dk", null), &index.index);
    const all = try index.index.search(arena.allocator(), "b", .{});
    try std.testing.expectEqualSlices(u32, &.{1}, all.docs);
    const none = try index.index.search(arena.allocator(), "c", .{ .allow = made.allow() });
    try std.testing.expectEqual(@as(usize, 0), none.docs.len);
    const one = try index.index.search(arena.allocator(), "a", .{ .allow = made.allow() });
    try std.testing.expectEqualSlices(u32, &.{0}, one.docs);
}

test "wave 8.1: STARTS WITH, CONTAINS, and geo_polygon filters" {
    var index = try TestIndex.init();
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // TestIndex tags: doc 0 has ["capital","port"], doc 1 has ["port"], doc 2 has ["capital"]
    const sw = try Filter.init(a, try parse(a, "tags STARTS WITH cap", null), &index.index);
    try std.testing.expect(sw.passes(0));
    try std.testing.expect(!sw.passes(1));
    try std.testing.expect(sw.passes(2));

    const ct = try Filter.init(a, try parse(a, "tags CONTAINS ort", null), &index.index);
    try std.testing.expect(ct.passes(0));
    try std.testing.expect(ct.passes(1));
    try std.testing.expect(!ct.passes(2));

    // TestIndex geo `at`: doc 0 = (55.6761, 12.5683) Copenhagen, doc 1 = (59.9139, 10.7522) Oslo.
    const poly = try Filter.init(a, try parse(a, "geo_polygon(at, 55.0, 11.5, 55.0, 13.5, 56.5, 13.5, 56.5, 11.5)", null), &index.index);
    try std.testing.expect(poly.passes(0));
    try std.testing.expect(!poly.passes(1));
    try std.testing.expect(!poly.passes(2));
}

test "a filter that lists can say whole is said with lists, NOT and all" {
    var index = try TestIndex.init();
    defer index.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { text: []const u8, groups: usize = 0, excluded: usize = 0, exact: bool = true };
    for ([_]Case{
        .{ .text = "country = dk", .groups = 1 },
        .{ .text = "country != dk", .excluded = 1 },
        .{ .text = "tags = port AND NOT country = dk", .groups = 1, .excluded = 1 },
        .{ .text = "tags = port AND country != dk AND NOT tags = capital", .groups = 1, .excluded = 2 },
        .{ .text = "NOT (country = dk OR country = no)", .excluded = 2 },
        .{ .text = "NOT (country = dk OR NOT tags = port)", .groups = 1, .excluded = 1 },
        .{ .text = "NOT NOT tags = port", .groups = 1 },
        // A value no document has leaves nothing out, or everything.
        .{ .text = "country != se" },
        .{ .text = "country = se AND tags != port", .groups = 1, .excluded = 1 },
        // A bucket of numbers holds others too, and so does what is not in both of two lists.
        .{ .text = "rank > 0 AND country != dk", .groups = 1, .exact = false },
        .{ .text = "NOT (country = dk AND tags = port)", .exact = false },
        .{ .text = "country = dk OR country != no", .exact = false },
    }) |case| {
        errdefer std.debug.print("filter: {s}\n", .{case.text});
        const made = try Filter.init(a, try parse(a, case.text, null), &index.index);
        try std.testing.expectEqual(case.exact, made.required_exact);
        try std.testing.expectEqual(case.excluded, made.excluded.len);
        if (!case.exact) continue;
        try std.testing.expectEqual(case.groups, made.required.len);
        for (0..index.index.doc_count) |at| {
            const doc: u32 = @intCast(at);
            var in = true;
            for (made.required) |group| in = in and inOne(group, doc);
            try std.testing.expectEqual(made.passes(doc), in and !inOne(made.excluded, doc));
        }
    }
}

fn inOne(lists: []const []const u8, doc: u32) bool {
    for (lists) |list| {
        var it = postings.Iterator.init(list);
        if (it.advance(doc) == doc) return true;
    }
    return false;
}

test "the documents that pass, all at once, are those that pass one by one" {
    const allocator = std.testing.allocator;
    var random_source = std.Random.DefaultPrng.init(7);
    const random = random_source.random();
    var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
    defer builder.deinit();
    // `full` and `flat` are in every document, the others are missing here and there.
    try builder.setColumns(&(TestIndex.specs ++ [_]columns.Spec{ .{ .name = "full", .kind = .int }, .{ .name = "flat", .kind = .float } }));
    const count = 3001;
    for (0..count) |_| {
        const lost = random.int(u8);
        _ = try builder.addWith("", &.{"a"}, &.{
            if (lost & 1 != 0) .none else .{ .keyword = ([_][]const u8{ "dk", "no", "se", "fj" })[random.uintLessThan(usize, 4)] },
            if (lost & 6 == 0) .none else .{ .int = @as(i64, random.uintLessThan(u16, 50)) - 20 },
            if (lost & 24 == 0) .none else .{ .float = if (lost & 24 == 8 and random.boolean()) std.math.nan(f64) else random.float(f64) * 10 },
            if (lost & 32 != 0) .none else .{ .keywords = &.{ "port", if (random.boolean()) "capital" else "spa" } },
            if (lost & 192 == 0) .none else .{ .geo = .{ random.float(f64) * 180 - 90, random.float(f64) * 360 - 180 } },
            .{ .int = random.uintLessThan(u16, 1000) },
            .{ .float = random.float(f64) * 10 },
        });
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try segment.Segment.init(allocator, bytes);
    defer index.deinit(allocator);

    const plain = [_][]const u8{
        "rank != 3",              "rank = 3",           "rank > -5",                       "rank <= 100",                     "rank > 100",                       "rank IN [1, 2, 40]",
        "rank >= 0 AND rank < 9", "full != 7",          "full > 100",                      "full <= 20",                      "full >= 0",                        "full != 5000",
        "area != 5",              "area > 2.5",         "area <= 9",                       "area EXISTS",                     "flat > 1",                         "flat <= 8.5",
        "flat != 1",              "rank EXISTS",        "full EXISTS",                     "at EXISTS",                       "country EXISTS",                   "country = dk",
        "country != dk",          "country > dk",       "tags IN [port, spa]",             "tags != spa",                     "country STARTS WITH d",            "tags CONTAINS a",
        "country = nowhere",      "country != nowhere", "geo_radius(at, 50, 10, 3000000)", "geo_radius(at, 89, 10, 5000000)", "geo_radius(at, 0, 179, 9000000)",  "geo_radius(at, 10, 10, 15000000)",
        "rank = 1.5",             "rank != 1.5",        "geo_box(at, -40, -100, 60, 120)", "geo_box(at, -40, 100, 60, -120)", "geo_radius(at, 10, 10, 19000000)", "geo_polygon(at, 0, 0, 60, 0, 60, 90, 0, 90)",
        "name HAS a",             "name IS b",          "",
    };
    for (0..600) |round| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var text: std.ArrayList(u8) = .empty;
        if (round < plain.len) {
            try text.appendSlice(arena.allocator(), plain[round]);
        } else {
            // A few of them, put together at random. The last one says nothing by itself.
            for (0..2 + random.uintLessThan(usize, 3)) |part| {
                if (part > 0) try text.appendSlice(arena.allocator(), if (random.boolean()) " AND " else " OR ");
                const one = plain[random.uintLessThan(usize, plain.len - 1)];
                const other = plain[random.uintLessThan(usize, plain.len - 1)];
                try text.print(arena.allocator(), "{s}({s} {s} {s})", .{ if (random.boolean()) "NOT " else "", one, if (random.boolean()) "AND" else "OR", other });
            }
        }
        const made = try Filter.init(arena.allocator(), try parse(arena.allocator(), text.items, null), &index);
        const passing = (try made.bits(arena.allocator(), index.doc_count, null)) orelse continue;
        try std.testing.expect(passing.whole);
        try std.testing.expectEqual(@as(usize, (count + 63) / 64), passing.bits.len);
        for (0..passing.bits.len * 64) |doc| {
            const wanted = doc < count and made.passes(@intCast(doc));
            if (wanted == (passing.bits[doc / 64] >> @intCast(doc % 64) & 1 != 0)) continue;
            std.debug.print("document {d}, filter: {s}\n", .{ doc, text.items });
            return error.TestUnexpectedResult;
        }
    }
}
