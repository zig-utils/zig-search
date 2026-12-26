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
const postings = @import("postings.zig");
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Segment = segment.Segment;
const Score = segment.Score;

pub const SortBy = union(enum) {
    /// Best match first.
    relevance,
    /// Best match first, by only so many of the rules: the rest of them count where
    /// `relevance` comes after.
    relevance_by: u8,
    column: struct { name: []const u8, descending: bool = false },
    /// How far the document's point in a geo column is from a point, nearest first.
    distance: Distance,
    /// In no order, and in the same one for the same seed for as long as nothing is written
    /// and no segments are merged.
    random: Random,
    /// By the number of the first of these filters that a document passes, or 0.
    cases: Cases,

    pub const Distance = struct {
        column: []const u8,
        from: [2]f64,
        descending: bool = false,
        /// Nearer than this many metres is as near as can be: the next sort decides.
        within: f64 = 0,
        /// Distances are rounded up to a multiple of this many metres, and those that are
        /// then the same are left to the next sort.
        step: f64 = 0,

        /// Whether the order is another than by how far each document is.
        pub fn coarse(self: Distance) bool {
            return self.within > 0 or self.step > 0;
        }

        pub fn key(self: Distance, metres: f64) u64 {
            const raw = columns.floatKey(self.counted(metres));
            return if (self.descending) columns.invertSortKey(.float, raw) else raw;
        }

        pub fn counted(self: Distance, metres: f64) f64 {
            const far = if (metres < self.within) 0 else metres;
            return if (self.step > 0) @ceil(far / self.step) * self.step else far;
        }
    };

    pub const Random = struct {
        seed: u64,
        descending: bool = false,
        /// What tells one segment's documents from another's. See `prepared`.
        salt: u64 = 0,

        pub fn key(self: Random, doc: u32) u64 {
            const up = std.hash.int(self.seed ^ std.hash.int(self.salt +% doc));
            return if (self.descending) ~up else up;
        }
    };

    pub const Cases = struct {
        list: []const Case,
        descending: bool = false,
        /// The filters, made ready for one segment. See `prepared`.
        ready: []const ?segment.Allow = &.{},

        pub fn of(self: Cases, doc: u32) i64 {
            for (self.list, self.ready) |case, allow| {
                if (if (allow) |it| it.passes(it.context, doc) else true) return case.number;
            }
            return 0;
        }

        pub fn key(self: Cases, doc: u32) u64 {
            const up = @as(u64, @bitCast(self.of(doc))) ^ (1 << 63);
            return if (self.descending) ~up else up;
        }
    };

    pub const Case = struct { when: filter_mod.Expr, number: i64 };

    /// Documents with no value in the column before all others: goes before a sort by it.
    pub fn missingFirst(arena: Allocator, column: []const u8) Allocator.Error!SortBy {
        const nodes = try arena.dupe(filter_mod.Node, &.{.{ .exists = column }});
        const list = try arena.dupe(Case, &.{.{ .when = .{ .nodes = nodes, .root = 0 }, .number = 1 }});
        return .{ .cases = .{ .list = list } };
    }

    /// The same sorts, with what in them is of one segment made ready for `index`.
    pub fn prepared(arena: Allocator, sorts: []const SortBy, index: *const Segment, most_lists: usize) (Error || Allocator.Error)![]const SortBy {
        for (sorts) |by| {
            if (by == .cases or by == .random) break;
        } else return sorts;
        const own = try arena.dupe(SortBy, sorts);
        for (own) |*by| if (by.* == .random) {
            const end = index.data[index.data.len -| 256..];
            by.random.salt = std.hash.Wyhash.hash(index.data.len, end);
        } else if (by.* == .cases) {
            const ready = try arena.alloc(?segment.Allow, by.cases.list.len);
            for (ready, by.cases.list) |*slot, case| {
                const made = try arena.create(filter_mod.Filter);
                made.* = try filter_mod.Filter.initWith(arena, case.when, index, most_lists);
                slot.* = made.allow();
            }
            by.cases.ready = ready;
        };
        return own;
    }
};

pub const FacetRequest = struct {
    column: []const u8,
    /// How many of the most common values to return.
    limit: usize = 10,
    /// Whether to sort facet values before slicing to `limit`. Multi-segment callers that
    /// merge every segment's facet values into a hash map set this to `false` to skip
    /// redundant per-segment O(N log N) sorting.
    sort_values: bool = true,
};

/// A time after which a search should stop looking further, asked of whoever keeps the clock.
pub const Deadline = struct {
    context: *const anyopaque,
    expired: *const fn (context: *const anyopaque) bool,

    pub fn passed(self: Deadline) bool {
        return self.expired(self.context);
    }
};

pub const Options = struct {
    /// Used by a search of a collection: once passed, what has been found is returned as it is
    /// and the result says so. It is asked between the steps of a search and, every few
    /// hundred documents, by the loops that read lists.
    deadline: ?Deadline = null,
    /// How the text is searched. Its `limit` and `allow` are not used: see `limit` and `filter`.
    search: segment.SearchOptions = .{},
    filter: ?filter_mod.Expr = null,
    sort: []const SortBy = &.{},
    facets: []const FacetRequest = &.{},
    group_by: ?[]const u8 = null,
    /// Optional multi-field grouping (overrides `group_by` when non-empty).
    group_by_fields: []const []const u8 = &.{},
    group_limit: usize = 1,
    /// When true, documents missing all `group_by` columns share one group instead of one each.
    group_missing_values: bool = false,
    offset: usize = 0,
    limit: usize = 10,
    /// Count every match even when the page could be had for less.
    count: bool = false,
    /// With `count`, a caller that tells of no more than this many matches says so here: past
    /// it they may be left uncounted, and `found_exact` is then false.
    count_up_to: usize = std.math.maxInt(usize),
    /// At most how many posting lists a filter reads for one of its tests: more values or
    /// buckets than this, and that test is asked document by document.
    filter_lists: usize = filter_mod.Filter.most_lists,
    /// Documents to leave out as if they were not in the index: deleted ones.
    deleted: ?Deleted = null,
    /// Documents by id that are not there for this query. Read by a collection, which knows
    /// ids; one segment does not.
    without: []const []const u8 = &.{},
    /// When set, only these documents by id are there for this query. Read by a collection.
    only: ?[]const []const u8 = null,
    /// With text and an order by a number or by distance, the column's buckets are read in
    /// that order and each document is asked whether it matches the text, which finds the
    /// first few without reading every match. It is given up after this many documents, and
    /// a sixteenth as many again for each one wanted. 0 is: never try.
    read_ahead: usize = 4096,
    /// Alternative query strings (e.g., multi-word synonym expansions) whose matches are
    /// unioned with the primary query per segment, keeping each document's best score so
    /// counts, facets, sorting, and grouping are exact across all variants.
    alternatives: []const []const u8 = &.{},
    /// Optional cross-segment sort-key upper bound (`floatKey(a)` or numeric sortKey) shared
    /// across segments in `runAll()` so later segments immediately prune worse buckets/docs.
    cutoff_key: ?*u64 = null,
    /// When true, break equal-score / equal-sort-key ties by newest document first (matching
    /// Typesense's default order when no `sort_by` is requested) instead of oldest first.
    newest_first: bool = false,
    /// Internal per-alternative execution plan computed globally by multi-segment collections
    /// (`index 0` = primary query, `index 1..` = `alternatives[i - 1]`).
    alternative_plans: []const AlternativePlan = &.{},
};

pub const AlternativePlan = struct {
    way: segment.Way = .every_way,
    promote_infix: bool = false,
};

/// A set of documents by number: document `doc` is bit `(doc + offset) % 64` of word
/// `(doc + offset) / 64`. Documents past the end are not in it.
pub const Deleted = struct {
    bits: []const u64,
    /// How many of the segment's documents are in it.
    count: u32,
    /// Where the segment's first document is in `bits`.
    offset: u32 = 0,

    pub fn has(self: Deleted, doc: u32) bool {
        const at = doc + self.offset;
        const word = at / 64;
        return word < self.bits.len and self.bits[word] >> @intCast(at % 64) & 1 != 0;
    }
};

/// A filter, if there is one, and the deleted documents, as one thing to ask.
const Live = struct {
    deleted: Deleted,
    filter: ?segment.Allow,

    fn passes(context: *const anyopaque, doc: u32) bool {
        const self: *const Live = @ptrCast(@alignCast(context));
        if (self.deleted.has(doc)) return false;
        return if (self.filter) |it| it.passes(it.context, doc) else true;
    }
};

pub fn groupFields(options: Options, single: *[1][]const u8) []const []const u8 {
    if (options.group_by_fields.len > 0) return options.group_by_fields;
    if (options.group_by) |name| {
        single[0] = name;
        return single[0..1];
    }
    return &.{};
}

pub fn hasGroup(options: Options) bool {
    return options.group_by != null or options.group_by_fields.len > 0;
}

