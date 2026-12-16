//! Deterministic fuzzing: `zig build fuzz -Dfuzz-iterations=N -Dfuzz-seed=S`. Same seed, same
//! cases, so a failure in CI reproduces locally. One block per parser or entry point.
const std = @import("std");
const search = @import("search");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const iterations = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 10_000;
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0x5eed_5eed;

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    try fuzzTokenizer(random, iterations);
    try fuzzPostings(init.gpa, random, iterations / 20 + 1);
    try fuzzFst(init.gpa, random, iterations / 50 + 1);
    try fuzzSegment(init.gpa, random, iterations / 100 + 1);

    std.debug.print("fuzz: {d} cases, seed {d}, ok\n", .{ iterations, seed });
}

/// Any bytes at all must tokenize without a crash, and every token must be valid UTF-8, inside
/// the length limit, in order, and point at a real range of the input.
fn fuzzTokenizer(random: std.Random, iterations: usize) !void {
    const analysis = search.analysis;
    var input: [512]u8 = undefined;
    var buf: [analysis.max_token_len]u8 = undefined;
    // Bytes that make interesting UTF-8: ASCII, lead bytes, continuation bytes and invalid ones.
    const alphabet = "aZ09 -'.,\t\n\xC3\xA9\xC5\x81\xE6\x9D\xB1\xF0\x9F\x98\x80\xCC\x81\xFF\xC0\xED\xA0\x80\xEF\xBC\xA1";

    for (0..iterations) |_| {
        const len = random.uintLessThan(usize, input.len + 1);
        if (random.boolean()) {
            random.bytes(input[0..len]);
        } else {
            for (input[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }
        const config = analysis.Config{
            .split = if (random.boolean()) .punctuation else .whitespace,
            .separators = if (random.boolean()) "-." else "",
            .index_symbols = if (random.boolean()) "'" else "",
        };
        var tokenizer = analysis.Tokenizer.init(input[0..len], config);
        var position: u32 = 0;
        var last_end: u32 = 0;
        while (tokenizer.next(&buf)) |token| : (position += 1) {
            if (token.text.len == 0 or token.text.len > analysis.max_token_len) return error.FuzzTokenLength;
            if (!std.unicode.utf8ValidateSlice(token.text)) return error.FuzzTokenNotUtf8;
            if (token.position != position) return error.FuzzTokenPosition;
            if (token.start < last_end or token.end <= token.start or token.end > len) return error.FuzzTokenRange;
            last_end = token.end;
        }
    }
}

/// A posting list must give back exactly the ids it was built from, whatever mix of `next` and
/// `advance` reads it.
fn fuzzPostings(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const postings = search.postings;
    var docs: std.ArrayList(u32) = .empty;
    defer docs.deinit(allocator);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);

    for (0..iterations) |_| {
        docs.clearRetainingCapacity();
        encoded.clearRetainingCapacity();
        const n = random.uintLessThan(usize, 700);
        const max_gap = @as(u32, 1) << random.uintLessThan(u5, 21);
        var doc: u32 = random.uintLessThan(u32, 3);
        for (0..n) |_| {
            try docs.append(allocator, doc);
            doc += 1 + random.uintLessThan(u32, max_gap);
        }
        try postings.encode(allocator, docs.items, &encoded);

        var it = postings.Iterator.init(encoded.items);
        if (it.len() != n) return error.FuzzPostingsLength;
        // `current` is the index of the document the iterator is on, once it has started.
        var current: usize = 0;
        var started = false;
        while (true) {
            var got: u32 = undefined;
            if (random.uintLessThan(u8, 3) == 0 and current < n) {
                // Aim somewhere ahead: on an id, just before one, or far past the end. A target
                // at or before the current document must leave the iterator where it is.
                const index = @min(current + random.uintLessThan(usize, 300), n - 1);
                const far: u32 = if (random.uintLessThan(u8, 16) == 0) max_gap * 400 else 0;
                const target = (docs.items[index] -| random.uintLessThan(u32, 2)) + far;
                got = it.advance(target);
                while (current < n and docs.items[current] < target) current += 1;
            } else {
                got = it.next();
                if (started) current += 1;
            }
            started = true;
            const want = if (current < n) docs.items[current] else postings.no_more;
            if (got != want) return error.FuzzPostingsMismatch;
            if (current >= n) break;
        }
    }
}

/// A transducer must agree with a sorted list of the same keys: on every lookup, on iteration
/// order, and on what a prefix search returns.
fn fuzzFst(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const fst_mod = search.fst;
    const Pair = struct {
        key: []const u8,
        value: u64,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        // A small alphabet makes shared prefixes and suffixes common.
        const alphabet_len = 1 + random.uintLessThan(usize, 5);
        const wanted = random.uintLessThan(usize, 400);
        var pairs: std.ArrayList(Pair) = .empty;
        for (0..wanted) |_| {
            const len = random.uintLessThan(usize, 9);
            const key = try arena.alloc(u8, len);
            for (key) |*byte| byte.* = 'a' + @as(u8, @intCast(random.uintLessThan(usize, alphabet_len)));
            const value: u64 = switch (random.uintLessThan(u8, 4)) {
                0 => 0,
                1 => random.uintLessThan(u64, 300),
                2 => random.int(u32),
                else => random.int(u64) >> 1,
            };
            try pairs.append(arena, .{ .key = key, .value = value });
        }
        std.mem.sort(Pair, pairs.items, {}, Pair.lessThan);
        // Drop duplicate keys.
        var unique: std.ArrayList(Pair) = .empty;
        for (pairs.items) |pair| {
            if (unique.items.len > 0 and std.mem.eql(u8, unique.items[unique.items.len - 1].key, pair.key)) continue;
            try unique.append(arena, pair);
        }

        var builder = try fst_mod.Builder.init(arena, .{ .registry_cells = @as(usize, 1) << random.uintLessThan(u6, 10) });
        for (unique.items) |pair| try builder.insert(pair.key, pair.value);
        const bytes = try builder.finish();
        const fst = try fst_mod.Fst.init(bytes);

        if (fst.len != unique.items.len) return error.FuzzFstLength;
        for (unique.items) |pair| {
            if (fst.get(pair.key) != pair.value) return error.FuzzFstGet;
        }
        var it = fst.iterator();
        for (unique.items) |pair| {
            const entry = it.next() orelse return error.FuzzFstIterationShort;
            if (!std.mem.eql(u8, entry.key, pair.key) or entry.value != pair.value) return error.FuzzFstIteration;
        }
        if (it.next() != null) return error.FuzzFstIterationLong;

        var probe: [10]u8 = undefined;
        for (0..40) |_| {
            const len = random.uintLessThan(usize, probe.len);
            for (probe[0..len]) |*byte| byte.* = 'a' + @as(u8, @intCast(random.uintLessThan(usize, alphabet_len + 1)));
            const key = probe[0..len];

            var expected: ?u64 = null;
            for (unique.items) |pair| {
                if (std.mem.eql(u8, pair.key, key)) expected = pair.value;
            }
            if (fst.get(key) != expected) return error.FuzzFstMissing;

            const automaton = fst_mod.Prefix{ .prefix = key };
            var matches = fst.search(&automaton);
            for (unique.items) |pair| {
                if (!std.mem.startsWith(u8, pair.key, key)) continue;
                const entry = matches.next() orelse return error.FuzzFstPrefixShort;
                if (!std.mem.eql(u8, entry.key, pair.key) or entry.value != pair.value) return error.FuzzFstPrefix;
            }
            if (matches.next() != null) return error.FuzzFstPrefixLong;
        }
    }
}

/// A segment search must return exactly the documents, in exactly the order and with exactly
/// the scores, that the ranking rules give when worked out the slow way: every document against
/// every query word, with edit distances from a full table.
fn fuzzSegment(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const segment_mod = search.segment;
    // Words that are prefixes of one another and near misses of one another, so that prefix
    // search and typo search both have something to get wrong.
    const vocabulary = [_][]const u8{
        "m",            "ma",          "main",   "maine", "mainz", "mann", "st",    "street", "streat",
        "strasse",      "rue",         "ruelle", "de",    "la",    "park", "paris", "pariz",  "berlin",
        "b",            "oak",         "oaks",   "1",     "12",    "123",
        "мир",
        "мира",
        "hauptstrasse", "hauptstrase",
    };
    // Asked for but never indexed.
    const misspelt = [_][]const u8{ "mian", "stret", "berlni", "haupstrase", "мор", "strassee", "pa", "zzzz", "treet", "ztreet", "auptstrasse", "amin", "мира", "ерлин" };
    const field_names = [_][]const u8{ "name", "city" };
    const max_words = 4;
    const Doc = struct {
        words: [field_names.len][max_words]u8,
        counts: [field_names.len]u8,
        /// Where each word is, counting 9 from the last word of one value to the first of the next.
        positions: [field_names.len][max_words]u32,
        /// 0 when the word is a whole value, 1 at one end of a value, 2 in the middle.
        edges: [field_names.len][max_words]u8,
    };
    const Ranked = struct {
        key: u64,
        doc: u32,
        score: segment_mod.Score,

        fn before(_: void, a: @This(), b: @This()) bool {
            return if (a.key != b.key) a.key < b.key else a.doc < b.doc;
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const docs = try arena.alloc(Doc, random.uintLessThan(usize, 300));
        var builder = try segment_mod.Builder.init(arena, &field_names, .{});
        var text: std.ArrayList(u8) = .empty;
        for (docs) |*doc| {
            var values: [field_names.len][]const u8 = undefined;
            for (&values, 0..) |*value, f| {
                doc.counts[f] = random.uintLessThan(u8, max_words + 1);
                text.clearRetainingCapacity();
                var position: u32 = 0;
                var starts = true;
                for (doc.words[f][0..doc.counts[f]], 0..) |*word, i| {
                    word.* = random.uintLessThan(u8, vocabulary.len);
                    try text.appendSlice(arena, vocabulary[word.*]);
                    // A field holds several values, one to a line.
                    const ends = i + 1 == doc.counts[f] or random.uintLessThan(u8, 4) == 0;
                    try text.appendSlice(arena, if (ends) " \n" else " ");
                    doc.positions[f][i] = position;
                    doc.edges[f][i] = 2 - @as(u8, @intFromBool(starts)) - @intFromBool(ends);
                    position += if (ends) 9 else 1;
                    starts = ends;
                }
                value.* = try arena.dupe(u8, text.items);
            }
            _ = try builder.add("", &values);
        }
        const bytes = try builder.finish();
        var segment = try segment_mod.Segment.init(arena, bytes);

        for (0..30) |_| {
            var query_words: [3][]const u8 = undefined;
            const n = 1 + random.uintLessThan(usize, query_words.len);
            text.clearRetainingCapacity();
            for (query_words[0..n]) |*word| {
                const pick = random.uintLessThan(usize, vocabulary.len + misspelt.len);
                word.* = if (pick < vocabulary.len) vocabulary[pick] else misspelt[pick - vocabulary.len];
                try text.appendSlice(arena, word.*);
                try text.append(arena, ' ');
            }
            // The searched fields, most important first, as indexes into `field_names`.
            const orders = [_][]const u8{ &.{ 0, 1 }, &.{ 1, 0 }, &.{0}, &.{1} };
            const order = orders[random.uintLessThan(usize, orders.len)];
            var names: [field_names.len][]const u8 = undefined;
            for (order, 0..) |f, rank| names[rank] = field_names[f];
            const options = segment_mod.SearchOptions{
                .prefix = random.boolean(),
                .typos = random.uintLessThan(u8, 3),
                .limit = 1 + random.uintLessThan(usize, 50),
                .typos_below = ([_]usize{ 1, 3, std.math.maxInt(usize) })[random.uintLessThan(usize, 3)],
                .drop_words = random.uintLessThan(u8, 4) != 0,
                .fields = names[0..order.len],
            };

            const result = try segment.search(arena, text.items, options);

            // With nothing for every word, the query is asked again without its last word.
            var kept = n;
            var ranked: std.ArrayList(Ranked) = .empty;
            while (true) {
                ranked.clearRetainingCapacity();
                for (docs, 0..) |doc, id| {
                    // For each word and searched field: the positions of its best matches
                    // there, and whether one of them is exact.
                    var fewest: [3]u8 = undefined;
                    var positions: [3][field_names.len][max_words]u32 = undefined;
                    var found: [3][field_names.len]usize = undefined;
                    // For each word, its best match: whether it is exact, then how it sits in
                    // its value, then the field.
                    var place: [3]u32 = undefined;
                    var matches = true;
                    for (query_words[0..kept], 0..) |word, w| {
                        const as_prefix = options.prefix and w == n - 1;
                        const allowed = slowAllowed(word, options);
                        fewest[w] = 255;
                        for (order) |f| {
                            for (doc.words[f][0..doc.counts[f]]) |have| {
                                const distance = slowDistance(word, vocabulary[have], as_prefix);
                                if (distance <= allowed) fewest[w] = @min(fewest[w], distance);
                            }
                        }
                        if (fewest[w] == 255) {
                            matches = false;
                            break;
                        }
                        place[w] = std.math.maxInt(u32);
                        for (order, 0..) |f, rank| {
                            found[w][rank] = 0;
                            for (doc.words[f][0..doc.counts[f]], 0..) |have, i| {
                                if (slowDistance(word, vocabulary[have], as_prefix) != fewest[w]) continue;
                                positions[w][rank][found[w][rank]] = doc.positions[f][i];
                                found[w][rank] += 1;
                                const inexact = !std.mem.eql(u8, word, vocabulary[have]);
                                place[w] = @min(place[w], @as(u32, @intFromBool(inexact)) << 16 | @as(u32, doc.edges[f][i]) << 8 | @as(u32, @intCast(rank)));
                            }
                        }
                    }
                    if (!matches) continue;

                    var score = segment_mod.Score{ .missing = @intCast(n - kept), .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 };
                    for (0..kept) |w| {
                        score.typos += fewest[w];
                        score.inexact += @intCast(place[w] >> 16);
                        score.edges += @intCast(place[w] >> 8 & 0xFF);
                        score.attribute += @intCast(place[w] & 0xFF);
                    }
                    for (1..kept) |w| {
                        var closest: u32 = 8;
                        for (0..order.len) |rank| {
                            for (positions[w - 1][rank][0..found[w - 1][rank]]) |a| {
                                for (positions[w][rank][0..found[w][rank]]) |b| {
                                    closest = @min(closest, if (b > a) b - a else a - b + 1);
                                }
                            }
                        }
                        score.proximity += @intCast(closest);
                    }
                    try ranked.append(arena, .{ .key = score.key(), .doc = @intCast(id), .score = score });
                }
                if (ranked.items.len > 0 or kept == 1 or !options.drop_words) break;
                kept -= 1;
            }
            std.mem.sort(Ranked, ranked.items, {}, Ranked.before);
            // Matches without typos sort first. With enough of them, the others are not wanted.
            var as_typed: usize = 0;
            while (as_typed < ranked.items.len and ranked.items[as_typed].score.typos == 0) as_typed += 1;
            if (as_typed >= options.typos_below) ranked.items.len = as_typed;

            const expected = ranked.items[0..@min(ranked.items.len, options.limit)];
            if (result.docs.len != expected.len) return error.FuzzSegmentCount;
            for (expected, result.docs, result.scores) |want, doc, score| {
                if (want.doc != doc) return error.FuzzSegmentOrder;
                if (want.key != score.key()) return error.FuzzSegmentScore;
            }
            if (result.exhaustive and ranked.items.len > options.limit) return error.FuzzSegmentExhaustive;
        }
    }
}

fn slowChars(text: []const u8, out: *[64]u21) []const u21 {
    var len: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| {
        out[len] = cp;
        len += 1;
    }
    return out[0..len];
}

fn slowAllowed(word: []const u8, options: search.segment.SearchOptions) u8 {
    var buf: [64]u21 = undefined;
    const chars = slowChars(word, &buf).len;
    if (chars >= options.min_len_two_typos) return @min(options.typos, 2);
    if (chars >= options.min_len_one_typo) return @min(options.typos, 1);
    return 0;
}

/// Typos between a query word and a term, from the full table: one for each character
/// inserted, removed or replaced, or pair of neighbours swapped, and one more when the two
/// start differently. With `prefix`, the fewest between the word and any start of the term.
fn slowDistance(word_text: []const u8, term_text: []const u8, prefix: bool) u8 {
    var word_buf: [64]u21 = undefined;
    var term_buf: [64]u21 = undefined;
    const word = slowChars(word_text, &word_buf);
    const term = slowChars(term_text, &term_buf);
    var table: [65][65]u8 = undefined;
    for (0..word.len + 1) |i| table[i][0] = @intCast(i);
    for (0..term.len + 1) |j| table[0][j] = @intCast(j);
    for (1..word.len + 1) |i| {
        for (1..term.len + 1) |j| {
            var cell = table[i - 1][j - 1] + @intFromBool(word[i - 1] != term[j - 1]);
            cell = @min(cell, table[i - 1][j] + 1);
            cell = @min(cell, table[i][j - 1] + 1);
            if (i > 1 and j > 1 and word[i - 1] == term[j - 2] and word[i - 2] == term[j - 1]) {
                cell = @min(cell, table[i - 2][j - 2] + 1);
            }
            table[i][j] = cell;
        }
    }
    // A term that starts with another character than the word costs one typo more.
    const penalty: u8 = @intFromBool(word.len > 0 and term.len > 0 and word[0] != term[0]);
    if (!prefix) return table[word.len][term.len] + penalty;
    var fewest: u8 = 255;
    for (0..term.len + 1) |j| fewest = @min(fewest, table[word.len][j]);
    return fewest + penalty;
}