pub const Group = struct {
    /// The group's documents are `docs[first..][0..len]`.
    first: usize,
    len: usize,
    /// Total matching documents in this group (may exceed `len` when capped by `group_limit`).
    total: usize = 0,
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

pub const Error = filter_mod.Error || error{ InvalidRules, InvalidSort, TooManyFields };

/// The sorts with every place they measure from as it is on the globe. One that is on none,
/// such as a latitude of 95 or no number, is refused: what reads a column counts on it.
pub fn placed(arena: Allocator, sorts: []const SortBy) (Error || Allocator.Error)![]const SortBy {
    for (sorts, 0..) |by, at| {
        if (by != .distance) continue;
        const own = try arena.dupe(SortBy, sorts);
        for (own[at..]) |*one| if (one.* == .distance) {
            const from = &one.distance.from;
            if (!std.math.isFinite(from[0]) or !std.math.isFinite(from[1]) or @abs(from[0]) > 90) return error.InvalidSort;
            from[1] = filter_mod.turned(from[1]);
        };
        return own;
    }
    return sorts;
}

/// An order among documents that match equally well, for the search to break ties by.
const Rest = struct {
    sort: []const SortBy,
    columns: []const ?*const columns.Column,
    rules: [5]segment.Rule,
    newest_first: bool = false,

    fn compare(context: *const anyopaque, a: u32, b: u32) std.math.Order {
        const self: *const @This() = @ptrCast(@alignCast(context));
        const unscored = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
        for (self.sort, self.columns) |by, column| {
            const x = sortKey(by, column, a, unscored, self.rules);
            const y = sortKey(by, column, b, unscored, self.rules);
            if (x != y) return std.math.order(x, y);
        }
        return .eq;
    }
    fn before(context: *const anyopaque, a: u32, b: u32) bool {
        const self: *const @This() = @ptrCast(@alignCast(context));
        return switch (compare(context, a, b)) {
            .lt => true,
            .gt => false,
            .eq => if (self.newest_first) a > b else a < b,
        };
    }
    fn keyOne(context: *const anyopaque, doc: u32) u128 {
        const self: *const @This() = @ptrCast(@alignCast(context));
        const unscored = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
        return sortKey(self.sort[0], self.columns[0], doc, unscored, self.rules);
    }

    fn tie(self: *const Rest) segment.Tie {
        const one = self.sort.len == 1;
        return .{
            .context = self,
            .before = before,
            .order = compare,
            .key = if (one) keyOne else null,
            .column = if (one and self.sort[0] == .column) self.columns[0] else null,
            .descending = if (one and self.sort[0] == .column) self.sort[0].column.descending else false,
        };
    }
};

pub fn run(arena: Allocator, index: *const Segment, raw_text: []const u8, raw_options: Options) !Result {
    var text = raw_text;
    var options = raw_options;
    options.sort = try SortBy.prepared(arena, try placed(arena, options.sort), index, options.filter_lists);
    if (options.search.parse_syntax and options.search.parse_phrases and options.alternatives.len == 0) {
        if (std.mem.indexOf(u8, text, " OR ") != null or std.mem.indexOf(u8, text, "\tOR ") != null) {
            const clauses = try segment.splitOrClauses(arena, text);
            if (clauses.len > 1) {
                text = clauses[0];
                options.alternatives = clauses[1..];
            }
        }
    }
    var compiled: ?filter_mod.Filter = null;
    if (options.filter) |expr| {
        // A filter that passes everything is no filter.
        if (expr.nodes[expr.root] != .all) compiled = try filter_mod.Filter.initWith(arena, expr, index, options.filter_lists);
    }

    // Checked before any work, so that a query that cannot be answered always says so.
    const sort_columns = try arena.alloc(?*const columns.Column, options.sort.len);
    for (options.sort, sort_columns) |by, *slot| {
        slot.* = switch (by) {
            .relevance, .relevance_by, .cases, .random => null,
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
    var single_group: [1][]const u8 = undefined;
    const gfields = groupFields(options, &single_group);
    const group_columns = try arena.alloc(*const columns.Column, gfields.len);
    for (gfields, group_columns) |name, *slot| {
        slot.* = index.column(name) orelse return error.UnknownColumn;
        if (slot.*.kind == .geo) return error.WrongType;
    }
    const has_group = group_columns.len > 0;

    const by_relevance = options.sort.len == 0 or (options.sort.len == 1 and options.sort[0] == .relevance);
    // By how well they match and then by something else: the search is told the rest of the
    // order, finds the best page by all of it, and the others are not read for it.
    var then_other = options.sort.len > 1 and options.sort[0] == .relevance and !has_group and options.alternatives.len == 0;
    for (options.sort[@min(1, options.sort.len)..]) |by| then_other = then_other and by != .relevance and by != .relevance_by;
    // By some of how well they match, then by something else, then by the rest of it.
    const sorts = options.sort;
    const in_groups = sorts.len > 2 and sorts[0] == .relevance_by and sorts[sorts.len - 1] == .relevance and !has_group and options.alternatives.len == 0 and !options.search.bm25 and
        for (sorts[1 .. sorts.len - 1]) |by| {
            if (by == .relevance or by == .relevance_by) break false;
        } else true;
    then_other = then_other or in_groups;
    // With no words every document matches equally and they are read in the order asked for.
    if (then_other) {
        var asked = analysis.Tokenizer.init(text, index.config);
        var asked_buf: [analysis.max_token_len]u8 = undefined;
        then_other = asked.next(&asked_buf) != null;
    }
    const everything = (!by_relevance and !then_other) or options.facets.len > 0 or has_group or options.count;
    const page_end = options.offset +| options.limit;

    var words = analysis.Tokenizer.init(text, index.config);
    var buf: [analysis.max_token_len]u8 = undefined;
    const has_words = words.next(&buf) != null;

    // Whether the order asked for looks at how well a document matches.
    var by_score = options.sort.len == 0;
    for (options.sort) |by| by_score = by_score or by == .relevance or by == .relevance_by;
    var allow: ?segment.Allow = if (compiled) |*made| made.allow() else null;
    var live: Live = undefined;
    if (options.deleted) |deleted| {
        if (deleted.count > 0) {
            live = .{ .deleted = deleted, .filter = allow };
            if (allow) |it| {
                allow = .{
                    .context = &live,
                    .passes = Live.passes,
                    .required = it.required,
                    .required_exact = it.required_exact,
                    .excluded = it.excluded,
                    .fast_filter = it.fast_filter,
                    .whole = it.whole,
                    .deleted_bits = deleted.bits,
                    .deleted_offset = deleted.offset,
                    .deleted_count = deleted.count,
                    .only_deleted = false,
                };
            } else {
                allow = .{
                    .context = &live,
                    .passes = Live.passes,
                    .deleted_bits = deleted.bits,
                    .deleted_offset = deleted.offset,
                    .deleted_count = deleted.count,
                    .only_deleted = true,
                };
            }
        }
    }

    var docs: []const u32 = &.{};
    // Null while the documents have no scores yet: the page gets them at the end.
    var scores: ?[]const Score = null;
    // Every match, when `docs` is only the best of them.
    var counted: ?[]const u32 = null;
    var exact = true;
    // How many match, when that is known without reading them all.
    var known: ?usize = null;
    var search = options.search;
    search.allow = allow;
    var rest: Rest = undefined;
    search.newest_first = options.newest_first;
    if (then_other) {
        const end = sorts.len - @intFromBool(in_groups);
        if (in_groups) search.first_rules = @intCast(sorts[0].relevance_by);
        rest = .{ .sort = sorts[1..end], .columns = sort_columns[1..end], .rules = options.search.rules, .newest_first = options.newest_first };
        search.tie = rest.tie();
    }
    const order_only = !by_relevance and options.facets.len == 0 and !has_group and !options.count and page_end > 0 and options.alternatives.len == 0;
    var read: ?InOrder = null;
    if (has_words and order_only and !by_score and options.read_ahead > 0) {
        if (try index.typed(arena, text, search)) |as_typed| {
            // Worth it when the words are common: with rare ones, reading every match is
            // little work and most buckets would be read for nothing.
            if (as_typed.fewest >= index.doc_count / 64) {
                read = try readInOrder(arena, index, options.sort[0], sort_columns[0], allow, page_end, &as_typed, options.read_ahead +| page_end *| (options.read_ahead / 16), search.stop, options.sort.len == 1, options.cutoff_key, options.newest_first);
            }
        }
    }
    var fused_facets: ?[]Facet = null;
    var fused_ordered = false;
    if (read) |in_order| {
        docs = in_order.docs;
        exact = in_order.all;
    } else if (has_words and options.alternatives.len > 0) {
        // Multi-word synonym / alternative-query union: run primary + each alternative
        // exhaustively on this segment and deduplicate by doc id keeping the best score,
        // so counts, facets, sorting, and group_by are 100% exact.
        var alt_search = search;
        alt_search.limit = std.math.maxInt(usize);
        alt_search.drop_words = false;
        alt_search.stage = null;
        alt_search.tie = null;
        alt_search.max_score_key = std.math.maxInt(u64);

        const rules = options.search.rules;
        var seen_map: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        var union_docs: std.ArrayList(u32) = .empty;
        var union_scores: std.ArrayList(Score) = .empty;
        var all_exhaustive = true;

        // Run primary text first, then each alternative.
        var pass: usize = 0;
        while (pass <= options.alternatives.len) : (pass += 1) {
            const qtext = if (pass == 0) text else options.alternatives[pass - 1];
            var pass_search = alt_search;
            var way_buf: [1]segment.Way = undefined;
            if (pass < options.alternative_plans.len) {
                const plan = options.alternative_plans[pass];
                if (plan.promote_infix) pass_search = try segment.promoteInfixFallback(arena, pass_search);
                way_buf[0] = plan.way;
                pass_search.stage = .{ .part = .all, .ways = &way_buf };
            }
            const res = try index.search(arena, qtext, pass_search);
            all_exhaustive = all_exhaustive and res.exhaustive;
            for (res.docs, res.scores) |doc, sc| {
                const gop = try seen_map.getOrPut(arena, doc);
                if (!gop.found_existing) {
                    gop.value_ptr.* = union_docs.items.len;
                    try union_docs.append(arena, doc);
                    try union_scores.append(arena, sc);
                } else {
                    const prev = union_scores.items[gop.value_ptr.*];
                    if (sc.keyBy(rules) < prev.keyBy(rules)) {
                        union_scores.items[gop.value_ptr.*] = sc;
                    }
                }
            }
            if (alt_search.stop) |stop| if (stop.hit) break;
        }

        if (union_docs.items.len == 0 and options.search.drop_words and options.search.stage == null) {
            search.limit = if (everything) std.math.maxInt(usize) else page_end;
            const res = try index.search(arena, text, search);
            docs = res.docs;
            scores = res.scores;
            exact = res.exhaustive;
        } else {
            if (by_relevance and union_docs.items.len > 1) {
                const Pair = struct {
                    doc: u32,
                    score: Score,
                    key: u64,
                    fn lt(newest: bool, a: @This(), b: @This()) bool {
                        if (a.key != b.key) return a.key < b.key;
                        return if (newest) a.doc > b.doc else a.doc < b.doc;
                    }
                };
                const pairs = try arena.alloc(Pair, union_docs.items.len);
                for (pairs, union_docs.items, union_scores.items) |*p, d, sc| {
                    p.* = .{ .doc = d, .score = sc, .key = sc.keyBy(rules) };
                }
                std.sort.pdq(Pair, pairs, options.newest_first, Pair.lt);
                for (pairs, union_docs.items, union_scores.items) |p, *d, *sc| {
                    d.* = p.doc;
                    sc.* = p.score;
                }
            }
            docs = union_docs.items;
            scores = union_scores.items;
            exact = all_exhaustive;
        }
    } else if (has_words) {
        search.limit = std.math.maxInt(usize);
        // When enough match as typed, which documents match is known without working out
        // how well each does.
        const page_by_search = (by_relevance or then_other) and !has_group;
        if (everything and page_by_search and options.facets.len == 0) {
            // Count-only fast path: zero doc-ID array allocation, O(1) on single unfiltered word,
            // L1 windowed bitset for multi-list/multi-word/filtered queries, and shared Memo.
            var memo = segment.Memo{};
            const total = try index.countMatchingUpTo(arena, text, search, &memo, options.count_up_to);
            const cut = if (search.stop) |stop| stop.hit else false;
            if (total) |matched_count| {
                search.limit = page_end;
                search.known_matches = matched_count;
                if (cut) {
                    var page_search = search;
                    page_search.stop = null;
                    const result = try index.searchWithMemo(arena, text, page_search, &memo);
                    docs = result.docs;
                    scores = result.scores;
                    known = @max(matched_count, result.docs.len);
                    exact = false;
                } else {
                    const result = try index.searchWithMemo(arena, text, search, &memo);
                    docs = result.docs;
                    scores = result.scores;
                    known = matched_count;
                    exact = matched_count < options.count_up_to;
                }
            } else if (search.stage != null and search.stage.?.part == .all and search.stage.?.ways[0] == .as_typed and
                !try index.onlySearched(arena, text, search))
            {
                docs = &.{};
                scores = &.{};
                exact = true;
            } else {
                search.limit = std.math.maxInt(usize);
                const result = try index.searchWithMemo(arena, text, search, &memo);
                docs = result.docs;
                scores = result.scores;
                exact = result.exhaustive;
            }
        } else if (everything and page_by_search and options.facets.len > 0 and canFuseDenseKeywordFacets(facet_columns)) {
            // Zero-allocation Count + Facet fusion: accumulates dense single-value keyword
            // facet counts straight from L1 bitset windows while sharing Memo with `searchWithMemo`.
            var memo = segment.Memo{};
            const facet_counts = try arena.alloc([]u32, facet_columns.len);
            for (facet_columns, facet_counts) |col, *slot| {
                slot.* = try arena.alloc(u32, col.count);
                @memset(slot.*, 0);
            }
            const DenseFacetVisitor = struct {
                pub const unordered = true;
                cols: []const *const columns.Column,
                counts: []const []u32,

                pub fn onBlock(v: *@This(), block: []const u32) !usize {
                    if (v.cols.len == 1 and v.cols[0].width == 1) {
                        const vals = v.cols[0].values;
                        const cnt = v.counts[0];
                        for (block) |d| {
                            const code = vals[d];
                            if (code != 0) cnt[code - 1] += 1;
                        }
                        return block.len;
                    }
                    if (v.cols.len == 1 and v.cols[0].width == 2) {
                        const vals = v.cols[0].values;
                        const cnt = v.counts[0];
                        for (block) |d| {
                            const code = std.mem.readInt(u16, vals[@as(usize, d) * 2 ..][0..2], .little);
                            if (code != 0) cnt[code - 1] += 1;
                        }
                        return block.len;
                    }
                    for (block) |d| {
                        for (v.cols, v.counts) |col, cnt| addDenseKeyword(col, cnt, d);
                    }
                    return block.len;
                }

                pub fn onBitsetWindow(v: *@This(), base: u32, bit_words: []const u64) !usize {
                    var total: usize = 0;
                    if (v.cols.len == 1 and v.cols[0].width == 1) {
                        const vals = v.cols[0].values;
                        const cnt = v.counts[0];
                        for (bit_words, 0..) |word_val, wi| {
                            var w = word_val;
                            const wbase = base + @as(u32, @intCast(wi * 64));
                            while (w != 0) : (w &= w - 1) {
                                const code = vals[wbase + @ctz(w)];
                                if (code != 0) cnt[code - 1] += 1;
                                total += 1;
                            }
                        }
                        return total;
                    }
                    if (v.cols.len == 1 and v.cols[0].width == 2) {
                        const vals = v.cols[0].values;
                        const cnt = v.counts[0];
                        for (bit_words, 0..) |word_val, wi| {
                            var w = word_val;
                            const wbase = base + @as(u32, @intCast(wi * 64));
                            while (w != 0) : (w &= w - 1) {
                                const d = wbase + @ctz(w);
                                const code = std.mem.readInt(u16, vals[@as(usize, d) * 2 ..][0..2], .little);
                                if (code != 0) cnt[code - 1] += 1;
                                total += 1;
                            }
                        }
                        return total;
                    }
                    for (bit_words, 0..) |word_val, wi| {
                        var w = word_val;
                        const wbase = base + @as(u32, @intCast(wi * 64));
                        while (w != 0) : (w &= w - 1) {
                            const d = wbase + @ctz(w);
                            for (v.cols, v.counts) |col, cnt| addDenseKeyword(col, cnt, d);
                            total += 1;
                        }
                    }
                    return total;
                }

                pub fn onDoc(v: *@This(), doc: u32) !void {
                    for (v.cols, v.counts) |col, cnt| addDenseKeyword(col, cnt, doc);
                }
            };
            var fv = DenseFacetVisitor{ .cols = facet_columns, .counts = facet_counts };
            const total = try index.visitMatching(arena, text, search, &memo, &fv);
            const cut = if (search.stop) |stop| stop.hit else false;
            if (total) |matched_count| {
                search.limit = page_end;
                search.known_matches = matched_count;
                if (cut) {
                    var page_search = search;
                    page_search.stop = null;
                    const result = try index.searchWithMemo(arena, text, page_search, &memo);
                    docs = result.docs;
                    scores = result.scores;
                    known = @max(matched_count, result.docs.len);
                    exact = false;
                } else {
                    const result = try index.searchWithMemo(arena, text, search, &memo);
                    docs = result.docs;
                    scores = result.scores;
                    known = matched_count;
                }
                const built_facets = try arena.alloc(Facet, options.facets.len);
                for (options.facets, facet_columns, facet_counts, built_facets) |request, col, cnt, *slot| {
                    slot.* = try finishKeywordFacet(arena, col, request, cnt);
                }
                fused_facets = built_facets;
            } else {
                search.limit = std.math.maxInt(usize);
                const result = try index.searchWithMemo(arena, text, search, &memo);
                docs = result.docs;
                scores = result.scores;
                exact = result.exhaustive;
            }
        } else if (everything and !by_score and options.sort.len == 1 and options.facets.len == 0 and !has_group and page_end > 0 and page_end <= 4096) {
            // Zero-allocation Bitset-Streamed Single-Column Top-K Sort: counts matches AND keeps
            // the top `page_end` docs straight from L1 bitset windows with hoisted column/geo metadata.
            const prep = SortPrep.init(options.sort[0], sort_columns[0]);
            var heap = try arena.alloc(TopKEntry, page_end);
            var visitor = TopKVisitor{ .prep = prep, .heap = heap, .newest_first = options.newest_first };
            const total = try index.visitMatching(arena, text, search, null, &visitor);
            const cut = if (search.stop) |stop| stop.hit else false;
            if (total) |matched_count| {
                const kept = heap[0..visitor.len];
                std.sort.pdq(TopKEntry, kept, options.newest_first, TopKEntry.lt);
                const top_docs = try arena.alloc(u32, kept.len);
                for (kept, top_docs) |item, *slot| slot.* = item.doc;
                docs = top_docs;
                known = matched_count;
                exact = !cut;
                fused_ordered = true;
            } else {
                search.limit = std.math.maxInt(usize);
                const result = try index.search(arena, text, search);
                docs = result.docs;
                scores = result.scores;
                exact = result.exhaustive;
            }
        } else {
            var memo = segment.Memo{};
            const all: ?[]u32 = if (everything and (page_by_search or !by_score)) try index.matchingWithMemo(arena, text, search, &memo) else null;
            // Out of time while those were read: the ones read are the answer, as they come.
            const cut = if (search.stop) |stop| stop.hit else false;
            if (all != null and cut) {
                docs = all.?;
            } else if (all != null and page_by_search) {
                // The page is the best few, which a search finds without reading the rest.
                search.limit = page_end;
                const result = try index.searchWithMemo(arena, text, search, &memo);
                docs = result.docs;
                scores = result.scores;
                counted = all;
                known = all.?.len;
            } else if (all != null and !by_score) {
                docs = all.?;
            } else {
                search.limit = if (everything) std.math.maxInt(usize) else page_end;
                const result = try index.searchWithMemo(arena, text, search, &memo);
                docs = result.docs;
                scores = result.scores;
                exact = result.exhaustive;
            }
        }
    } else {
        // When there are no words and no filter, the exact count is known in O(1) so
        // bucket-ordered reads (`readInOrder`) can always run even with `count: true`.
        const can_read_in_order = !by_relevance and options.facets.len == 0 and !has_group and page_end > 0 and (compiled == null or !options.count);
        if (can_read_in_order) read = try readInOrder(arena, index, options.sort[0], sort_columns[0], allow, page_end, null, std.math.maxInt(usize), search.stop, options.sort.len == 1, options.cutoff_key, options.newest_first);
        if (read) |in_order| {
            docs = in_order.docs;
            if (compiled == null) {
                known = index.doc_count - (if (options.deleted) |it| it.count else 0);
                exact = true;
            } else {
                exact = in_order.all;
            }
        } else if (if (compiled != null and everything) try compiled.?.bits(arena, index.doc_count, search.stop) else null) |passing| {
            if (options.deleted) |deleted| {
                if (deleted.count > 0) Segment.maskDeletedWindow(passing.bits, 0, deleted.bits, deleted.offset);
            }
            const want_all = !by_relevance or options.facets.len > 0 or has_group;
            var kept: std.ArrayList(u32) = .empty;
            try segment.takeBits(arena, passing.bits, if (want_all) std.math.maxInt(usize) else page_end, by_relevance and options.newest_first, &kept);
            docs = kept.items;
            known = segment.countBits(passing.bits);
            exact = passing.whole;
        } else if (by_relevance and options.newest_first) {
            // Newest-first scan when no sort is requested (Typesense default insertion order).
            const want_all = options.facets.len > 0 or has_group;
            if (if (compiled) |*made| made.listed() else null) |passing| {
                const has_del = if (options.deleted) |d| d.count > 0 else false;
                if (!has_del and !want_all) {
                    const take = @min(page_end, passing.len);
                    const rev = try arena.alloc(u32, take);
                    for (0..take) |i| rev[i] = passing[passing.len - 1 - i];
                    docs = rev;
                    if (options.count) {
                        known = passing.len;
                        exact = true;
                    } else {
                        exact = passing.len <= page_end;
                    }
                } else {
                    var kept: std.ArrayList(u32) = .empty;
                    var total: usize = 0;
                    const cap = if (want_all) std.math.maxInt(usize) else page_end;
                    var idx = passing.len;
                    while (idx > 0) {
                        idx -= 1;
                        if (search.stop) |s| if (s.now()) {
                            exact = false;
                            break;
                        };
                        const doc = passing[idx];
                        if (options.deleted) |del| if (del.has(doc)) continue;
                        total += 1;
                        if (kept.items.len < cap) {
                            try kept.append(arena, doc);
                        } else if (!options.count) {
                            exact = false;
                            break;
                        }
                    }
                    docs = kept.items;
                    if (options.count and exact) known = total;
                }
            } else if (!want_all and options.count) {
                // Uses geo spatial buckets (`allow.required`) and `fast_filter` with an O(limit) ring buffer.
                const all = try segment.everyDocumentCounted(arena, index.doc_count, allow, page_end, search.stop, true);
                docs = all.docs;
                known = all.found;
                exact = all.exact;
            } else if (want_all and compiled != null) {
                // Every document that passes, from the filter's own lists where it has them.
                const all = try segment.everyDocument(arena, index.doc_count, allow, std.math.maxInt(usize), search.stop);
                std.mem.reverse(u32, all.docs);
                docs = all.docs;
                exact = !all.more;
                if (options.count and exact) known = all.docs.len;
            } else {
                var kept: std.ArrayList(u32) = .empty;
                var total: usize = 0;
                const cap = if (want_all) std.math.maxInt(usize) else page_end;
                const fast_count = compiled == null and !want_all;
                var idx: usize = index.doc_count;
                while (idx > 0) {
                    idx -= 1;
                    if (search.stop) |s| if (s.now()) {
                        exact = false;
                        break;
                    };
                    const doc: u32 = @intCast(idx);
                    if (allow) |a| if (!a.passes(a.context, doc)) continue;
                    total += 1;
                    if (kept.items.len < cap) {
                        try kept.append(arena, doc);
                        if (fast_count and kept.items.len == cap) break;
                    } else if (!options.count) {
                        exact = false;
                        break;
                    }
                }
                docs = kept.items;
                if (compiled == null) {
                    known = index.doc_count - (if (options.deleted) |it| it.count else 0);
                } else if (options.count and exact) {
                    known = total;
                }
            }
        } else if (if (compiled) |*made| made.listed() else null) |passing| {
            // The filter is the list of its documents: nothing is asked of any other.
            const has_del = if (options.deleted) |d| d.count > 0 else false;
            if (!has_del) {
                if (by_relevance and options.facets.len == 0 and !has_group) {
                    docs = passing[0..@min(page_end, passing.len)];
                    if (options.count) {
                        known = passing.len;
                        exact = true;
                    } else {
                        exact = passing.len <= page_end;
                    }
                } else {
                    docs = passing;
                    exact = true;
                }
            } else if (by_relevance and options.facets.len == 0 and !has_group and options.count) {
                var kept: std.ArrayList(u32) = .empty;
                try kept.ensureTotalCapacity(arena, @min(page_end, passing.len));
                var total: usize = 0;
                const deleted = options.deleted.?;
                for (passing) |doc| {
                    if (search.stop) |s| if (s.now()) {
                        exact = false;
                        break;
                    };
                    if (deleted.has(doc)) continue;
                    if (kept.items.len < page_end) kept.appendAssumeCapacity(doc);
                    total += 1;
                }
                docs = kept.items;
                known = total;
                exact = if (search.stop) |s| !s.hit else true;
            } else {
                const limit = if (everything) std.math.maxInt(usize) else page_end;
                var kept: std.ArrayList(u32) = .empty;
                for (passing) |doc| {
                    if (search.stop) |s| if (s.now()) {
                        exact = false;
                        break;
                    };
                    if (options.deleted) |deleted| {
                        if (deleted.has(doc)) continue;
                    }
                    if (kept.items.len == limit) {
                        exact = false;
                        break;
                    }
                    try kept.append(arena, doc);
                }
                docs = kept.items;
            }
        } else if (by_relevance and options.facets.len == 0 and !has_group and options.count) {
            const all = try segment.everyDocumentCounted(arena, index.doc_count, allow, page_end, search.stop, false);
            docs = all.docs;
            known = all.found;
            exact = all.exact;
        } else {
            const all = try segment.everyDocument(arena, index.doc_count, allow, if (everything) std.math.maxInt(usize) else page_end, search.stop);
            // With no filter every document matches, however few are read.
            if (all.more) {
                if (compiled == null) known = index.doc_count - (if (options.deleted) |it| it.count else 0) else exact = false;
            }
            docs = all.docs;
        }
    }

    var result = Result{ .docs = &.{}, .scores = &.{}, .found = known orelse docs.len, .found_exact = exact };

    if (fused_facets) |ready_facets| {
        result.facets = ready_facets;
    } else {
        const facets = try arena.alloc(Facet, options.facets.len);
        for (options.facets, facet_columns, facets) |request, column, *slot| slot.* = try facet(arena, column, request, counted orelse docs, search.stop);
        result.facets = facets;
    }

    var out_docs: std.ArrayList(u32) = .empty;
    // The place in `docs` of each document of the page.
    var out_places: std.ArrayList(u32) = .empty;

    const already_ordered = fused_ordered or by_relevance or (then_other and scores != null) or (if (read) |r| r.ordered else false);
    if (already_ordered and !has_group) {
        // Fast path: `docs` is already in final order, no `order` array allocation needed.
        const first = @min(options.offset, docs.len);
        const end = @min(page_end, docs.len);
        try out_docs.ensureTotalCapacity(arena, end - first);
        try out_places.ensureTotalCapacity(arena, end - first);
        for (first..end) |i| {
            out_docs.appendAssumeCapacity(docs[i]);
            out_places.appendAssumeCapacity(@intCast(i));
        }
    } else if (!already_ordered and !has_group and options.sort.len == 1 and page_end < docs.len) {
        // Streaming single-column top-K heap with hoisted column/geo metadata (avoids O(N)
        // keys/order arrays and eliminates per-doc `@cos(lat1)` on geo distance sorts).
        const Single = struct {
            key: u128,
            doc: u32,
            place: u32,
            inline fn better(a: @This(), b: @This(), newest_first: bool) bool {
                return if (a.key != b.key) a.key < b.key else if (newest_first) a.doc > b.doc else a.doc < b.doc;
            }
        };
        const unscored = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
        const sort_by = options.sort[0];
        const sort_col = sort_columns[0];
        const prep = SortPrep.init(sort_by, sort_col);
        var heap: std.ArrayList(Single) = .empty;
        if (page_end > 0) {
            try heap.ensureTotalCapacity(arena, page_end);
            for (docs, 0..) |doc, i| {
                if (search.stop) |s| if (s.now()) break;
                const score = if (scores) |known_scores| known_scores[i] else unscored;
                const item = Single{
                    .key = if (prep.kind == .relevance) sortKey(sort_by, null, doc, score, options.search.rules) else prep.key128(doc),
                    .doc = doc,
                    .place = @intCast(i),
                };
                if (heap.items.len < page_end) {
                    heap.appendAssumeCapacity(item);
                    var at = heap.items.len - 1;
                    while (at > 0) {
                        const parent = (at - 1) / 2;
                        if (!Single.better(heap.items[parent], heap.items[at], options.newest_first)) break;
                        std.mem.swap(Single, &heap.items[parent], &heap.items[at]);
                        at = parent;
                    }
                } else if (Single.better(item, heap.items[0], options.newest_first)) {
                    heap.items[0] = item;
                    var at: usize = 0;
                    while (true) {
                        var worst = at;
                        const l = 2 * at + 1;
                        const r = 2 * at + 2;
                        if (l < heap.items.len and Single.better(heap.items[worst], heap.items[l], options.newest_first)) worst = l;
                        if (r < heap.items.len and Single.better(heap.items[worst], heap.items[r], options.newest_first)) worst = r;
                        if (worst == at) break;
                        std.mem.swap(Single, &heap.items[at], &heap.items[worst]);
                        at = worst;
                    }
                }
            }
            std.sort.pdq(Single, heap.items, options.newest_first, struct {
                fn lt(nf: bool, a: Single, b: Single) bool {
                    return Single.better(a, b, nf);
                }
            }.lt);
            const first = @min(options.offset, heap.items.len);
            const end = @min(page_end, heap.items.len);
            try out_docs.ensureTotalCapacity(arena, end - first);
            try out_places.ensureTotalCapacity(arena, end - first);
            for (heap.items[first..end]) |item| {
                out_docs.appendAssumeCapacity(item.doc);
                out_places.appendAssumeCapacity(item.place);
            }
        }
    } else {
        // The order to return them in, as places in `docs`.
        var order = try arena.alloc(u32, docs.len);
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        if (!already_ordered) {
            const keys = try arena.alloc(u128, docs.len * options.sort.len);
            const unscored = Score{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
            for (docs, 0..) |doc, i| {
                if (search.stop) |s| if (s.now()) {
                    order = order[0..i];
                    break;
                };
                const score = if (scores) |known_scores| known_scores[i] else unscored;
                for (options.sort, sort_columns, 0..) |by, column, k| {
                    keys[i * options.sort.len + k] = sortKey(by, column, doc, score, options.search.rules);
                }
            }
            const Context = struct {
                keys: []const u128,
                width: usize,
                docs: []const u32,
                newest_first: bool,

                fn before(self: @This(), a: u32, b: u32) bool {
                    const left = self.keys[a * self.width ..][0..self.width];
                    const right = self.keys[b * self.width ..][0..self.width];
                    for (left, right) |x, y| {
                        if (x != y) return x < y;
                    }
                    return if (self.newest_first) self.docs[a] > self.docs[b] else self.docs[a] < self.docs[b];
                }
            };
            const context = Context{ .keys = keys, .width = options.sort.len, .docs = docs, .newest_first = options.newest_first };
            if (!has_group and page_end < order.len) {
                const heap = order[0..page_end];
                var i = heap.len / 2;
                while (i > 0) {
                    i -= 1;
                    siftDown(heap, i, context);
                }
                for (order[page_end..]) |place| {
                    if (search.stop) |s| if (s.now()) break;
                    if (heap.len == 0 or !context.before(place, heap[0])) continue;
                    heap[0] = place;
                    siftDown(heap, 0, context);
                }
                order = heap;
            }
            std.sort.pdq(u32, order, context, Context.before);
        }

        if (has_group) {
            const Members = struct { places: std.ArrayList(u32) = .empty, total: usize = 0 };
            var groups: std.ArrayList(Members) = .empty;
            var by_value: std.StringHashMapUnmanaged(u32) = .empty;
            var key: std.ArrayList(u8) = .empty;
            var part_key: std.ArrayList(u8) = .empty;
            for (order) |place| {
                if (search.stop) |s| if (s.now()) break;
                key.clearRetainingCapacity();
                if (group_columns.len == 1) {
                    try groupKey(arena, group_columns[0], docs[place], &key);
                } else {
                    var any_present = false;
                    for (group_columns) |col| {
                        part_key.clearRetainingCapacity();
                        try groupKey(arena, col, docs[place], &part_key);
                        if (part_key.items.len > 0) any_present = true;
                        const part_len: u32 = @intCast(part_key.items.len);
                        try key.appendSlice(arena, std.mem.asBytes(&part_len));
                        try key.appendSlice(arena, part_key.items);
                    }
                    if (!any_present) key.clearRetainingCapacity();
                }
                if (key.items.len == 0 and !options.group_missing_values) {
                    try groups.append(arena, .{ .total = 1 });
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
                members.total += 1;
                if (members.places.items.len < options.group_limit) try members.places.append(arena, place);
            }
            result.found_groups = groups.items.len;
            var page: std.ArrayList(Group) = .empty;
            const first = @min(options.offset, groups.items.len);
            const end = @min(page_end, groups.items.len);
            for (groups.items[first..end]) |members| {
                try page.append(arena, .{ .first = out_docs.items.len, .len = members.places.items.len, .total = members.total });
                for (members.places.items) |place| {
                    try out_docs.append(arena, docs[place]);
                    try out_places.append(arena, place);
                }
            }
            result.groups = page.items;
        } else {
            const first = @min(options.offset, order.len);
            const end = @min(page_end, order.len);
            for (order[first..end]) |place| {
                try out_docs.append(arena, docs[place]);
                try out_places.append(arena, place);
            }
        }
    }
    result.docs = out_docs.items;
    if (scores) |known_scores| {
        const out_scores = try arena.alloc(Score, out_docs.items.len);
        for (out_scores, out_places.items) |*slot, place| slot.* = known_scores[place];
        result.scores = out_scores;
    } else if (has_words) {
        // Only the page is worth scoring.
        search.allow = null;
        result.scores = try index.scoresOf(arena, text, search, out_docs.items);
    } else {
        const out_scores = try arena.alloc(Score, out_docs.items.len);
        @memset(out_scores, .{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 });
        result.scores = out_scores;
    }
    if (search.stop) |s| if (s.hit) {
        result.found_exact = false;
    };
    return result;
}

/// How far apart in latitude and in longitude two points may be, in the units points are kept
/// in, when they are no farther from each other than some distance.
const Window = struct {
    /// Where the distance is from.
    at: [2]i64,
    lat: i64,
    lng: i64,

    /// Null when that rules out nothing. `key` is of the distance in metres.
    fn within(key: u64, from: [2]f64, lat_rad: f64, cos_lat: f64) ?Window {
        if (key == std.math.maxInt(u64)) return null;
        const metres: f64 = @bitCast(key & ~(@as(u64, 1) << 63));
        const angle = metres / columns.earth_radius;
        if (!(angle >= 0 and angle < std.math.pi / 2.0)) return null;
        const half = @sin(angle * 0.5);
        const a = half * half;
        const denom = cos_lat * @cos(@min(std.math.pi / 2.0, @abs(lat_rad) + angle));
        return .{
            .at = .{ @intFromFloat(@round(from[0] * columns.geo_scale)), @intFromFloat(@round(from[1] * columns.geo_scale)) },
            .lat = units(angle),
            .lng = if (denom > 1e-6 and a < denom) units(2.0 * std.math.asin(@sqrt(a / denom))) else 3_600_000_000,
        };
    }

    fn units(angle: f64) i64 {
        return @as(i64, @intFromFloat(@ceil(angle * std.math.deg_per_rad * columns.geo_scale))) + 4;
    }

    /// Whether every point of a box is farther. `edges` are its least and greatest latitude,
    /// then longitude.
    fn misses(self: Window, edges: [4]i32) bool {
        if (edges[0] - self.at[0] > self.lat or self.at[0] - edges[1] > self.lat) return true;
        if (self.at[1] >= edges[2] and self.at[1] <= edges[3]) return false;
        const around = 3_600_000_000;
        const east = @mod(edges[2] - self.at[1], around);
        const west = @mod(self.at[1] - edges[3], around);
        return @min(east, west) > self.lng;
    }
};

const InOrder = struct {
    docs: []const u32,
    /// Whether these are all the documents that match.
    all: bool,
    /// Whether `docs` is already truncated to the exact top `wanted` in final sorted order.
    ordered: bool = false,
};

/// The first `wanted` documents by a number or by distance can be read from the column's
/// buckets, nearest bucket first, without touching the rest. Returns those and maybe more, in
/// no order: every document that could be among the first `wanted` is there. With `typed`,
/// only documents that match that text, and at most `most` documents are looked at.
///
/// Null when this cannot say, and the matches have to be read another way: the column has no
/// buckets, too few documents were found before `most` ran out, or fewer match as typed than
/// a search would settle for.
fn readInOrder(
    arena: Allocator,
    index: *const Segment,
    by: SortBy,
    column: ?*const columns.Column,
    allow: ?segment.Allow,
    wanted: usize,
    typed: ?*const segment.Typed,
    most: usize,
    stop: ?*segment.Stop,
    single_sort: bool,
    cutoff_key: ?*u64,
    newest_first: bool,
) !?InOrder {
    const from = column orelse return null;
    if (from.buckets == 0) return null;
    switch (by) {
        .relevance, .relevance_by, .cases, .random => return null,
        .column => if (from.kind == .keyword) return null,
        .distance => |it| if (it.descending or it.coarse()) return null,
    }
    // A filter that names few documents is quicker from its own lists.
    if (allow) |it| {
        if (segment.smallestGroup(it.required)) |group| {
            if (group.docs < index.doc_count / 64) return null;
        }
    }

    const lat1_rad: f64 = if (by == .distance) by.distance.from[0] * std.math.rad_per_deg else 0;
    const cos_lat1: f64 = if (by == .distance) @cos(lat1_rad) else 0;
    const lng1_deg: f64 = if (by == .distance) by.distance.from[1] else 0;

    // What an earlier segment has leaves out every bucket that is farther than its last, by the
    // corners of the bucket's box alone.
    const near: ?Window = if (by == .distance and typed == null and single_sort and cutoff_key != null) Window.within(cutoff_key.?.*, by.distance.from, lat1_rad, cos_lat1) else null;
    var left_out = false;

    // Each bucket with the least any of its documents can be in this order.
    const Bucket = struct {
        least: u64,
        at: u32,

        fn before(_: void, a: @This(), b: @This()) bool {
            return if (a.least != b.least) a.least < b.least else a.at < b.at;
        }
    };
    var kept: std.ArrayList(Bucket) = try .initCapacity(arena, from.buckets);
    for (0..from.buckets) |at| {
        const bucket: u32 = @intCast(at);
        if (near) |window| if (window.misses(from.bucketEdges(bucket))) {
            left_out = true;
            continue;
        };
        kept.appendAssumeCapacity(.{ .at = bucket, .least = switch (by) {
            .relevance, .relevance_by, .cases, .random => unreachable,
            .column => |it| least: {
                const ends: [2]u64 = if (from.kind == .int) ends: {
                    const ints = from.bucketInts(bucket);
                    break :ends .{ @bitCast(ints[0] -% from.least), @bitCast(ints[1] -% from.least) };
                } else ends: {
                    const numbers = from.bucketNumbers(bucket);
                    break :ends .{ columns.floatKey(numbers[0]), columns.floatKey(numbers[1]) };
                };
                break :least if (it.descending) ~ends[1] else ends[0];
            },
            .distance => |it| blk: {
                const a_low = columns.atLeastAFast(it.from, cos_lat1, from.bucketBox(bucket));
                const m_low = 2.0 * columns.earth_radius * std.math.asin(@min(1.0, @sqrt(a_low)));
                break :blk columns.floatKey(m_low);
            },
        } });
    }
    const buckets = kept.items;
    std.sort.pdq(Bucket, buckets, {}, Bucket.before);

    // Direct top-K path for single-column/distance sort with no text words:
    // streams bucket docs via `nextBlock()`, rejects >95% of geo points using integer
    // bounding-box deltas before any float/trig math, and honors cross-segment `cutoff_key`.
    if (typed == null and single_sort) {
        const Entry = struct {
            key: u64,
            doc: u32,
            inline fn better(a: @This(), b: @This(), nf: bool) bool {
                return if (a.key != b.key) a.key < b.key else if (nf) a.doc > b.doc else a.doc < b.doc;
            }
        };
        var heap: std.ArrayList(Entry) = .empty;
        try heap.ensureTotalCapacity(arena, @min(wanted, index.doc_count));
        var stopped = false;
        var truncated = left_out;
        var looked_at: usize = 0;
        const ext_cutoff: u64 = if (cutoff_key) |ck| (if (by == .distance or from.kind == .float) ck.* else std.math.maxInt(u64)) else std.math.maxInt(u64);

        if (by == .distance) {
            const q_lat_i64: i64 = @intFromFloat(@round(by.distance.from[0] * columns.geo_scale));
            const q_lng_i64: i64 = @intFromFloat(@round(by.distance.from[1] * columns.geo_scale));
            const geo_vals = from.values;
            var has_bbox = false;
            var max_dlat_i64: i64 = 1_800_000_000;
            var max_dlng_i64: i64 = 3_600_000_000;
            var cur_bound_key: u64 = ext_cutoff;

            if (cur_bound_key != std.math.maxInt(u64)) {
                if (Window.within(cur_bound_key, by.distance.from, lat1_rad, cos_lat1)) |window| {
                    has_bbox = true;
                    max_dlat_i64 = window.lat;
                    max_dlng_i64 = window.lng;
                }
            }

            var block_num: usize = 0;
            for (buckets) |bucket| {
                const eff_cut = if (heap.items.len == wanted) @min(heap.items[0].key, ext_cutoff) else ext_cutoff;
                if (eff_cut != std.math.maxInt(u64) and bucket.least > eff_cut) {
                    stopped = true;
                    break;
                }
                if (looked_at >= most) return null;
                var list = postings.Iterator.init(from.bucketDocs(bucket.at));
                while (list.nextBlock()) |block| {
                    looked_at += block.len;
                    if (stop) |out_of_time| {
                        if (block_num > 0 and (block_num & 3) == 0 and out_of_time.look()) return null;
                    }
                    block_num += 1;
                    for (block) |doc| {
                        const at_off = @as(usize, doc) * 8;
                        const pt_lat = std.mem.readInt(i32, geo_vals[at_off..][0..4], .little);
                        const pt_lng = std.mem.readInt(i32, geo_vals[at_off + 4 ..][0..4], .little);
                        if (has_bbox) {
                            const dlat = @abs(@as(i64, pt_lat) - q_lat_i64);
                            if (dlat > max_dlat_i64) {
                                truncated = true;
                                continue;
                            }
                            var dlng = @abs(@as(i64, pt_lng) - q_lng_i64);
                            if (dlng > 1_800_000_000) dlng = 3_600_000_000 - dlng;
                            if (dlng > max_dlng_i64) {
                                truncated = true;
                                continue;
                            }
                        }
                        if (allow) |it| {
                            if (!it.passes(it.context, doc)) continue;
                        }
                        const pt = [2]f64{ @as(f64, @floatFromInt(pt_lat)) / columns.geo_scale, @as(f64, @floatFromInt(pt_lng)) / columns.geo_scale };
                        const key = columns.floatKey(columns.metresFrom(lat1_rad, cos_lat1, lng1_deg, pt));
                        if (key > ext_cutoff) {
                            truncated = true;
                            continue;
                        }
                        const item = Entry{ .key = key, .doc = doc };
                        if (heap.items.len < wanted) {
                            heap.appendAssumeCapacity(item);
                            var at = heap.items.len - 1;
                            while (at > 0) {
                                const parent = (at - 1) / 2;
                                if (!Entry.better(heap.items[parent], heap.items[at], newest_first)) break;
                                std.mem.swap(Entry, &heap.items[parent], &heap.items[at]);
                                at = parent;
                            }
                            if (heap.items.len == wanted and heap.items[0].key < cur_bound_key) {
                                cur_bound_key = heap.items[0].key;
                                if (Window.within(cur_bound_key, by.distance.from, lat1_rad, cos_lat1)) |window| {
                                    has_bbox = true;
                                    max_dlat_i64 = window.lat;
                                    max_dlng_i64 = window.lng;
                                }
                            }
                        } else {
                            truncated = true;
                            if (Entry.better(item, heap.items[0], newest_first)) {
                                heap.items[0] = item;
                                var at: usize = 0;
                                while (true) {
                                    var worst = at;
                                    const l = 2 * at + 1;
                                    const r = 2 * at + 2;
                                    if (l < heap.items.len and Entry.better(heap.items[worst], heap.items[l], newest_first)) worst = l;
                                    if (r < heap.items.len and Entry.better(heap.items[worst], heap.items[r], newest_first)) worst = r;
                                    if (worst == at) break;
                                    std.mem.swap(Entry, &heap.items[at], &heap.items[worst]);
                                    at = worst;
                                }
                                if (heap.items[0].key < cur_bound_key) {
                                    cur_bound_key = heap.items[0].key;
                                    if (Window.within(cur_bound_key, by.distance.from, lat1_rad, cos_lat1)) |window| {
                                        has_bbox = true;
                                        max_dlat_i64 = window.lat;
                                        max_dlng_i64 = window.lng;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if (cutoff_key) |ck| {
                if (heap.items.len == wanted and heap.items[0].key < ck.*) ck.* = heap.items[0].key;
            }
        } else {
            const desc = by.column.descending;
            var block_num: usize = 0;
            for (buckets) |bucket| {
                const eff_cut = if (heap.items.len == wanted) @min(heap.items[0].key, ext_cutoff) else ext_cutoff;
                if (eff_cut != std.math.maxInt(u64) and bucket.least > eff_cut) {
                    stopped = true;
                    break;
                }
                if (looked_at >= most) return null;
                var list = postings.Iterator.init(from.bucketDocs(bucket.at));
                while (list.nextBlock()) |block| {
                    looked_at += block.len;
                    if (stop) |out_of_time| {
                        if (block_num > 0 and (block_num & 3) == 0 and out_of_time.look()) return null;
                    }
                    block_num += 1;
                    for (block) |doc| {
                        if (allow) |it| {
                            if (!it.passes(it.context, doc)) continue;
                        }
                        const raw = from.sortKey(doc);
                        const key: u64 = if (desc) ~raw else raw;
                        if (key > ext_cutoff) {
                            truncated = true;
                            continue;
                        }
                        const item = Entry{ .key = key, .doc = doc };
                        if (heap.items.len < wanted) {
                            heap.appendAssumeCapacity(item);
                            var at = heap.items.len - 1;
                            while (at > 0) {
                                const parent = (at - 1) / 2;
                                if (!Entry.better(heap.items[parent], heap.items[at], newest_first)) break;
                                std.mem.swap(Entry, &heap.items[parent], &heap.items[at]);
                                at = parent;
                            }
                        } else {
                            truncated = true;
                            if (Entry.better(item, heap.items[0], newest_first)) {
                                heap.items[0] = item;
                                var at: usize = 0;
                                while (true) {
                                    var worst = at;
                                    const l = 2 * at + 1;
                                    const r = 2 * at + 2;
                                    if (l < heap.items.len and Entry.better(heap.items[worst], heap.items[l], newest_first)) worst = l;
                                    if (r < heap.items.len and Entry.better(heap.items[worst], heap.items[r], newest_first)) worst = r;
                                    if (worst == at) break;
                                    std.mem.swap(Entry, &heap.items[at], &heap.items[worst]);
                                    at = worst;
                                }
                            }
                        }
                    }
                }
            }
            if (cutoff_key) |ck| {
                if (from.kind == .float and heap.items.len == wanted and heap.items[0].key < ck.*) ck.* = heap.items[0].key;
            }
        }
        const others = from.present.len > 0 or from.outside > 0;
        if (heap.items.len < wanted and (from.outside > 0 or (from.present.len > 0 and ext_cutoff == std.math.maxInt(u64)))) return null;
        std.sort.pdq(Entry, heap.items, newest_first, struct {
            fn lt(nf: bool, a: Entry, b: Entry) bool {
                return Entry.better(a, b, nf);
            }
        }.lt);
        const out_docs = try arena.alloc(u32, heap.items.len);
        for (out_docs, heap.items) |*slot, item| slot.* = item.doc;
        return .{ .docs = out_docs, .all = !stopped and !truncated and !others, .ordered = true };
    }

    var docs: std.ArrayList(u32) = .empty;
    // The `wanted` least keys read so far, with the greatest of them on top.
    var heap: std.ArrayList(u64) = .empty;
    var stopped = false;
    var looked_at: usize = 0;
    const enough: usize = if (typed) |it| it.enough else 0;
    // A bucket's documents start low again, so the text is opened anew for each.
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    for (buckets) |bucket| {
        // A tie is still read: which of two equal documents comes first is not decided here.
        // And with text, until enough match that a search would look no further than the
        // query as typed.
        if (heap.items.len == wanted and bucket.least > heap.items[0] and docs.items.len >= enough) {
            stopped = true;
            break;
        }
        if (looked_at >= most) return null;
        _ = scratch.reset(.retain_capacity);
        var matches: ?segment.Typed.Reader = if (typed) |it| try it.reader(scratch.allocator()) else null;
        var list = postings.Iterator.init(from.bucketDocs(bucket.at));
        var doc = list.next();
        while (doc != postings.no_more) : (doc = list.next()) {
            looked_at += 1;
            if (stop) |out_of_time| {
                if (out_of_time.now()) return null;
            }
            if (allow) |it| {
                if (!it.passes(it.context, doc)) continue;
            }
            if (matches) |*reader| {
                if (!reader.has(doc)) continue;
            }
            try docs.append(arena, doc);
            const key: u64 = switch (by) {
                .relevance, .relevance_by, .cases, .random => unreachable,
                .column => |it| if (it.descending) ~from.sortKey(doc) else from.sortKey(doc),
                .distance => columns.floatKey(columns.metresFrom(lat1_rad, cos_lat1, lng1_deg, from.geo(doc).?)),
            };
            if (heap.items.len < wanted) {
                try heap.append(arena, key);
                var at = heap.items.len - 1;
                while (at > 0 and heap.items[(at - 1) / 2] < heap.items[at]) : (at = (at - 1) / 2) {
                    std.mem.swap(u64, &heap.items[at], &heap.items[(at - 1) / 2]);
                }
            } else if (key < heap.items[0]) {
                heap.items[0] = key;
                var at: usize = 0;
                while (true) {
                    var greatest = at;
                    for ([_]usize{ 2 * at + 1, 2 * at + 2 }) |child| {
                        if (child < heap.items.len and heap.items[child] > heap.items[greatest]) greatest = child;
                    }
                    if (greatest == at) break;
                    std.mem.swap(u64, &heap.items[at], &heap.items[greatest]);
                    at = greatest;
                }
            }
        }
    }
    // Documents with no value, or with one that is in no bucket, come after all of these.
    const others = from.present.len > 0 or from.outside > 0;
    if (docs.items.len < wanted and others) return null;
    // With so few as typed, a search looks for typos or leaves words out.
    if (docs.items.len < enough) return null;
    return .{ .docs = docs.items, .all = !stopped and !others };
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
        .relevance_by => |count| return score.keyByFirst(rules, count),
        .column => |it| {
            if (!column.?.has(doc)) return missing;
            const key = column.?.sortKey(doc);
            return if (it.descending) columns.invertSortKey(column.?.kind, key) else key;
        },
        .distance => |it| {
            const point = column.?.geo(doc) orelse return missing;
            const lat1 = it.from[0] * std.math.rad_per_deg;
            return it.key(columns.metresFrom(lat1, @cos(lat1), it.from[1], point));
        },
        .cases => |it| return it.key(doc),
        .random => |it| return it.key(doc),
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
        // -0.0 is 0.0, as a filter has it.
        .float => if (column.float(doc)) |value| try key.appendSlice(arena, std.mem.asBytes(&(value + 0.0))),
        .geo => unreachable,
    }
}

const SortPrep = struct {
    kind: enum { int_dense, column, distance, cases, random, relevance },
    cases: SortBy.Cases = undefined,
    random: SortBy.Random = undefined,
    far: SortBy.Distance = undefined,
    column: ?*const columns.Column = null,
    descending: bool = false,
    width: u8 = 0,
    lat1_rad: f64 = 0,
    sin_lat1: f64 = 0,
    cos_lat1: f64 = 0,
    lng1_deg: f64 = 0,

    fn init(by: SortBy, column: ?*const columns.Column) SortPrep {
        return switch (by) {
            .relevance, .relevance_by => .{ .kind = .relevance },
            .cases => |it| .{ .kind = .cases, .cases = it },
            .random => |it| .{ .kind = .random, .random = it },
            .column => |it| blk: {
                const col = column.?;
                if (col.kind == .int and col.present.len == 0) {
                    break :blk .{ .kind = .int_dense, .column = col, .descending = it.descending, .width = col.width };
                }
                break :blk .{ .kind = .column, .column = col, .descending = it.descending, .width = col.width };
            },
            .distance => |it| blk: {
                const lat1 = it.from[0] * std.math.rad_per_deg;
                break :blk .{
                    .kind = .distance,
                    .far = it,
                    .column = column.?,
                    .descending = it.descending,
                    .lat1_rad = lat1,
                    .sin_lat1 = @sin(lat1),
                    .cos_lat1 = @cos(lat1),
                    .lng1_deg = it.from[1],
                };
            },
        };
    }

    inline fn key128(self: SortPrep, doc: u32) u128 {
        const missing: u128 = @as(u128, 1) << 64;
        return switch (self.kind) {
            .int_dense => blk: {
                const k = self.column.?.sortKey(doc);
                break :blk if (self.descending) ~k else k;
            },
            .column => blk: {
                const col = self.column.?;
                if (!col.has(doc)) break :blk missing;
                const k = col.sortKey(doc);
                break :blk if (self.descending) columns.invertSortKey(col.kind, k) else k;
            },
            .distance => blk: {
                const point = self.column.?.geo(doc) orelse break :blk missing;
                break :blk self.far.key(columns.metresFrom(self.lat1_rad, self.cos_lat1, self.lng1_deg, point));
            },
            .cases => self.cases.key(doc),
            .random => self.random.key(doc),
            .relevance => unreachable,
        };
    }
};

const TopKEntry = struct {
    key: u64,
    missing: bool,
    doc: u32,

    inline fn better(a: TopKEntry, b: TopKEntry, newest_first: bool) bool {
        if (a.missing != b.missing) return !a.missing;
        if (a.key != b.key) return a.key < b.key;
        return if (newest_first) a.doc > b.doc else a.doc < b.doc;
    }

    fn lt(newest_first: bool, a: TopKEntry, b: TopKEntry) bool {
        return better(a, b, newest_first);
    }
};

const TopKVisitor = struct {
    pub const unordered = true;
    prep: SortPrep,
    heap: []TopKEntry,
    len: usize = 0,
    newest_first: bool = false,

    inline fn offer(self: *TopKVisitor, item: TopKEntry) void {
        if (self.len < self.heap.len) {
            self.heap[self.len] = item;
            var at = self.len;
            self.len += 1;
            while (at > 0) {
                const parent = (at - 1) / 2;
                if (!TopKEntry.better(self.heap[parent], self.heap[at], self.newest_first)) break;
                std.mem.swap(TopKEntry, &self.heap[parent], &self.heap[at]);
                at = parent;
            }
        } else if (TopKEntry.better(item, self.heap[0], self.newest_first)) {
            self.heap[0] = item;
            var at: usize = 0;
            const n = self.len;
            while (true) {
                const l = 2 * at + 1;
                if (l >= n) break;
                const r = l + 1;
                const child = if (r < n and TopKEntry.better(self.heap[l], self.heap[r], self.newest_first)) r else l;
                if (!TopKEntry.better(self.heap[at], self.heap[child], self.newest_first)) break;
                std.mem.swap(TopKEntry, &self.heap[at], &self.heap[child]);
                at = child;
            }
        }
    }

    inline fn evalEntry(self: *const TopKVisitor, doc: u32) TopKEntry {
        return switch (self.prep.kind) {
            .int_dense => blk: {
                const raw = self.prep.column.?.sortKey(doc);
                break :blk .{ .key = if (self.prep.descending) ~raw else raw, .missing = false, .doc = doc };
            },
            .column => blk: {
                const col = self.prep.column.?;
                if (!col.has(doc)) break :blk .{ .key = 0, .missing = true, .doc = doc };
                const raw = col.sortKey(doc);
                break :blk .{ .key = if (self.prep.descending) columns.invertSortKey(col.kind, raw) else raw, .missing = false, .doc = doc };
            },
            .distance => blk: {
                const point = self.prep.column.?.geo(doc) orelse break :blk .{ .key = 0, .missing = true, .doc = doc };
                const metres = columns.metresFrom(self.prep.lat1_rad, self.prep.cos_lat1, self.prep.lng1_deg, point);
                break :blk .{ .key = self.prep.far.key(metres), .missing = false, .doc = doc };
            },
            .cases => .{ .key = self.prep.cases.key(doc), .missing = false, .doc = doc },
            .random => .{ .key = self.prep.random.key(doc), .missing = false, .doc = doc },
            .relevance => unreachable,
        };
    }

    inline fn scanIntDense(self: *TopKVisitor, comptime width: u8, comptime desc: bool, base: u32, words: []const u64) usize {
        const vals = self.prep.column.?.values;
        var total: usize = 0;
        for (words, 0..) |word_val, wi| {
            var w = word_val;
            const wbase = base + @as(u32, @intCast(wi * 64));
            while (w != 0) : (w &= w - 1) {
                const doc = wbase + @ctz(w);
                total += 1;
                const off = @as(usize, doc) * width;
                const raw: u64 = switch (width) {
                    1 => vals[off],
                    2 => std.mem.readInt(u16, vals[off..][0..2], .little),
                    3 => @as(u64, vals[off]) | (@as(u64, vals[off + 1]) << 8) | (@as(u64, vals[off + 2]) << 16),
                    4 => std.mem.readInt(u32, vals[off..][0..4], .little),
                    8 => std.mem.readInt(u64, vals[off..][0..8], .little),
                    else => unreachable,
                };
                const key: u64 = if (desc) ~raw else raw;
                if (self.len == self.heap.len and key > self.heap[0].key) continue;
                self.offer(.{ .key = key, .missing = false, .doc = doc });
            }
        }
        return total;
    }

    inline fn scanIntDenseBlock(self: *TopKVisitor, comptime width: u8, comptime desc: bool, block: []const u32) usize {
        const vals = self.prep.column.?.values;
        for (block) |doc| {
            const off = @as(usize, doc) * width;
            const raw: u64 = switch (width) {
                1 => vals[off],
                2 => std.mem.readInt(u16, vals[off..][0..2], .little),
                3 => @as(u64, vals[off]) | (@as(u64, vals[off + 1]) << 8) | (@as(u64, vals[off + 2]) << 16),
                4 => std.mem.readInt(u32, vals[off..][0..4], .little),
                8 => std.mem.readInt(u64, vals[off..][0..8], .little),
                else => unreachable,
            };
            const key: u64 = if (desc) ~raw else raw;
            if (self.len == self.heap.len and key > self.heap[0].key) continue;
            self.offer(.{ .key = key, .missing = false, .doc = doc });
        }
        return block.len;
    }

    pub fn onBlock(self: *TopKVisitor, block: []const u32) !usize {
        if (self.prep.kind == .int_dense) {
            switch (self.prep.width) {
                1 => return if (self.prep.descending) self.scanIntDenseBlock(1, true, block) else self.scanIntDenseBlock(1, false, block),
                2 => return if (self.prep.descending) self.scanIntDenseBlock(2, true, block) else self.scanIntDenseBlock(2, false, block),
                3 => return if (self.prep.descending) self.scanIntDenseBlock(3, true, block) else self.scanIntDenseBlock(3, false, block),
                4 => return if (self.prep.descending) self.scanIntDenseBlock(4, true, block) else self.scanIntDenseBlock(4, false, block),
                8 => return if (self.prep.descending) self.scanIntDenseBlock(8, true, block) else self.scanIntDenseBlock(8, false, block),
                else => {},
            }
        }
        for (block) |doc| self.offer(self.evalEntry(doc));
        return block.len;
    }

    pub fn onBitsetWindow(self: *TopKVisitor, base: u32, words: []const u64) !usize {
        if (self.prep.kind == .int_dense) {
            switch (self.prep.width) {
                1 => return if (self.prep.descending) self.scanIntDense(1, true, base, words) else self.scanIntDense(1, false, base, words),
                2 => return if (self.prep.descending) self.scanIntDense(2, true, base, words) else self.scanIntDense(2, false, base, words),
                3 => return if (self.prep.descending) self.scanIntDense(3, true, base, words) else self.scanIntDense(3, false, base, words),
                4 => return if (self.prep.descending) self.scanIntDense(4, true, base, words) else self.scanIntDense(4, false, base, words),
                8 => return if (self.prep.descending) self.scanIntDense(8, true, base, words) else self.scanIntDense(8, false, base, words),
                else => {},
            }
        }
        var total: usize = 0;
        for (words, 0..) |word_val, wi| {
            var w = word_val;
            const wbase = base + @as(u32, @intCast(wi * 64));
            while (w != 0) : (w &= w - 1) {
                const doc = wbase + @ctz(w);
                total += 1;
                self.offer(self.evalEntry(doc));
            }
        }
        return total;
    }

    pub fn onDoc(self: *TopKVisitor, doc: u32) !void {
        self.offer(self.evalEntry(doc));
    }
};

fn canFuseDenseKeywordFacets(cols: []const *const columns.Column) bool {
    for (cols) |col| {
        if (col.kind != .keyword or col.several or col.count > 4096) return false;
    }
    return true;
}

inline fn addDenseKeyword(col: *const columns.Column, counts: []u32, doc: u32) void {
    switch (col.width) {
        0 => {},
        1 => {
            const v = col.values[doc];
            if (v != 0) counts[v - 1] += 1;
        },
        2 => {
            const v = std.mem.readInt(u16, col.values[@as(usize, doc) * 2 ..][0..2], .little);
            if (v != 0) counts[v - 1] += 1;
        },
        else => {
            var numbers = col.numbers(doc);
            if (numbers.next()) |n| counts[n] += 1;
        },
    }
}

fn finishKeywordFacet(arena: Allocator, column: *const columns.Column, request: FacetRequest, counts: []const u32) !Facet {
    var values: std.ArrayList(FacetValue) = .empty;
    for (counts, 0..) |count, number| {
        if (count > 0) try values.append(arena, .{ .value = .{ .keyword = try arena.dupe(u8, column.text(@intCast(number))) }, .count = count });
    }
    const distinct = values.items.len;
    const take = @min(request.limit, distinct);
    if (!request.sort_values or take == 0) {
        return .{ .column = request.column, .values = values.items[0..take], .distinct = distinct, .stats = null };
    }
    return .{ .column = request.column, .values = try topFacetValues(arena, values.items, take), .distinct = distinct, .stats = null };
}

fn facet(arena: Allocator, column: *const columns.Column, request: FacetRequest, docs: []const u32, stop: ?*segment.Stop) !Facet {
    var values: std.ArrayList(FacetValue) = .empty;
    var stats: ?Stats = null;
    switch (column.kind) {
        .keyword => {
            if (column.count > 256 and docs.len * 16 < column.count) {
                // Sparse path for high-cardinality keyword facets when few docs matched:
                // avoids allocating, zeroing, and scanning `column.count` entries.
                var counts: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty;
                try counts.ensureTotalCapacity(arena, @intCast(@min(docs.len, column.count)));
                for (docs) |doc| {
                    if (stop) |s| if (s.now()) break;
                    var numbers = column.numbers(doc);
                    while (numbers.next()) |number| {
                        const entry = try counts.getOrPut(arena, number);
                        if (!entry.found_existing) entry.value_ptr.* = 0;
                        entry.value_ptr.* += 1;
                    }
                }
                try values.ensureTotalCapacity(arena, counts.count());
                for (counts.keys(), counts.values()) |number, count| {
                    values.appendAssumeCapacity(.{ .value = .{ .keyword = try arena.dupe(u8, column.text(number)) }, .count = count });
                }
            } else {
                const counts = try arena.alloc(u32, column.count);
                @memset(counts, 0);
                if (!column.several and column.width == 1) {
                    const vals = column.values;
                    for (docs) |doc| {
                        if (stop) |s| if (s.now()) break;
                        const v = vals[doc];
                        if (v != 0) counts[v - 1] += 1;
                    }
                } else if (!column.several and column.width == 2) {
                    const vals = column.values;
                    for (docs) |doc| {
                        if (stop) |s| if (s.now()) break;
                        const v = std.mem.readInt(u16, vals[@as(usize, doc) * 2 ..][0..2], .little);
                        if (v != 0) counts[v - 1] += 1;
                    }
                } else {
                    for (docs) |doc| {
                        if (stop) |s| if (s.now()) break;
                        var numbers = column.numbers(doc);
                        while (numbers.next()) |number| counts[number] += 1;
                    }
                }
                for (counts, 0..) |count, number| {
                    if (count > 0) try values.append(arena, .{ .value = .{ .keyword = try arena.dupe(u8, column.text(@intCast(number))) }, .count = count });
                }
            }
        },
        .int, .float => {
            // Keyed by the bits of the value, which tells every value apart.
            var counts: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty;
            var all = Stats{};
            for (docs) |doc| {
                if (stop) |s| if (s.now()) break;
                const number = column.number(doc) orelse continue;
                if (column.kind == .float and std.math.isNan(number)) continue;
                const canon_num: f64 = if (number == 0) 0.0 else number;
                const bits: u64 = if (column.kind == .int) @bitCast(column.int(doc).?) else @bitCast(canon_num);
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
    const distinct = values.items.len;
    const take = @min(request.limit, distinct);
    if (!request.sort_values or take == 0) {
        return .{
            .column = request.column,
            .values = values.items[0..take],
            .distinct = distinct,
            .stats = stats,
        };
    }
    const top_slice = try topFacetValues(arena, values.items, take);
    return .{
        .column = request.column,
        .values = top_slice,
        .distinct = distinct,
        .stats = stats,
    };
}

/// Returns the best `limit` facet values in `facetBefore` order. Uses an O(N log K) max-heap
/// when `limit` is small relative to `values.len`, avoiding sorting tens of thousands of strings.
pub fn topFacetValues(arena: Allocator, values: []FacetValue, limit: usize) ![]FacetValue {
    const k = @min(limit, values.len);
    if (k == 0) return values[0..0];
    if (k * 4 >= values.len) {
        std.sort.pdq(FacetValue, values, {}, facetBefore);
        return values[0..k];
    }
    const heap = try arena.alloc(FacetValue, k);
    @memcpy(heap, values[0..k]);
    // Max-heap by `facetBefore` so the worst (comes last) sits at index 0.
    var i: usize = k / 2;
    while (i > 0) {
        i -= 1;
        siftDownFacet(heap, i);
    }
    for (values[k..]) |item| {
        if (facetBefore({}, item, heap[0])) {
            heap[0] = item;
            siftDownFacet(heap, 0);
        }
    }
    std.sort.pdq(FacetValue, heap, {}, facetBefore);
    return heap;
}

fn siftDownFacet(heap: []FacetValue, start: usize) void {
    var at = start;
    const item = heap[at];
    const n = heap.len;
    while (true) {
        const l = 2 * at + 1;
        if (l >= n) break;
        const r = l + 1;
        const worst = if (r < n and facetBefore({}, heap[l], heap[r])) r else l;
        if (!facetBefore({}, item, heap[worst])) break;
        heap[at] = heap[worst];
        at = worst;
    }
    heap[at] = item;
}

pub fn facetBefore(_: void, a: FacetValue, b: FacetValue) bool {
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

test "of documents that match equally, the page is the first by the rest of the order" {
    const allocator = std.testing.allocator;
    var builder = try segment.Builder.init(allocator, &.{ "name", "town" }, .{});
    defer builder.deinit();
    try builder.setColumns(&.{.{ .name = "rank", .kind = .int }});
    // Forty that match equally, the later the higher the rank.
    for (0..40) |i| {
        var id: [8]u8 = undefined;
        _ = try builder.addWith(try std.fmt.bufPrint(&id, "{d}", .{i}), &.{ "Main Street", "York" }, &.{.{ .int = @intCast(i) }});
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const by_rank = [_]SortBy{ .relevance, .{ .column = .{ .name = "rank", .descending = true } } };
    for ([_][]const u8{ "main street york", "main street", "main" }) |text| {
        for ([_]bool{ false, true }) |count| {
            const got = try run(arena.allocator(), &index, text, .{ .sort = &by_rank, .limit = 3, .count = count, .search = .{ .prefix = false, .typos = 0 } });
            std.testing.expectEqualSlices(u32, &.{ 39, 38, 37 }, got.docs) catch |err| {
                std.debug.print("query: {s}, count {}\n", .{ text, count });
                return err;
            };
            const next = try run(arena.allocator(), &index, text, .{ .sort = &by_rank, .offset = 3, .limit = 2, .count = count, .search = .{ .prefix = false, .typos = 0 } });
            try std.testing.expectEqualSlices(u32, &.{ 36, 35 }, next.docs);
        }
    }
}

test "a page by some rules, a column and the other rules is that of every match in order" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    const vocabulary = [_][]const u8{ "rue", "rued", "ruelle", "ru", "main", "road" };
    for (0..12) |round| {
        var builder = try segment.Builder.init(allocator, &.{ "name", "town" }, .{});
        defer builder.deinit();
        try builder.setColumns(&.{ .{ .name = "rank", .kind = .int }, .{ .name = "size", .kind = .float }, .{ .name = "land", .kind = .keyword } });
        const count = 20 + round * 60;
        for (0..count) |i| {
            var id: [8]u8 = undefined;
            var texts: [2][24]u8 = undefined;
            var values: [2][]const u8 = undefined;
            for (&texts, &values) |*text, *value| {
                const parts = 1 + random.uintLessThan(usize, 3);
                var len: usize = 0;
                for (0..parts) |_| {
                    const word = vocabulary[random.uintLessThan(usize, vocabulary.len)];
                    @memcpy(text[len..][0..word.len], word);
                    text[len + word.len] = ' ';
                    len += word.len + 1;
                }
                value.* = text[0 .. len - 1];
            }
            const none = round % 3 == 1 and random.uintLessThan(u8, 5) == 0;
            _ = try builder.addWith(try std.fmt.bufPrint(&id, "{d}", .{i}), &values, &.{
                if (none) .none else .{ .int = random.uintLessThan(u8, 9) },
                .{ .float = @floatFromInt(random.uintLessThan(u8, 4)) },
                .{ .keyword = if (random.boolean()) "fr" else "be" },
            });
        }
        const bytes = try builder.finish();
        defer allocator.free(bytes);
        var index = try Segment.init(allocator, bytes);
        defer index.deinit(allocator);
        const gone = try allocator.alloc(u64, count / 64 + 1);
        defer allocator.free(gone);
        var gone_count: u32 = 0;
        @memset(gone, 0);
        for (0..count) |i| if (random.uintLessThan(u8, 6) == 0) {
            gone[i / 64] |= @as(u64, 1) << @intCast(i % 64);
            gone_count += 1;
        };
        const rank = SortBy{ .column = .{ .name = "rank", .descending = round % 2 == 0 } };
        const size = SortBy{ .column = .{ .name = "size", .descending = round % 2 == 1 } };
        for (0..6) |rules| for ([_][]const SortBy{ &.{rank}, &.{size}, &.{ size, rank } }) |by| {
            for ([_][]const u8{ "rue", "ru", "r", "main", "ruel", "zzz", "rue main", "main ru", "rue main r", "mian", "raod mian", "ruemain", "rue zzz" }) |text| for ([_][]const u8{ "", "land = fr", "rank > 3" }) |filter_text| for (0..4) |how| {
                var arena_state = std.heap.ArenaAllocator.init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const sorts = try arena.alloc(SortBy, by.len + 2);
                sorts[0] = .{ .relevance_by = @intCast(rules) };
                @memcpy(sorts[1..][0..by.len], by);
                sorts[by.len + 1] = .relevance;
                var options = Options{ .sort = sorts, .count = how & 1 == 0, .newest_first = how & 2 != 0, .filter = try filter_mod.parse(arena, filter_text, null) };
                if (round % 4 == 3) options.deleted = .{ .bits = gone, .count = gone_count };
                // Every match by how well it matches, put in the order asked for by hand.
                options.limit = 5000;
                options.count = true;
                options.sort = &.{};
                const all = try run(arena, &index, text, options);
                options.sort = sorts;
                const places = try arena.alloc(usize, all.docs.len);
                for (places, 0..) |*place, i| place.* = i;
                const ByHand = struct {
                    all: Result,
                    sorts: []const SortBy,
                    index: *const Segment,
                    rules: [5]segment.Rule,
                    newest_first: bool,

                    fn before(self: @This(), a: usize, b: usize) bool {
                        for (self.sorts) |sort| {
                            const column = if (sort == .column) self.index.column(sort.column.name) else null;
                            const x = sortKey(sort, column, self.all.docs[a], self.all.scores[a], self.rules);
                            const y = sortKey(sort, column, self.all.docs[b], self.all.scores[b], self.rules);
                            if (x != y) return x < y;
                        }
                        return (self.all.docs[a] < self.all.docs[b]) != self.newest_first;
                    }
                };
                std.sort.pdq(usize, places, ByHand{ .all = all, .sorts = sorts, .index = &index, .rules = options.search.rules, .newest_first = options.newest_first }, ByHand.before);
                options.count = how & 1 == 0;
                for ([_][2]usize{ .{ 0, 1 }, .{ 0, 10 }, .{ 7, 5 }, .{ 0, 300 } }) |page| {
                    options.offset = page[0];
                    options.limit = page[1];
                    const got = try run(arena, &index, text, options);
                    const from = @min(page[0], all.docs.len);
                    const to = @min(page[0] + page[1], all.docs.len);
                    try std.testing.expectEqual(to - from, got.docs.len);
                    for (places[from..to], got.docs, got.scores) |place, doc, score| {
                        try std.testing.expectEqual(all.docs[place], doc);
                        try std.testing.expectEqual(all.scores[place], score);
                    }
                    if (options.count) try std.testing.expectEqual(all.found, got.found);
                    if (options.count) {
                        options.count_up_to = 5;
                        const some = try run(arena, &index, text, options);
                        options.count_up_to = std.math.maxInt(usize);
                        try std.testing.expectEqualSlices(u32, got.docs, some.docs);
                        try std.testing.expectEqual(@min(all.found, 5), @min(some.found, 5));
                        try std.testing.expect(some.found <= all.found);
                        if (some.found_exact) try std.testing.expectEqual(all.found, some.found);
                    }
                }
            };
        };
    }
}

test "a count is that of every match, whatever is read for it" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var builder = try segment.Builder.init(allocator, &.{ "name", "town" }, .{});
    defer builder.deinit();
    const count = 70_000;
    var name_buf: [32]u8 = undefined;
    for (0..count) |_| {
        // Nearly every document has the word, a few have only a longer one or have it in the town.
        const kind = random.uintLessThan(u16, 1000);
        const name = if (kind < 700) try std.fmt.bufPrint(&name_buf, "{s}rue{s}", .{ if (random.boolean()) "old " else "", if (random.boolean()) " main" else "" }) else if (kind < 704) "ruelle" else "road";
        _ = try builder.add("{}", &.{ name, if (random.uintLessThan(u16, 300) == 0) "rue" else "york" });
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    const gone = try allocator.alloc(u64, count / 64 + 3);
    defer allocator.free(gone);
    for ([_]u32{ 0, 1, 40, 9000 }) |removed| for ([_]u32{ 0, 64, 77 }) |offset| {
        @memset(gone, 0);
        for (0..removed) |_| {
            const at = random.uintLessThan(u32, count) + offset;
            gone[at / 64] |= @as(u64, 1) << @intCast(at % 64);
        }
        var gone_count: u32 = 0;
        for (gone) |word| gone_count += @popCount(word);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const deleted = Deleted{ .bits = gone, .count = gone_count, .offset = offset };
        for ([_][]const u8{ "rue", "ru", "ruelle", "york", "main" }) |text| {
            const every = try run(arena, &index, text, .{ .deleted = deleted, .limit = count });
            const got = try run(arena, &index, text, .{ .deleted = deleted, .limit = 3, .count = true });
            try std.testing.expectEqual(every.docs.len, got.found);
            try std.testing.expect(got.found_exact);
            const some = try run(arena, &index, text, .{ .deleted = deleted, .limit = 3, .count = true, .count_up_to = 1000 });
            try std.testing.expectEqual(@min(every.docs.len, 1000), @min(some.found, 1000));
            try std.testing.expect(some.found <= every.docs.len);
            try std.testing.expectEqualSlices(u32, got.docs, some.docs);
        }
    };
}

test "the nearest documents are the same when another segment has said how far to look" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(29);
    const random = prng.random();
    var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
    defer builder.deinit();
    try builder.setColumns(&.{.{ .name = "at", .kind = .geo }});
    builder.bucket_docs = 16;
    var points: [5000][2]f64 = undefined;
    for (&points) |*point| {
        point.* = switch (random.uintLessThan(u8, 8)) {
            0 => .{ random.float(f64) * 180 - 90, random.float(f64) * 360 - 180 },
            1 => .{ random.float(f64) * 4 - 2, if (random.boolean()) 179 + random.float(f64) else -180 + random.float(f64) },
            2 => .{ 89 + random.float(f64), random.float(f64) * 360 - 180 },
            else => .{ 55 + random.floatNorm(f64), 12 + random.floatNorm(f64) },
        };
        _ = try builder.addWith("{}", &.{"road"}, &.{.{ .geo = point.* }});
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    const column = index.column("at").?;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const centres = [_][2]f64{ .{ 55, 12 }, .{ 0, 180 }, .{ 0, -179.5 }, .{ 90, 0 }, .{ 88, 40 }, .{ -30, -60 }, .{ 0, 0 } };
    for (0..420) |round| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const from = centres[round % centres.len];
        const lat = from[0] * std.math.rad_per_deg;
        const keys = try arena.alloc(u64, points.len);
        for (keys, 0..) |*key, doc| key.* = columns.floatKey(columns.metresFrom(lat, @cos(lat), from[1], column.geo(@intCast(doc)).?));
        // What another segment has: any distance there is here, one more or less, or any at all.
        const chosen = keys[random.uintLessThan(usize, keys.len)];
        const cutoff = switch (round % 4) {
            0 => chosen,
            1 => chosen + 1,
            2 => chosen - 1,
            else => columns.floatKey(random.float(f64) * 21_000_000),
        };
        var want: std.ArrayList(u32) = .empty;
        for (keys, 0..) |key, doc| if (key <= cutoff) try want.append(arena, @intCast(doc));
        std.sort.pdq(u32, want.items, keys, struct {
            fn before(of: []u64, a: u32, b: u32) bool {
                return if (of[a] != of[b]) of[a] < of[b] else a < b;
            }
        }.before);
        const limit = 1 + random.uintLessThan(usize, 30);
        var shared = cutoff;
        const got = try run(arena, &index, "", .{ .sort = &.{.{ .distance = .{ .column = "at", .from = from } }}, .limit = limit, .count = true, .cutoff_key = &shared });
        const near = want.items[0..@min(limit, want.items.len)];
        try std.testing.expectEqualSlices(u32, near, got.docs[0..@min(near.len, got.docs.len)]);
        // Past those only what is farther than the other segment's, if anything.
        for (got.docs[near.len..]) |doc| try std.testing.expect(keys[doc] > cutoff);
        try std.testing.expectEqual(points.len, got.found);
    }
}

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

test "text in the order of a number is read from the buckets, or not" {
    const allocator = std.testing.allocator;
    var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
    defer builder.deinit();
    builder.bucket_docs = 2;
    try builder.setColumns(&.{.{ .name = "rank", .kind = .int }});
    _ = try builder.addWith("0", &.{"low lane"}, &.{.{ .int = 0 }});
    var rank: i64 = 1;
    while (rank <= 30) : (rank += 1) _ = try builder.addWith("m", &.{"main street"}, &.{.{ .int = rank }});
    _ = try builder.addWith("31", &.{"birch lane"}, &.{.{ .int = 50 }});
    _ = try builder.addWith("32", &.{"birck lane"}, &.{.{ .int = 60 }});
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const up = [_]SortBy{.{ .column = .{ .name = "rank" } }};
    const down = [_]SortBy{.{ .column = .{ .name = "rank", .descending = true } }};

    // A common word: the first few are found without reading the rest.
    const lowest = try run(arena, &index, "main", .{ .sort = &up, .limit = 3 });
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, lowest.docs);
    try std.testing.expect(!lowest.found_exact);
    const highest = try run(arena, &index, "main", .{ .sort = &down, .limit = 3 });
    try std.testing.expectEqualSlices(u32, &.{ 30, 29, 28 }, highest.docs);
    // Told not to, it reads every match and gives the same.
    const counted = try run(arena, &index, "main", .{ .sort = &up, .limit = 3, .read_ahead = 0 });
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, counted.docs);
    try std.testing.expect(counted.found_exact);
    try std.testing.expectEqual(@as(usize, 30), counted.found);

    // Too few match as typed, so one with a typo belongs there too.
    const with_typo = try run(arena, &index, "birch", .{ .sort = &down, .limit = 5, .search = .{ .prefix = false, .typos_below = 3 } });
    try std.testing.expectEqualSlices(u32, &.{ 32, 31 }, with_typo.docs);
    // Enough match as typed, so it does not.
    const as_typed = try run(arena, &index, "birch", .{ .sort = &down, .limit = 5, .search = .{ .prefix = false } });
    try std.testing.expectEqualSlices(u32, &.{31}, as_typed.docs);

    // Given up before the second is found, the page is still whole.
    const far_apart = try run(arena, &index, "lane", .{ .sort = &up, .limit = 2, .read_ahead = 2, .search = .{ .prefix = false } });
    try std.testing.expectEqualSlices(u32, &.{ 0, 31 }, far_apart.docs);
}

test "newest_first fast paths match single-word, prefix, two-word, geo, and column tie-breaks" {
    const allocator = std.testing.allocator;
    var builder = try segment.Builder.init(allocator, &.{ "name", "city" }, .{});
    defer builder.deinit();
    try builder.setColumns(&.{
        .{ .name = "rank", .kind = .int },
        .{ .name = "country", .kind = .keyword },
        .{ .name = "loc", .kind = .geo },
    });
    const total_docs: u32 = 3000;
    var i: u32 = 0;
    while (i < total_docs) : (i += 1) {
        const name = switch (i % 6) {
            0 => "rue de rivoli",
            1 => "rue du louvre",
            2 => "route nationale",
            3 => "river road",
            4 => "avenue victor",
            else => "main street",
        };
        const city = if (i % 2 == 0) "paris" else "lyon";
        const country = if (i % 3 == 0) "FR" else "DE";
        const loc: [2]f64 = if (i % 10 == 0) .{ 48.8566, 2.3522 } else .{ 52.5200, 13.4050 };
        _ = try builder.addWith("d", &.{ name, city }, &.{
            .{ .int = 100 }, // All equal rank to test tie-breaking.
            .{ .keyword = country },
            .{ .geo = loc },
        });
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Dense single word ("rue") -> hits prevBlock fast path (docs 2995, 2994, 2989, 2988...).
    const single = try run(arena, &index, "rue", .{ .limit = 4, .count = true, .newest_first = true });
    try std.testing.expectEqual(@as(usize, 1000), single.found);
    try std.testing.expectEqualSlices(u32, &.{ 2995, 2994, 2989, 2988 }, single.docs);

    // 2. One-letter prefix ("r") -> hits reverse-window fast path (i % 6 in {0,1,2,3}).
    const pref = try run(arena, &index, "r", .{ .limit = 4, .count = true, .newest_first = true });
    try std.testing.expectEqual(@as(usize, 2000), pref.found);
    try std.testing.expectEqualSlices(u32, &.{ 2997, 2996, 2995, 2994 }, pref.docs);

    // 3. Two-word query ("rue d") -> hits twoWords reverse-window fast path (i % 6 in {0,1}).
    const two = try run(arena, &index, "rue d", .{ .limit = 4, .count = true, .newest_first = true });
    try std.testing.expectEqual(@as(usize, 1000), two.found);
    try std.testing.expectEqualSlices(u32, &.{ 2995, 2994, 2989, 2988 }, two.docs);

    // 4. Empty query + geo_radius -> hits everyDocumentCounted newest_first ring buffer (i % 10 == 0).
    const geo_expr = try filter_mod.parse(arena, "geo_radius(loc, 48.8566, 2.3522, 15000)", null);
    const geo = try run(arena, &index, "", .{
        .filter = geo_expr,
        .limit = 4,
        .count = true,
        .newest_first = true,
    });
    try std.testing.expectEqual(@as(usize, 300), geo.found);
    try std.testing.expectEqualSlices(u32, &.{ 2990, 2980, 2970, 2960 }, geo.docs);

    // 5. Single-column sort with equal keys -> breaks ties newest-first on single segment.
    const by_rank = [_]SortBy{.{ .column = .{ .name = "rank", .descending = true } }};
    const sorted = try run(arena, &index, "rue", .{ .sort = &by_rank, .limit = 4, .count = true, .newest_first = true });
    try std.testing.expectEqual(@as(usize, 1000), sorted.found);
    try std.testing.expectEqualSlices(u32, &.{ 2995, 2994, 2989, 2988 }, sorted.docs);
}

test "documents near a point are the same by bucket as one by one" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(23);
    const random = prng.random();
    const specs = [_]columns.Spec{.{ .name = "at", .kind = .geo }};
    var builder = try segment.Builder.init(allocator, &.{"name"}, .{});
    defer builder.deinit();
    try builder.setColumns(&specs);
    builder.bucket_docs = 32;
    const count = 6000;
    const points = try allocator.alloc(?[2]f64, count);
    defer allocator.free(points);
    for (points) |*point| {
        point.* = switch (random.uintLessThan(u8, 10)) {
            0 => null,
            1 => .{ random.float(f64) * 180 - 90, random.float(f64) * 360 - 180 },
            2 => .{ random.float(f64) * 4 - 2, if (random.boolean()) 179 + random.float(f64) else -180 + random.float(f64) },
            3 => .{ 89 + random.float(f64), random.float(f64) * 360 - 180 },
            else => .{ 55 + random.floatNorm(f64), 12 + random.floatNorm(f64) },
        };
        _ = try builder.addWith("{}", &.{"road"}, &.{if (point.*) |p| .{ .geo = p } else .none});
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var index = try Segment.init(allocator, bytes);
    defer index.deinit(allocator);

    const removed = try allocator.alloc(u64, count / 64 + 2);
    defer allocator.free(removed);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const centres = [_][2]f64{ .{ 55, 12 }, .{ 0, 180 }, .{ 0, -179.5 }, .{ 90, 0 }, .{ 88, 40 }, .{ -30, -60 } };
    for (0..240) |round| {
        const centre = centres[round % centres.len];
        const metres = switch (round / centres.len % 5) {
            0 => 0,
            1 => random.float(f64) * 1000,
            2 => random.float(f64) * 100_000,
            3 => random.float(f64) * 2_000_000,
            else => random.float(f64) * 21_000_000,
        };
        const offset: u32 = @intCast(round % 3 * 17);
        @memset(removed, 0);
        var removed_count: u32 = 0;
        if (round % 2 == 1) for (0..count) |doc| {
            if (random.uintLessThan(u8, 4) != 0) continue;
            removed[(doc + offset) / 64] |= @as(u64, 1) << @intCast((doc + offset) % 64);
            removed_count += 1;
        };
        const deleted = Deleted{ .bits = removed, .count = removed_count, .offset = offset };

        const text = try std.fmt.allocPrint(arena, "geo_radius(at, {d}, {d}, {d})", .{ centre[0], centre[1], metres });
        const expr = try filter_mod.parse(arena, text, null);
        const compiled = try filter_mod.Filter.init(arena, expr, &index);
        var want: std.ArrayList(u32) = .empty;
        for (0..count) |doc| {
            if (deleted.has(@intCast(doc)) or !compiled.passes(@intCast(doc))) continue;
            try want.append(arena, @intCast(doc));
        }
        const got = try run(arena, &index, "", .{ .filter = expr, .deleted = deleted, .limit = count, .count = true });
        try std.testing.expectEqualSlices(u32, want.items, got.docs);
        const page = try run(arena, &index, "", .{ .filter = expr, .deleted = deleted, .limit = 7, .count = true });
        try std.testing.expectEqualSlices(u32, want.items[0..@min(7, want.items.len)], page.docs);
        try std.testing.expectEqual(want.items.len, page.found);
        try std.testing.expect(page.found_exact);
        const newest = try run(arena, &index, "", .{ .filter = expr, .deleted = deleted, .limit = 7, .count = true, .newest_first = true });
        std.mem.reverse(u32, want.items);
        try std.testing.expectEqualSlices(u32, want.items[0..@min(7, want.items.len)], newest.docs);
        try std.testing.expectEqual(want.items.len, newest.found);
    }
}
