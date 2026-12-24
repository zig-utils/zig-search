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
    try fuzzFilterRaw(init.gpa, random, iterations);
    try fuzzPostings(init.gpa, random, iterations / 20 + 1);
    try fuzzFst(init.gpa, random, iterations / 50 + 1);
    try fuzzLz4(init.gpa, random, iterations / 20 + 1);
    try fuzzSegment(init.gpa, random, iterations / 100 + 1);
    try fuzzMerge(init.gpa, random, iterations / 100 + 1);
    try fuzzDocument(init.gpa, random, iterations);
    try fuzzCollection(init.gpa, init.io, random, iterations / 400 + 1);
    try fuzzPower(init.gpa, init.io, random, iterations / 100 + 1);
    try fuzzVector(init.gpa, random, iterations / 200 + 1);
    try fuzzRaft(init.gpa, init.io, random, iterations / 500 + 1);
    try fuzzQuerySyntaxAndBm25(init.gpa, random, iterations / 100 + 1);

    std.debug.print("fuzz: {d} cases, seed {d}, ok\n", .{ iterations, seed });
}

/// Whatever is packed must come back, and bytes that are no packed block must be refused
/// without a crash.
fn fuzzLz4(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const lz4 = search.lz4;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    var packed_bytes: std.ArrayList(u8) = .empty;
    defer packed_bytes.deinit(allocator);
    var back: std.ArrayList(u8) = .empty;
    defer back.deinit(allocator);
    for (0..iterations) |_| {
        input.clearRetainingCapacity();
        // Pieces of random bytes, of bytes from a few, and of what came before.
        const pieces = random.uintLessThan(usize, 12);
        const letters = 1 + random.uintLessThan(u8, 6);
        for (0..pieces) |_| {
            const len = random.uintLessThan(usize, 400);
            switch (random.uintLessThan(u8, 3)) {
                0 => for (0..len) |_| try input.append(allocator, random.int(u8)),
                1 => for (0..len) |_| try input.append(allocator, 'a' + random.uintLessThan(u8, letters)),
                else => if (input.items.len > 0) {
                    const from = random.uintLessThan(usize, input.items.len);
                    for (0..len) |i| try input.append(allocator, input.items[from + i % (input.items.len - from)]);
                },
            }
        }
        packed_bytes.clearRetainingCapacity();
        try lz4.compress(allocator, input.items, &packed_bytes);
        try back.resize(allocator, input.items.len);
        try lz4.decompress(packed_bytes.items, back.items);
        if (!std.mem.eql(u8, input.items, back.items)) return error.FuzzLz4RoundTrip;

        // Damaged, or unpacked to the wrong length: an error or other bytes, never a crash.
        if (packed_bytes.items.len > 0) {
            for (0..1 + random.uintLessThan(usize, 3)) |_| {
                packed_bytes.items[random.uintLessThan(usize, packed_bytes.items.len)] = random.int(u8);
            }
        }
        lz4.decompress(packed_bytes.items, back.items) catch {};
        try back.resize(allocator, random.uintLessThan(usize, 2 * input.items.len + 2));
        lz4.decompress(packed_bytes.items, back.items) catch {};
    }
}

/// Any bytes at all must tokenize without a crash, and every token must be valid UTF-8, inside
/// the length limit, in order, and point at a real range of the input.
fn fuzzTokenizer(random: std.Random, iterations: usize) !void {
    const analysis = search.analysis;
    var input: [512]u8 = undefined;
    var buf: [analysis.max_token_len]u8 = undefined;
    // Bytes that make interesting UTF-8: ASCII, lead bytes, continuation bytes and invalid ones.
    const alphabet = "aZ09 -'.,\t\n\xC3\xA9\xC5\x81\xE6\x9D\xB1\xF0\x9F\x98\x80\xCC\x81\xFF\xC0\xED\xA0\x80\xEF\xBC\xA1";

    const stems = [_]search.stemmer.Language{ .none, .english, .french, .german, .spanish, .italian, .portuguese, .dutch, .french_1, .spanish_1, .portuguese_1 };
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
            .stem = stems[random.uintLessThan(usize, stems.len)],
            .cjk_bigrams = random.boolean(),
        };
        var tokenizer = analysis.Tokenizer.init(input[0..len], config);
        var position: u32 = 0;
        var last_start: u32 = 0;
        while (tokenizer.next(&buf)) |token| : (position += 1) {
            if (token.text.len == 0 or token.text.len > analysis.max_token_len) return error.FuzzTokenLength;
            if (!std.unicode.utf8ValidateSlice(token.text)) return error.FuzzTokenNotUtf8;
            if (token.position != position) return error.FuzzTokenPosition;
            if (token.start < last_start or token.end <= token.start or token.end > len) return error.FuzzTokenRange;
            last_start = token.start;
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
const segment_mod = search.segment;
const fuzz_fields = [_][]const u8{ "name", "city" };
/// Most words in one field of a fuzzed document.
const fuzz_field_words = 4;
/// Most words in a fuzzed query, after one of them has been split in two.
const fuzz_query_words = 4;

// Words that are prefixes of one another, near misses of one another, and halves of one another,
// so that prefix search, typo search and split words all have something to get wrong.
const fuzz_vocabulary = [_][]const u8{
    "m",            "ma",          "main",   "maine", "mainz", "mann", "st",    "street", "streat",
    "strasse",      "rue",         "ruelle", "de",    "la",    "park", "paris", "pariz",  "berlin",
    "b",            "oak",         "oaks",   "1",     "12",    "123",  "haupt", "in",     "s",
    "мир",
    "мира",
    "hauptstrasse", "hauptstrase",
};
// Asked for but never indexed.
const fuzz_misspelt = [_][]const u8{ "mian", "stret", "berlni", "haupstrase", "мор", "strassee", "pa", "zzzz", "treet", "ztreet", "auptstrasse", "amin", "мира", "ерлин", "parkstreet", "ruede", "mainst" };

/// When set, the slow search goes as if only these documents were in the index.
var fuzz_allowed: ?[]const bool = null;

const FuzzDoc = struct {
    words: [fuzz_fields.len][fuzz_field_words]u8,
    counts: [fuzz_fields.len]u8,
    /// Where each word is, with a gap between the last word of one value and the first of the next.
    positions: [fuzz_fields.len][fuzz_field_words]u32,
    /// 0 when the word is a whole value, 1 at one end of a value, 2 in the middle.
    edges: [fuzz_fields.len][fuzz_field_words]u8,
};

const Ranked = struct {
    key: u64,
    doc: u32,
    score: segment_mod.Score,

    fn before(_: void, a: Ranked, b: Ranked) bool {
        return if (a.key != b.key) a.key < b.key else a.doc < b.doc;
    }
};

/// Appends every document that has all of `words`, scored the slow and obvious way. `order` is
/// the searched fields, most important first. `more_typos` is charged to each.
fn slowMatches(
    arena: std.mem.Allocator,
    docs: []const FuzzDoc,
    order: []const u8,
    words: []const []const u8,
    last_is_prefix: bool,
    options: segment_mod.SearchOptions,
    with_typos: bool,
    more_typos: u8,
    out: *std.ArrayList(Ranked),
) !void {
    const n = words.len;
    for (docs, 0..) |doc, id| {
        if (fuzz_allowed) |allowed| {
            if (!allowed[id]) continue;
        }
        // For each word and searched field: the positions of its best matches there.
        var fewest: [fuzz_query_words]u8 = undefined;
        var positions: [fuzz_query_words][fuzz_fields.len][fuzz_field_words]u32 = undefined;
        var found: [fuzz_query_words][fuzz_fields.len]usize = undefined;
        // For each word, its best match by the rules.
        var place: [fuzz_query_words]u64 = undefined;
        var placed: [fuzz_query_words]segment_mod.Score = undefined;
        var matches = true;
        for (words, 0..) |word, w| {
            const as_prefix = last_is_prefix and w == n - 1;
            const allowed = if (with_typos) slowAllowed(word, options) else 0;
            fewest[w] = 255;
            for (order) |f| {
                for (doc.words[f][0..doc.counts[f]]) |have| {
                    const distance = slowDistance(word, fuzz_vocabulary[have], as_prefix);
                    if (distance <= allowed) fewest[w] = @min(fewest[w], distance);
                }
            }
            if (fewest[w] == 255) {
                matches = false;
                break;
            }
            place[w] = std.math.maxInt(u64);
            for (order, 0..) |f, rank| {
                found[w][rank] = 0;
                for (doc.words[f][0..doc.counts[f]], 0..) |have, i| {
                    if (slowDistance(word, fuzz_vocabulary[have], as_prefix) != fewest[w]) continue;
                    positions[w][rank][found[w][rank]] = doc.positions[f][i];
                    found[w][rank] += 1;
                    const alone = segment_mod.Score{
                        .typos = 0,
                        .proximity = 0,
                        .inexact = @intFromBool(!std.mem.eql(u8, word, fuzz_vocabulary[have])),
                        .edges = doc.edges[f][i],
                        .attribute = @intCast(rank),
                    };
                    if (alone.keyBy(options.rules) < place[w]) {
                        place[w] = alone.keyBy(options.rules);
                        placed[w] = alone;
                    }
                }
            }
        }
        if (!matches) continue;

        var score = segment_mod.Score{ .typos = more_typos, .proximity = 0, .attribute = 0, .inexact = 0 };
        for (0..n) |w| {
            score.typos += fewest[w];
            score.inexact += placed[w].inexact;
            score.edges += placed[w].edges;
            score.attribute += placed[w].attribute;
            // A word that is in the query again needs another place in the document.
            var repeat: usize = 0;
            const still_typing = last_is_prefix and w == n - 1;
            for (words[0..w]) |earlier| {
                repeat += @intFromBool(if (still_typing) std.mem.startsWith(u8, earlier, words[w]) else std.mem.eql(u8, earlier, words[w]));
            }
            var places: usize = 0;
            for (0..order.len) |rank| places += found[w][rank];
            if (repeat > 0 and places <= repeat) score.missing += 1;
        }
        for (1..n) |w| {
            var closest: u32 = segment_mod.max_pair_distance;
            for (0..order.len) |rank| {
                for (positions[w - 1][rank][0..found[w - 1][rank]]) |a| {
                    for (positions[w][rank][0..found[w][rank]]) |b| {
                        if (a == b) continue;
                        closest = @min(closest, if (b > a) b - a else a - b + 1);
                    }
                }
            }
            score.proximity += @intCast(closest);
        }
        try out.append(arena, .{ .key = score.keyBy(options.rules), .doc = @intCast(id), .score = score });
    }
}

/// Everything a search for `words` should return, best first, if `limit` were `options.limit`
/// for deciding whether typos are looked for and without end for how many come back.
fn slowSearch(
    arena: std.mem.Allocator,
    docs: []const FuzzDoc,
    order: []const u8,
    words: []const []const u8,
    last_is_prefix: bool,
    options: segment_mod.SearchOptions,
) !std.ArrayList(Ranked) {
    var typed: std.ArrayList(Ranked) = .empty;
    try slowMatches(arena, docs, order, words, last_is_prefix, options, false, 0, &typed);
    std.mem.sort(Ranked, typed.items, {}, Ranked.before);
    if (typed.items.len >= options.typos_below) return typed;

    var all: std.ArrayList(Ranked) = .empty;
    try slowMatches(arena, docs, order, words, last_is_prefix, options, true, 0, &all);
    if (options.split_join) {
        const n = words.len;
        var other: [fuzz_query_words][]const u8 = undefined;
        for (0..n -| 1) |i| {
            @memcpy(other[0..i], words[0..i]);
            other[i] = try std.mem.concat(arena, u8, &.{ words[i], words[i + 1] });
            @memcpy(other[i + 1 .. n - 1], words[i + 2 ..]);
            try slowMatches(arena, docs, order, other[0 .. n - 1], last_is_prefix, options, false, 1, &all);
        }
        if (n < fuzz_query_words) for (words, 0..) |word, i| {
            var at: usize = 0;
            while (true) {
                at += std.unicode.utf8ByteSequenceLength(word[at]) catch unreachable;
                if (at >= word.len) break;
                @memcpy(other[0..i], words[0..i]);
                other[i] = word[0..at];
                other[i + 1] = word[at..];
                @memcpy(other[i + 2 .. n + 1], words[i + 1 ..]);
                try slowMatches(arena, docs, order, other[0 .. n + 1], last_is_prefix, options, false, 1, &all);
            }
        };
    }
    std.mem.sort(Ranked, all.items, {}, Ranked.before);
    // A document found more than one way keeps its best score.
    var kept: std.ArrayList(Ranked) = .empty;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (all.items) |hit| {
        if (seen.contains(hit.doc)) continue;
        try seen.put(arena, hit.doc, {});
        try kept.append(arena, hit);
    }
    return kept;
}

/// The same, with words left out of the query while nothing matches: first any one word, then
/// more and more from the end.
fn slowQuery(
    arena: std.mem.Allocator,
    docs: []const FuzzDoc,
    order: []const u8,
    words: []const []const u8,
    options: segment_mod.SearchOptions,
) !std.ArrayList(Ranked) {
    const n = words.len;
    const whole = try slowSearch(arena, docs, order, words, options.prefix, options);
    if (whole.items.len > 0 or n == 1 or !options.drop_words) return whole;

    var all: std.ArrayList(Ranked) = .empty;
    var rest: [fuzz_query_words][]const u8 = undefined;
    for (0..n) |left_out| {
        @memcpy(rest[0..left_out], words[0..left_out]);
        @memcpy(rest[left_out .. n - 1], words[left_out + 1 ..]);
        const ranked = try slowSearch(arena, docs, order, rest[0 .. n - 1], options.prefix and left_out != n - 1, options);
        for (ranked.items) |hit| {
            var charged = hit;
            charged.score.missing += 1;
            charged.key = charged.score.keyBy(options.rules);
            try all.append(arena, charged);
        }
    }
    if (all.items.len > 0) {
        std.mem.sort(Ranked, all.items, {}, Ranked.before);
        var kept: std.ArrayList(Ranked) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (all.items) |hit| {
            if (seen.contains(hit.doc)) continue;
            try seen.put(arena, hit.doc, {});
            try kept.append(arena, hit);
        }
        return kept;
    }

    var kept = n - 1;
    while (kept > 1) {
        kept -= 1;
        const ranked = try slowSearch(arena, docs, order, words[0..kept], false, options);
        if (ranked.items.len == 0 and kept > 1) continue;
        for (ranked.items) |*hit| {
            hit.score.missing += @intCast(n - kept);
            hit.key = hit.score.keyBy(options.rules);
        }
        return ranked;
    }
    return .empty;
}

fn fuzzSegment(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const docs = try arena.alloc(FuzzDoc, random.uintLessThan(usize, 300));
        const cols = try arena.alloc(FuzzCols, docs.len);
        const most_tags = 1 + random.uintLessThan(u8, 3);
        var builder = try segment_mod.Builder.init(arena, &fuzz_fields, .{});
        try builder.setColumns(&fuzz_specs);
        // Low enough that some terms count as common and get neighbour lists.
        builder.pair_min_docs = 1 + random.uintLessThan(u32, 60);
        builder.bucket_docs = 1 + random.uintLessThan(u32, 12);
        builder.bucket_fan = 1 + random.uintLessThan(u32, 5);
        // Small blocks of stored documents, so that an index has many.
        builder.store_block = 1 + random.uintLessThan(u32, 300);
        const kept = try arena.alloc([]const u8, docs.len);
        var next_kept: usize = 0;
        var text: std.ArrayList(u8) = .empty;
        for (docs, cols) |*doc, *col| {
            var values: [fuzz_fields.len][]const u8 = undefined;
            for (&values, 0..) |*value, f| {
                doc.counts[f] = random.uintLessThan(u8, fuzz_field_words + 1);
                text.clearRetainingCapacity();
                var position: u32 = 0;
                var starts = true;
                for (doc.words[f][0..doc.counts[f]], 0..) |*word, i| {
                    word.* = random.uintLessThan(u8, fuzz_vocabulary.len);
                    try text.appendSlice(arena, fuzz_vocabulary[word.*]);
                    // A field holds several values, one to a line.
                    const ends = i + 1 == doc.counts[f] or random.uintLessThan(u8, 4) == 0;
                    try text.appendSlice(arena, if (ends) " \n" else " ");
                    doc.positions[f][i] = position;
                    doc.edges[f][i] = 2 - @as(u8, @intFromBool(starts)) - @intFromBool(ends);
                    position += if (ends) 1 + segment_mod.max_pair_distance else 1;
                    starts = ends;
                }
                value.* = try arena.dupe(u8, text.items);
            }
            col.* = FuzzCols.random(random, most_tags);
            var tags: [fuzz_tags.len][]const u8 = undefined;
            // Now and then a document with no columns at all, added the short way.
            // What is stored: nothing, or the text of a field some times over.
            const copies = random.uintLessThan(usize, 4);
            const stored = try arena.alloc(u8, values[0].len * copies);
            for (0..copies) |copy| @memcpy(stored[copy * values[0].len ..][0..values[0].len], values[0]);
            kept[next_kept] = stored;
            next_kept += 1;
            if (col.isEmpty() and random.boolean()) {
                _ = try builder.add(stored, &values);
            } else {
                _ = try builder.addWith(stored, &values, &col.values(&tags));
            }
        }
        const bytes = try builder.finish();
        var segment = try segment_mod.Segment.init(arena, bytes);
        for (kept, 0..) |stored, id| {
            if (!std.mem.eql(u8, stored, try segment.document(arena, @intCast(id)))) return error.FuzzSegmentStored;
        }

        for (0..30) |_| {
            var query_words: [3][]const u8 = undefined;
            const n = 1 + random.uintLessThan(usize, query_words.len);
            text.clearRetainingCapacity();
            for (query_words[0..n], 0..) |*word, w| {
                const pick = random.uintLessThan(usize, fuzz_vocabulary.len + fuzz_misspelt.len);
                word.* = if (pick < fuzz_vocabulary.len) fuzz_vocabulary[pick] else fuzz_misspelt[pick - fuzz_vocabulary.len];
                // Now and then the same word again.
                if (w > 0 and random.uintLessThan(u8, 4) == 0) word.* = query_words[w - 1];
                // Or its start, as when the next word is only begun.
                if (w > 0 and random.uintLessThan(u8, 8) == 0 and query_words[w - 1][0] < 0x80) {
                    const len = @min(query_words[w - 1].len, 1 + random.uintLessThan(usize, 2));
                    if (query_words[w - 1][len - 1] < 0x80) word.* = query_words[w - 1][0..len];
                }
                try text.appendSlice(arena, word.*);
                try text.append(arena, ' ');
            }
            // The searched fields, most important first, as indexes into `fuzz_fields`.
            const orders = [_][]const u8{ &.{ 0, 1 }, &.{ 1, 0 }, &.{0}, &.{1} };
            const order = orders[random.uintLessThan(usize, orders.len)];
            var names: [fuzz_fields.len][]const u8 = undefined;
            for (order, 0..) |f, rank| names[rank] = fuzz_fields[f];
            var rules = segment_mod.default_rules;
            if (random.boolean()) random.shuffle(segment_mod.Rule, &rules);
            const options = segment_mod.SearchOptions{
                .rules = rules,
                .prefix = random.boolean(),
                .typos = random.uintLessThan(u8, 3),
                .limit = 1 + random.uintLessThan(usize, 50),
                .typos_below = ([_]usize{ 1, 3, std.math.maxInt(usize) })[random.uintLessThan(usize, 3)],
                .drop_words = random.uintLessThan(u8, 4) != 0,
                .split_join = random.uintLessThan(u8, 4) != 0,
                // Small enough that the streams are used, and given up, on indexes this size.
                .tuning = .{
                    .settle_after = if (random.boolean()) 0 else 1024,
                    .streams_from = ([_]u64{ 0, 4, 4096 })[random.uintLessThan(usize, 3)],
                    .streams_work = ([_]u64{ 1, 2, 1000 })[random.uintLessThan(usize, 3)],
                    .open_work = ([_]u64{ 0, 4, 1000 })[random.uintLessThan(usize, 3)],
                    .probe_steps = ([_]u64{ 0, 0, 2, 4096 })[random.uintLessThan(usize, 4)],
                },
                .fields = names[0..order.len],
            };
            const result = try segment.search(arena, text.items, options);
            errdefer std.debug.print("query `{s}` in fields {any}, {any}\nfound {any}\n", .{ text.items, order, options, result.docs });

            const ranked = try slowQuery(arena, docs, order, query_words[0..n], options);
            const expected = ranked.items[0..@min(ranked.items.len, options.limit)];
            if (result.docs.len != expected.len) return error.FuzzSegmentCount;
            for (expected, result.docs, result.scores) |want, doc, score| {
                if (want.doc != doc) {
                    std.debug.print("wanted {any}\nhas `{s}`, wanted {any} `{s}`\n", .{ score, kept[doc], want, kept[want.doc] });
                    return error.FuzzSegmentOrder;
                }
                if (want.key != score.keyBy(options.rules)) {
                    std.debug.print("query '{s}' prefix={} typos={} below={} drop={} sj={} fields={d} doc={d}\n want {any}\n got  {any}\n", .{ text.items, options.prefix, options.typos, options.typos_below, options.drop_words, options.split_join, order.len, doc, want.score, score });
                    for (order) |f| {
                        for (docs[doc].words[f][0..docs[doc].counts[f]], 0..) |wd, i| std.debug.print(" [{d}] {s}@{d}", .{ f, fuzz_vocabulary[wd], docs[doc].positions[f][i] });
                    }
                    std.debug.print("\n", .{});
                    return error.FuzzSegmentScore;
                }
            }
            // "Everything" means: a search with no limit would have returned the same.
            if (result.exhaustive) {
                var unlimited = options;
                unlimited.limit = std.math.maxInt(usize);
                const everything = try slowQuery(arena, docs, order, query_words[0..n], unlimited);
                if (everything.items.len != result.docs.len) return error.FuzzSegmentExhaustive;
            }
        }
        for (0..40) |_| try fuzzQuery(arena, random, &segment, docs, cols);
    }
}

/// The quick reader of documents and the general parser must agree: on documents made of the
/// pieces below, and on the same with a few bytes changed.
fn fuzzDocument(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const names = [_][]const u8{ "id", "name", "alt", "tags", "rank", "score", "at", "other", "more" };
    const values = [_][]const u8{
        "\"Main Street\"",                              "\"\"",
        "\"Élysée 東京\"",
        "\"a\\\"b\"",                                   "\"\\u00e9\"",
        "\"x\ty\"",                                     "7",
        "-3",                                           "0",
        "-0",                                           "01",
        "1.5",                                          "-0.25",
        "1e3",                                          "1.",
        "12345678901234567",                            "123456789012345678901234567890",
        "0.1000000000000000055511151231257827",         "true",
        "false",                                        "null",
        "nul",                                          "[]",
        "[1,2]",                                        "[\"a\",\"b\"]",
        "[55.5, 12.5]",                                 "[\"a\",1,null]",
        "[[1]]",                                        "{\"a\":1}",
        "{}",                                           "[91,181]",
        "{\"a\":{\"b\":[1,{\"c\":null}]},\"d\":\"e\"}", "{\"a\":1,\"a\":2}",
        "[[],[{}]]",                                    "{\"a\":[1,2,}",
        "[[[[[[[[1]]]]]]]]",                            "[1,]",
        "\"open",                                       "-",
        "",
    };
    const spaces = [_][]const u8{ "", "", "", " ", "\n", "\t ", "\r\n" };
    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const schema = search.document.Schema{
            .id = "id",
            .fields = &.{ "name", "alt", "tags" },
            .columns = &.{ .{ .name = "tags", .kind = .keyword }, .{ .name = "rank", .kind = .int }, .{ .name = "score", .kind = .float }, .{ .name = "at", .kind = .geo }, .{ .name = "name", .kind = .keyword } },
        };
        var json: std.ArrayList(u8) = .empty;
        const space = struct {
            fn put(a: std.mem.Allocator, r: std.Random, out: *std.ArrayList(u8), from: []const []const u8) !void {
                try out.appendSlice(a, from[r.uintLessThan(usize, from.len)]);
            }
        }.put;
        try space(arena, random, &json, &spaces);
        try json.append(arena, '{');
        const members = random.uintLessThan(usize, 9);
        for (0..members) |i| {
            if (i > 0) try json.append(arena, ',');
            try space(arena, random, &json, &spaces);
            try json.append(arena, '"');
            try json.appendSlice(arena, names[random.uintLessThan(usize, names.len)]);
            try json.append(arena, '"');
            try space(arena, random, &json, &spaces);
            try json.append(arena, ':');
            try space(arena, random, &json, &spaces);
            try space(arena, random, &json, &values);
            try space(arena, random, &json, &spaces);
        }
        try json.append(arena, '}');
        try space(arena, random, &json, &spaces);
        // Now and then some damage.
        if (json.items.len > 0) switch (random.uintLessThan(u8, 6)) {
            0 => json.items[random.uintLessThan(usize, json.items.len)] = random.int(u8),
            1 => json.items.len = random.uintLessThan(usize, json.items.len),
            2 => _ = json.orderedRemove(random.uintLessThan(usize, json.items.len)),
            else => {},
        };
        if (!try search.document.agree(arena, schema, json.items)) {
            std.debug.print("the readers differ on: {s}\n", .{json.items});
            return error.FuzzDocumentDiffers;
        }
    }
}

/// One document as a builder is given it.
const MergeDoc = struct {
    stored: []const u8,
    values: [fuzz_fields.len][]const u8,
    cols: ?FuzzCols,
};

fn mergeBuilder(allocator: std.mem.Allocator, options: search.merge.Options, text_cfg: search.analysis.Config, docs: []const MergeDoc) ![]u8 {
    var builder = try segment_mod.Builder.init(allocator, &fuzz_fields, text_cfg);
    defer builder.deinit();
    try builder.setColumns(&fuzz_specs);
    builder.pair_min_docs = options.pair_min_docs;
    builder.bucket_docs = options.bucket_docs;
    builder.bucket_fan = options.bucket_fan;
    builder.store_block = options.store_block;
    // Neighbours found for one term at a time or for all at once are the same lists.
    if (docs.len % 2 == 1) builder.pair_memory = 1;
    for (docs) |*doc| {
        var tags: [fuzz_tags.len][]const u8 = undefined;
        if (doc.cols) |*cols| {
            _ = try builder.addWith(doc.stored, &doc.values, &cols.values(&tags));
        } else {
            _ = try builder.add(doc.stored, &doc.values);
        }
    }
    return builder.finish();
}

/// Segments merged, with some of their documents removed, must be byte for byte the segment
/// built from the documents that are left.
fn fuzzMerge(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const stem_choices = [_]search.analysis.StemLanguage{ .none, .none, .english, .french, .german };
        const text_cfg = search.analysis.Config{ .stem = stem_choices[random.uintLessThan(usize, stem_choices.len)] };
        const options = search.merge.Options{
            .pair_min_docs = 1 + random.uintLessThan(u32, 40),
            .bucket_docs = 1 + random.uintLessThan(u32, 12),
            .bucket_fan = 1 + random.uintLessThan(u32, 5),
            .store_block = 1 + random.uintLessThan(u32, 300),
        };
        const docs = try arena.alloc(MergeDoc, random.uintLessThan(usize, 250));
        const most_tags = 1 + random.uintLessThan(u8, 3);
        // A small vocabulary now and then, so that terms are common.
        const vocabulary = if (random.boolean()) fuzz_vocabulary.len else 1 + random.uintLessThan(usize, 6);
        var text: std.ArrayList(u8) = .empty;
        for (docs) |*doc| {
            for (&doc.values) |*value| {
                text.clearRetainingCapacity();
                for (0..random.uintLessThan(u8, fuzz_field_words + 1)) |_| {
                    try text.appendSlice(arena, fuzz_vocabulary[random.uintLessThan(usize, vocabulary)]);
                    try text.appendSlice(arena, if (random.uintLessThan(u8, 4) == 0) " \n" else " ");
                }
                value.* = try arena.dupe(u8, text.items);
            }
            const copies = random.uintLessThan(usize, 4);
            const stored = try arena.alloc(u8, doc.values[0].len * copies);
            for (0..copies) |copy| @memcpy(stored[copy * doc.values[0].len ..][0..doc.values[0].len], doc.values[0]);
            doc.stored = stored;
            doc.cols = if (random.uintLessThan(u8, 8) == 0) null else FuzzCols.random(random, most_tags);
        }

        // Cut into segments, some of them empty, with none, some or all of each removed.
        const pieces = 1 + random.uintLessThan(usize, 6);
        const sources = try arena.alloc(search.merge.Source, pieces);
        var kept: std.ArrayList(MergeDoc) = .empty;
        var from: usize = 0;
        for (sources, 0..) |*source, piece| {
            const to = if (piece + 1 == pieces) docs.len else from + random.uintAtMost(usize, docs.len - from);
            const segment = try arena.create(segment_mod.Segment);
            segment.* = try segment_mod.Segment.init(arena, try mergeBuilder(arena, options, text_cfg, docs[from..to]));
            const bits = try arena.alloc(u64, (to - from + 63) / 64);
            @memset(bits, 0);
            const odds = ([_]u8{ 0, 0, 1, 4, 8 })[random.uintLessThan(usize, 5)];
            for (from..to) |doc| {
                if (random.uintLessThan(u8, 8) < odds) {
                    bits[(doc - from) / 64] |= @as(u64, 1) << @intCast((doc - from) % 64);
                } else try kept.append(arena, docs[doc]);
            }
            source.* = .{ .segment = segment, .deleted = if (odds == 0 and random.boolean()) null else bits };
            from = to;
        }

        const maps = try search.merge.remaps(arena, sources);
        var out: std.Io.Writer.Allocating = .init(arena);
        const len = try search.merge.merge(arena, sources, maps, &out.writer, options);
        const want = try mergeBuilder(arena, options, text_cfg, kept.items);
        if (len != want.len or !std.mem.eql(u8, want, out.written())) {
            const got_b = out.written();
            var diff_at: usize = 0;
            while (diff_at < @min(want.len, got_b.len) and want[diff_at] == got_b[diff_at]) diff_at += 1;
            std.debug.print("FuzzMergeDiffers: stem={} want_len={d} got_len={d} first_diff={d} want_byte={?d} got_byte={?d}\n", .{
                text_cfg.stem,                                   want.len,                                          got_b.len, diff_at,
                if (diff_at < want.len) want[diff_at] else null, if (diff_at < got_b.len) got_b[diff_at] else null,
            });
            return error.FuzzMergeDiffers;
        }

        // With blocks of stored documents copied where they can be, the documents and
        // everything else still read the same.
        var quick_options = options;
        quick_options.repack = false;
        var quick: std.Io.Writer.Allocating = .init(arena);
        _ = try search.merge.merge(arena, sources, maps, &quick.writer, quick_options);
        const built = try segment_mod.Segment.init(arena, want);
        const copied = try segment_mod.Segment.init(arena, quick.written());
        if (copied.doc_count != kept.items.len) return error.FuzzMergeCopied;
        for (kept.items, 0..) |doc, id| {
            if (!std.mem.eql(u8, doc.stored, try copied.document(arena, @intCast(id)))) return error.FuzzMergeCopied;
        }
        for (built.fields, copied.fields) |a, b| {
            if (!std.mem.eql(u8, a.postings, b.postings) or !std.mem.eql(u8, a.forward, b.forward)) return error.FuzzMergeCopied;
        }
        // The rest of the two files is the same bytes: fields, columns and all.
        const rest_built = want[built.stored.len + segment_mod.magic.len + built.blocks * 12 + 8 ..];
        const rest_copied = quick.written()[copied.stored.len + segment_mod.magic.len + copied.blocks * 12 + 8 ..];
        const fields_len = built.fields[built.fields.len - 1].forward.ptr + built.fields[built.fields.len - 1].forward.len - built.fields[0].postings.ptr;
        if (!std.mem.eql(u8, rest_built[0..fields_len], rest_copied[0..fields_len])) return error.FuzzMergeCopied;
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

const fuzz_specs = [_]search.columns.Spec{
    .{ .name = "rank", .kind = .int },
    .{ .name = "score", .kind = .float },
    .{ .name = "country", .kind = .keyword },
    .{ .name = "tags", .kind = .keyword },
    .{ .name = "at", .kind = .geo },
};
// Both in the order of their bytes, so that a smaller index is a smaller string.
const fuzz_countries = [_][]const u8{ "dk", "fi", "no", "se" };
const fuzz_tags = [_][]const u8{ "a", "b", "c", "old town", "port" };
const fuzz_scores = [_]f64{ -1.5, 0, 0.5, 2, 1e9 };

/// What a document has in each column, kept apart from the index to check it against.
const FuzzCols = struct {
    rank: ?i64,
    score: ?f64,
    country: ?u8,
    /// One bit for each of `fuzz_tags`.
    tags: u8,
    at: ?[2]f64,

    fn random(r: std.Random, most_tags: u8) FuzzCols {
        var tags: u8 = 0;
        for (0..r.uintLessThan(u8, most_tags + 1)) |_| tags |= @as(u8, 1) << r.uintLessThan(u3, fuzz_tags.len);
        return .{
            .rank = if (r.uintLessThan(u8, 5) == 0) null else @as(i64, r.uintLessThan(u8, 7)) - 3,
            .score = if (r.uintLessThan(u8, 5) == 0) null else fuzz_scores[r.uintLessThan(usize, fuzz_scores.len)],
            .country = if (r.uintLessThan(u8, 5) == 0) null else r.uintLessThan(u8, fuzz_countries.len),
            .tags = tags,
            .at = if (r.uintLessThan(u8, 5) == 0) null else fuzzPoint(r),
        };
    }

    fn isEmpty(self: FuzzCols) bool {
        return self.rank == null and self.score == null and self.country == null and self.tags == 0 and self.at == null;
    }

    fn values(self: FuzzCols, tags: *[fuzz_tags.len][]const u8) [fuzz_specs.len]search.columns.Value {
        var count: usize = 0;
        // Not in order, and one of them twice: the index sorts them and keeps one of each.
        var i: usize = fuzz_tags.len;
        while (i > 0) {
            i -= 1;
            if (self.tags >> @intCast(i) & 1 != 0) {
                tags[count] = fuzz_tags[i];
                count += 1;
            }
        }
        return .{
            if (self.rank) |rank| .{ .int = rank } else .none,
            if (self.score) |score| .{ .float = score } else .none,
            if (self.country) |country| .{ .keyword = fuzz_countries[country] } else .none,
            if (count == 0) .none else if (count == 1) .{ .keyword = tags[0] } else .{ .keywords = tags[0..count] },
            if (self.at) |at| .{ .geo = at } else .none,
        };
    }

    fn firstTag(self: FuzzCols) ?u8 {
        return if (self.tags == 0) null else @ctz(self.tags);
    }
};

/// A point on a coarse grid, so that it is stored exactly.
fn fuzzPoint(r: std.Random) [2]f64 {
    return .{ @as(f64, @floatFromInt(r.uintLessThan(u8, 7))) * 30 - 90, @as(f64, @floatFromInt(r.uintLessThan(u8, 13))) * 30 - 180 };
}

const FuzzNumber = struct { text: []const u8, value: f64 };
const fuzz_rank_literals = [_]FuzzNumber{
    .{ .text = "-4", .value = -4 },  .{ .text = "-1", .value = -1 },   .{ .text = "0", .value = 0 },
    .{ .text = "1", .value = 1 },    .{ .text = "3", .value = 3 },     .{ .text = "0.5", .value = 0.5 },
    .{ .text = "true", .value = 1 }, .{ .text = "FALSE", .value = 0 },
};
const fuzz_score_literals = [_]FuzzNumber{
    .{ .text = "-1.5", .value = -1.5 }, .{ .text = "0", .value = 0 },     .{ .text = "0.5", .value = 0.5 },
    .{ .text = "2", .value = 2 },       .{ .text = "1e9", .value = 1e9 }, .{ .text = "3", .value = 3 },
};
const fuzz_keyword_literals = [_][]const u8{ "dk", "fi", "no", "se", "a", "b", "c", "old town", "port", "e", "zz", "" };
const FuzzOp = enum { eq, ne, lt, le, gt, ge };
const fuzz_op_text = [_][]const u8{ "=", "!=", "<", "<=", ">", ">=" };

fn fuzzHolds(order: std.math.Order, op: FuzzOp) bool {
    return switch (op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
    };
}

/// Writes a random filter and works out, the slow way, which documents it passes.
const FilterGen = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    cols: []const FuzzCols,
    docs: []const FuzzDoc,
    text: std.ArrayList(u8) = .empty,

    fn write(self: *FilterGen, bytes: []const u8) !void {
        try self.text.appendSlice(self.arena, bytes);
    }

    fn keyword(self: *FilterGen, value: []const u8) !void {
        const bare = value.len > 0 and std.mem.indexOfScalar(u8, value, ' ') == null;
        if (bare and self.random.boolean()) return self.write(value);
        const quote: []const u8 = if (self.random.boolean()) "'" else "\"";
        try self.write(quote);
        try self.write(value);
        try self.write(quote);
    }

    /// Whether any of a document's strings in the column compares that way with `value`.
    fn anyKeyword(col: FuzzCols, tags: bool, op: FuzzOp, value: []const u8) bool {
        if (!tags) {
            const country = col.country orelse return false;
            return fuzzHolds(std.mem.order(u8, fuzz_countries[country], value), op);
        }
        for (fuzz_tags, 0..) |tag, i| {
            if (col.tags >> @intCast(i) & 1 != 0 and fuzzHolds(std.mem.order(u8, tag, value), op)) return true;
        }
        return false;
    }

    fn number(col: FuzzCols, score: bool) ?f64 {
        if (score) return col.score;
        return if (col.rank) |rank| @floatFromInt(rank) else null;
    }

    fn gen(self: *FilterGen, depth: usize) ![]bool {
        const r = self.random;
        const out = try self.arena.alloc(bool, self.cols.len);
        const pick = if (depth >= 3) 3 + r.uintLessThan(u8, 10) else r.uintLessThan(u8, 13);
        switch (pick) {
            0 => {
                try self.write(if (r.boolean()) "NOT (" else "not(");
                const inner = try self.gen(depth + 1);
                try self.write(")");
                for (out, inner) |*slot, passes| slot.* = !passes;
            },
            1, 2 => {
                const both = pick == 1;
                @memset(out, both);
                for (0..2 + r.uintLessThan(usize, 2)) |i| {
                    if (i > 0) try self.write(if (both) " AND " else " or ");
                    try self.write("(");
                    const inner = try self.gen(depth + 1);
                    try self.write(") ");
                    for (out, inner) |*slot, passes| slot.* = if (both) slot.* and passes else slot.* or passes;
                }
            },
            3, 4 => {
                const score = pick == 4;
                const op = r.enumValue(FuzzOp);
                const literal = if (score) fuzz_score_literals[r.uintLessThan(usize, fuzz_score_literals.len)] else fuzz_rank_literals[r.uintLessThan(usize, fuzz_rank_literals.len)];
                try self.write(if (score) "score " else "rank");
                try self.write(fuzz_op_text[@backingInt(op)]);
                try self.write(literal.text);
                for (out, self.cols) |*slot, col| {
                    const have = number(col, score) orelse {
                        slot.* = op == .ne;
                        continue;
                    };
                    slot.* = fuzzHolds(std.math.order(have, literal.value), op);
                }
            },
            5, 6 => {
                const tags = pick == 6;
                const op = r.enumValue(FuzzOp);
                const value = fuzz_keyword_literals[r.uintLessThan(usize, fuzz_keyword_literals.len)];
                try self.write(if (tags) "tags" else "country ");
                try self.write(fuzz_op_text[@backingInt(op)]);
                try self.write(" ");
                try self.keyword(value);
                for (out, self.cols) |*slot, col| {
                    slot.* = if (op == .ne) !anyKeyword(col, tags, .eq, value) else anyKeyword(col, tags, op, value);
                }
            },
            7 => {
                const which = r.uintLessThan(u8, 3);
                try self.write(([_][]const u8{ "rank", "country", "tags" })[which]);
                try self.write(if (r.boolean()) " IN [" else " in[");
                @memset(out, false);
                for (0..r.uintLessThan(usize, 4)) |i| {
                    if (i > 0) try self.write(", ");
                    if (which == 0) {
                        const literal = fuzz_rank_literals[r.uintLessThan(usize, fuzz_rank_literals.len)];
                        try self.write(literal.text);
                        for (out, self.cols) |*slot, col| {
                            if (col.rank) |rank| slot.* = slot.* or @as(f64, @floatFromInt(rank)) == literal.value;
                        }
                    } else {
                        const value = fuzz_keyword_literals[r.uintLessThan(usize, fuzz_keyword_literals.len)];
                        try self.keyword(value);
                        for (out, self.cols) |*slot, col| slot.* = slot.* or anyKeyword(col, which == 2, .eq, value);
                    }
                }
                try self.write("]");
            },
            8 => {
                const which = r.uintLessThan(usize, fuzz_specs.len);
                try self.write(fuzz_specs[which].name);
                try self.write(if (r.boolean()) " EXISTS" else " exists");
                for (out, self.cols) |*slot, col| {
                    slot.* = switch (which) {
                        0 => col.rank != null,
                        1 => col.score != null,
                        2 => col.country != null,
                        3 => col.tags != 0,
                        else => col.at != null,
                    };
                }
            },
            12 => {
                // A whole value of a searched field: its words and no others, in that order.
                const field = r.uintLessThan(usize, fuzz_fields.len);
                var asked: [3]u8 = undefined;
                var n = 1 + r.uintLessThan(usize, asked.len);
                for (asked[0..n]) |*word| word.* = r.uintLessThan(u8, fuzz_vocabulary.len);
                // Half the time a value that is there.
                if (self.docs.len > 0 and r.boolean()) {
                    const from = self.docs[r.uintLessThan(usize, self.docs.len)];
                    const count = from.counts[field];
                    if (count > 0) {
                        var first: usize = r.uintLessThan(usize, count);
                        while (first > 0 and from.positions[field][first] == from.positions[field][first - 1] + 1) first -= 1;
                        var end = first + 1;
                        while (end < count and end - first < asked.len and from.positions[field][end] == from.positions[field][end - 1] + 1) end += 1;
                        n = end - first;
                        @memcpy(asked[0..n], from.words[field][first..end]);
                    }
                }
                try self.text.print(self.arena, "{s} {s} \"", .{ fuzz_fields[field], if (r.boolean()) "IS" else "is" });
                for (asked[0..n], 0..) |word, at| {
                    if (at > 0) try self.write(" ");
                    try self.write(fuzz_vocabulary[word]);
                }
                try self.write("\"");
                for (out, self.docs) |*slot, doc| {
                    const have = doc.words[field][0..doc.counts[field]];
                    const places = doc.positions[field][0..doc.counts[field]];
                    slot.* = false;
                    var first: usize = 0;
                    while (first + n <= have.len) : (first += 1) {
                        if (!std.mem.eql(u8, have[first..][0..n], asked[0..n])) continue;
                        if (first > 0 and places[first] == places[first - 1] + 1) continue;
                        if (first + n < have.len and places[first + n] == places[first + n - 1] + 1) continue;
                        const together = for (1..n) |i| {
                            if (places[first + i] != places[first + i - 1] + 1) break false;
                        } else true;
                        if (together) slot.* = true;
                    }
                }
            },
            11 => {
                // Words of a searched field, each a whole word, anywhere in it and in any order.
                const field = r.uintLessThan(usize, fuzz_fields.len);
                var asked: [3]u8 = undefined;
                const n = 1 + r.uintLessThan(usize, asked.len);
                try self.text.print(self.arena, "{s} {s} \"", .{ fuzz_fields[field], if (r.boolean()) "HAS" else "has" });
                for (asked[0..n], 0..) |*word, at| {
                    word.* = r.uintLessThan(u8, fuzz_vocabulary.len);
                    if (at > 0) try self.write(" ");
                    try self.write(fuzz_vocabulary[word.*]);
                }
                try self.write("\"");
                for (out, self.docs) |*slot, doc| {
                    const have = doc.words[field][0..doc.counts[field]];
                    slot.* = for (asked[0..n]) |word| {
                        if (std.mem.indexOfScalar(u8, have, word) == null) break false;
                    } else true;
                }
            },
            9 => {
                const centre = fuzzPoint(r);
                const metres = ([_]f64{ 0, 1000, 3_400_000, 7_000_000, 30_000_000 })[r.uintLessThan(usize, 5)];
                try self.text.print(self.arena, "geo_radius(at, {d}, {d}, {d})", .{ centre[0], centre[1], metres });
                for (out, self.cols) |*slot, col| {
                    slot.* = if (col.at) |at| search.columns.distance(centre, at) <= metres else false;
                }
            },
            else => {
                const from = fuzzPoint(r);
                const to = fuzzPoint(r);
                try self.text.print(self.arena, "geo_box(at,{d},{d},{d},{d})", .{ from[0], from[1], to[0], to[1] });
                for (out, self.cols) |*slot, col| {
                    const at = col.at orelse {
                        slot.* = false;
                        continue;
                    };
                    const in_lat = at[0] >= @min(from[0], to[0]) and at[0] <= @max(from[0], to[0]);
                    const in_lng = if (from[1] <= to[1]) at[1] >= from[1] and at[1] <= to[1] else at[1] >= from[1] or at[1] <= to[1];
                    slot.* = in_lat and in_lng;
                }
            },
        }
        return out;
    }
};

const FuzzSort = struct {
    kind: enum { relevance, rank, score, country, tags, distance },
    descending: bool,
    from: [2]f64,

    /// The value a document is sorted by, or nothing when it has none. Not for relevance.
    fn value(self: FuzzSort, col: FuzzCols) ?f64 {
        return switch (self.kind) {
            .relevance => unreachable,
            .rank => if (col.rank) |rank| @floatFromInt(rank) else null,
            .score => col.score,
            .country => if (col.country) |country| @floatFromInt(country) else null,
            .tags => if (col.firstTag()) |tag| @floatFromInt(tag) else null,
            .distance => if (col.at) |at| search.columns.distance(self.from, at) else null,
        };
    }
};

const FuzzOrder = struct {
    sorts: []const FuzzSort,
    cols: []const FuzzCols,

    fn before(self: FuzzOrder, a: Ranked, b: Ranked) bool {
        for (self.sorts) |sort| {
            if (sort.kind == .relevance) {
                if (a.key != b.key) return a.key < b.key;
                continue;
            }
            const left = sort.value(self.cols[a.doc]);
            const right = sort.value(self.cols[b.doc]);
            if (left == null and right == null) continue;
            // A document with no value comes last, whichever way the sort goes.
            if (left == null) return false;
            if (right == null) return true;
            if (left.? != right.?) return if (sort.descending) left.? > right.? else left.? < right.?;
        }
        return a.doc < b.doc;
    }
};

fn fuzzQuery(arena: std.mem.Allocator, random: std.Random, segment: *const segment_mod.Segment, docs: []const FuzzDoc, cols: []const FuzzCols) !void {
    const query = search.query;

    var text: std.ArrayList(u8) = .empty;
    var query_words: [3][]const u8 = undefined;
    const n = random.uintLessThan(usize, query_words.len + 1);
    for (query_words[0..n], 0..) |*word, w| {
        const pick = random.uintLessThan(usize, fuzz_vocabulary.len + fuzz_misspelt.len);
        word.* = if (pick < fuzz_vocabulary.len) fuzz_vocabulary[pick] else fuzz_misspelt[pick - fuzz_vocabulary.len];
        // Now and then the word before again, or its start.
        if (w > 0 and random.uintLessThan(u8, 5) == 0) word.* = query_words[w - 1];
        if (w > 0 and random.uintLessThan(u8, 8) == 0 and query_words[w - 1][0] < 0x80) {
            const len = @min(query_words[w - 1].len, 1 + random.uintLessThan(usize, 2));
            if (query_words[w - 1][len - 1] < 0x80) word.* = query_words[w - 1][0..len];
        }
        try text.appendSlice(arena, word.*);
        try text.append(arena, ' ');
    }
    const orders = [_][]const u8{ &.{ 0, 1 }, &.{ 1, 0 }, &.{0}, &.{1} };
    const order = orders[random.uintLessThan(usize, orders.len)];
    var names: [fuzz_fields.len][]const u8 = undefined;
    for (order, 0..) |f, rank| names[rank] = fuzz_fields[f];
    var rules = segment_mod.default_rules;
    if (random.boolean()) random.shuffle(segment_mod.Rule, &rules);

    var options = query.Options{
        .search = .{
            .rules = rules,
            .prefix = random.boolean(),
            .typos = random.uintLessThan(u8, 3),
            .typos_below = ([_]usize{ 1, 3, std.math.maxInt(usize) })[random.uintLessThan(usize, 3)],
            .drop_words = random.uintLessThan(u8, 4) != 0,
            .split_join = random.uintLessThan(u8, 4) != 0,
            .tuning = .{
                .settle_after = if (random.boolean()) 0 else 1024,
                .streams_from = ([_]u64{ 0, 4, 4096 })[random.uintLessThan(usize, 3)],
                .streams_work = ([_]u64{ 1, 2, 1000 })[random.uintLessThan(usize, 3)],
                .open_work = ([_]u64{ 0, 4, 1000 })[random.uintLessThan(usize, 3)],
                .probe_steps = ([_]u64{ 0, 0, 2, 4096 })[random.uintLessThan(usize, 4)],
            },
            .fields = names[0..order.len],
        },
        .offset = random.uintLessThan(usize, 6),
        // Few enough, now and then, that a range is read by groups of buckets or not at all.
        .filter_lists = ([_]usize{ 64, 64, 2, 1 })[random.uintLessThan(usize, 4)],
        // Now and then too few for the read in order to finish, or none.
        .read_ahead = ([_]usize{ 4096, 4096, 3, 0 })[random.uintLessThan(usize, 4)],
        .limit = random.uintLessThan(usize, 20),
        .count = random.uintLessThan(u8, 4) == 0,
        .group_limit = 1 + random.uintLessThan(usize, 3),
    };

    // The filter, and which documents it passes.
    var allowed = try arena.alloc(bool, docs.len);
    @memset(allowed, true);
    var filter_gen = FilterGen{ .arena = arena, .random = random, .cols = cols, .docs = docs };
    if (random.uintLessThan(u8, 4) != 0) {
        allowed = try filter_gen.gen(0);
        var failed_at: usize = 0;
        options.filter = search.filter.parse(arena, filter_gen.text.items, &failed_at) catch |err| {
            std.debug.print("filter '{s}' stopped at {d}: {s}\n", .{ filter_gen.text.items, failed_at, @errorName(err) });
            return error.FuzzFilterParse;
        };
    }

    var sorts: [2]FuzzSort = undefined;
    var sort_by: [2]query.SortBy = undefined;
    const sort_count = random.uintLessThan(usize, 3);
    for (sorts[0..sort_count], sort_by[0..sort_count]) |*sort, *by| {
        sort.* = .{ .kind = random.enumValue(@TypeOf(sort.kind)), .descending = random.boolean(), .from = fuzzPoint(random) };
        by.* = switch (sort.kind) {
            .relevance => .relevance,
            .distance => .{ .distance = .{ .column = "at", .from = sort.from, .descending = sort.descending } },
            else => .{ .column = .{ .name = @tagName(sort.kind), .descending = sort.descending } },
        };
    }
    options.sort = sort_by[0..sort_count];

    var facet_requests: [4]query.FacetRequest = undefined;
    var facet_count: usize = 0;
    for ([_][]const u8{ "rank", "score", "country", "tags" }) |name| {
        if (random.uintLessThan(u8, 4) != 0) continue;
        facet_requests[facet_count] = .{ .column = name, .limit = random.uintLessThan(usize, 6) };
        facet_count += 1;
    }
    options.facets = facet_requests[0..facet_count];

    const group_cols = [_][]const u8{ "rank", "score", "country", "tags" };
    var group_buf: [2][]const u8 = undefined;
    const group_mode = random.uintLessThan(u8, 6);
    if (group_mode == 2 or group_mode == 3) {
        options.group_by = group_cols[random.uintLessThan(usize, group_cols.len)];
    } else if (group_mode == 4 or group_mode == 5) {
        group_buf[0] = group_cols[random.uintLessThan(usize, group_cols.len)];
        group_buf[1] = group_cols[random.uintLessThan(usize, group_cols.len)];
        options.group_by_fields = group_buf[0..2];
    }
    options.group_missing_values = random.boolean();

    const result = try query.run(arena, segment, text.items, options);

    // Every match, in the order of the text search.
    const page_end = options.offset + options.limit;
    var all: std.ArrayList(Ranked) = .empty;
    if (n > 0) {
        var unlimited = options.search;
        unlimited.limit = std.math.maxInt(usize);
        fuzz_allowed = allowed;
        defer fuzz_allowed = null;
        all = try slowQuery(arena, docs, order, query_words[0..n], unlimited);
    } else {
        for (allowed, 0..) |passes, id| {
            if (passes) try all.append(arena, .{ .key = 0, .doc = @intCast(id), .score = .{ .typos = 0, .proximity = 0, .attribute = 0, .inexact = 0 } });
        }
    }
    const by_relevance = sort_count == 0 or (sort_count == 1 and sorts[0].kind == .relevance);
    const fail = struct {
        fn because(what: anyerror, query_text: []const u8, filter_text: []const u8, with: query.Options) anyerror {
            std.debug.print("query '{s}' filter '{s}' sort {any} group {?s} offset {d} limit {d}\n", .{ query_text, filter_text, with.sort, with.group_by, with.offset, with.limit });
            return what;
        }
    }.because;
    if (result.found > all.items.len) return fail(error.FuzzQueryFound, text.items, filter_gen.text.items, options);
    if (result.found_exact and result.found != all.items.len) return fail(error.FuzzQueryFound, text.items, filter_gen.text.items, options);
    // An order alone does not ask for a count: the first few may be had without the rest.
    // Text in an order of its own is counted too, unless the read in order may answer it.
    // By relevance and then by something else is had like relevance alone: the best page,
    // without the rest.
    var then_other = sort_count > 1 and sorts[0].kind == .relevance;
    for (sorts[@min(1, sort_count)..sort_count]) |sort| then_other = then_other and sort.kind != .relevance;
    const counts = facet_count > 0 or query.hasGroup(options) or options.count or (n > 0 and !by_relevance and !then_other and options.read_ahead == 0);
    if (counts and !result.found_exact) return fail(error.FuzzQueryNotCounted, text.items, filter_gen.text.items, options);

    // Facets, over every match.
    for (result.facets, facet_requests[0..facet_count]) |facet, request| {
        const Counted = struct { index: usize, count: u64 };
        var counted: [8]Counted = undefined;
        var distinct: usize = 0;
        var stats = query.Stats{};
        const numbers = std.mem.eql(u8, request.column, "rank") or std.mem.eql(u8, request.column, "score");
        for (0..8) |index| {
            var count: u64 = 0;
            for (all.items) |hit| {
                const col = cols[hit.doc];
                const has = if (std.mem.eql(u8, request.column, "rank"))
                    col.rank != null and col.rank.? == @as(i64, @intCast(index)) - 3
                else if (std.mem.eql(u8, request.column, "score"))
                    index < fuzz_scores.len and col.score != null and col.score.? == fuzz_scores[index]
                else if (std.mem.eql(u8, request.column, "country"))
                    col.country != null and col.country.? == index
                else
                    col.tags >> @intCast(index) & 1 != 0;
                count += @intFromBool(has);
            }
            if (count == 0) continue;
            counted[distinct] = .{ .index = index, .count = count };
            distinct += 1;
        }
        // Most common first; of two as common, the smaller value, which is the smaller index.
        std.mem.sort(Counted, counted[0..distinct], {}, struct {
            fn before(_: void, a: Counted, b: Counted) bool {
                return if (a.count != b.count) a.count > b.count else a.index < b.index;
            }
        }.before);
        if (facet.distinct != distinct) return fail(error.FuzzFacetDistinct, text.items, filter_gen.text.items, options);
        if (facet.values.len != @min(distinct, request.limit)) return fail(error.FuzzFacetCount, text.items, filter_gen.text.items, options);
        for (facet.values, counted[0..facet.values.len]) |got, want| {
            const same = switch (got.value) {
                .int => |value| value == @as(i64, @intCast(want.index)) - 3,
                .float => |value| value == fuzz_scores[want.index],
                .keyword => |value| std.mem.eql(u8, value, if (std.mem.eql(u8, request.column, "country")) fuzz_countries[want.index] else fuzz_tags[want.index]),
            };
            if (!same or got.count != want.count) return fail(error.FuzzFacetValue, text.items, filter_gen.text.items, options);
        }
        if (numbers != (facet.stats != null)) return fail(error.FuzzFacetStats, text.items, filter_gen.text.items, options);
        if (numbers) {
            for (all.items) |hit| {
                const value = FilterGen.number(cols[hit.doc], std.mem.eql(u8, request.column, "score")) orelse continue;
                stats.min = if (stats.count == 0) value else @min(stats.min, value);
                stats.max = if (stats.count == 0) value else @max(stats.max, value);
                stats.sum += value;
                stats.count += 1;
            }
            if (!std.meta.eql(stats, facet.stats.?)) return fail(error.FuzzFacetStats, text.items, filter_gen.text.items, options);
        }
    }

    // The order.
    const relevance_only = [_]FuzzSort{.{ .kind = .relevance, .descending = false, .from = .{ 0, 0 } }};
    std.mem.sort(Ranked, all.items, FuzzOrder{ .sorts = if (sort_count == 0) &relevance_only else sorts[0..sort_count], .cols = cols }, FuzzOrder.before);

    // Groups, and the page.
    var want_docs: std.ArrayList(u32) = .empty;
    var single_gfield: [1][]const u8 = undefined;
    const gfields = query.groupFields(options, &single_gfield);
    if (gfields.len > 0) {
        const GroupBucket = struct { docs: std.ArrayList(u32) = .empty, total: usize = 0 };
        const TupleKey = struct { p0: bool, v0: u64, p1: bool, v1: u64 };
        const partOf = struct {
            fn of(col: FuzzCols, name: []const u8) ?u64 {
                return if (std.mem.eql(u8, name, "rank"))
                    (if (col.rank) |rank| @as(u64, @bitCast(rank)) else null)
                else if (std.mem.eql(u8, name, "score"))
                    (if (col.score) |score| @as(u64, @bitCast(score)) else null)
                else if (std.mem.eql(u8, name, "country"))
                    (if (col.country) |country| @as(u64, country) else null)
                else if (col.tags == 0)
                    null
                else
                    @as(u64, col.tags);
            }
        }.of;
        var groups: std.ArrayList(GroupBucket) = .empty;
        var by_value: std.AutoHashMapUnmanaged(TupleKey, usize) = .empty;
        for (all.items) |hit| {
            const col = cols[hit.doc];
            const v0 = partOf(col, gfields[0]);
            const v1: ?u64 = if (gfields.len > 1) partOf(col, gfields[1]) else null;
            const missing = v0 == null and v1 == null;
            var at = groups.items.len;
            if (!missing or options.group_missing_values) {
                const tkey = TupleKey{
                    .p0 = v0 != null,
                    .v0 = v0 orelse 0,
                    .p1 = v1 != null,
                    .v1 = v1 orelse 0,
                };
                const entry = try by_value.getOrPut(arena, tkey);
                if (entry.found_existing) at = entry.value_ptr.* else entry.value_ptr.* = at;
            }
            if (at == groups.items.len) try groups.append(arena, .{});
            groups.items[at].total += 1;
            if (groups.items[at].docs.items.len < options.group_limit) try groups.items[at].docs.append(arena, hit.doc);
        }
        if (result.found_groups != groups.items.len) return fail(error.FuzzGroupCount, text.items, filter_gen.text.items, options);
        const first = @min(options.offset, groups.items.len);
        const end = @min(page_end, groups.items.len);
        if (result.groups.len != end - first) return fail(error.FuzzGroupPage, text.items, filter_gen.text.items, options);
        for (groups.items[first..end], result.groups) |members, got| {
            if (got.first != want_docs.items.len or got.len != members.docs.items.len or got.total != members.total) return fail(error.FuzzGroupShape, text.items, filter_gen.text.items, options);
            try want_docs.appendSlice(arena, members.docs.items);
        }
    } else {
        const first = @min(options.offset, all.items.len);
        const end = @min(page_end, all.items.len);
        for (all.items[first..end]) |hit| try want_docs.append(arena, hit.doc);
    }
    if (!std.mem.eql(u32, want_docs.items, result.docs)) {
        std.debug.print("want {any}\ngot  {any}\n", .{ want_docs.items, result.docs });
        return fail(error.FuzzQueryDocs, text.items, filter_gen.text.items, options);
    }
    // Each document of the page says how well it matches, in whatever order the page is.
    if (result.scores.len != result.docs.len) return fail(error.FuzzQueryScores, text.items, filter_gen.text.items, options);
    for (result.docs, result.scores) |doc, got| {
        const want = for (all.items) |hit| {
            if (hit.doc == doc) break hit.score;
        } else return fail(error.FuzzQueryScores, text.items, filter_gen.text.items, options);
        if (want.missing != got.missing or want.keyBy(options.search.rules) != got.keyBy(options.search.rules)) {
            std.debug.print("doc {d}\n want {any}\n got  {any}\n", .{ doc, want, got });
            return fail(error.FuzzQueryScores, text.items, filter_gen.text.items, options);
        }
    }
}

// ---- A collection against a model of it ----

const CollectionModel = struct {
    const Doc = struct { id: []const u8, json: []const u8 };

    /// Live documents, in the order they were last put.
    docs: std.ArrayList(Doc) = .empty,

    fn remove(self: *CollectionModel, id: []const u8) bool {
        for (self.docs.items, 0..) |doc, at| {
            if (std.mem.eql(u8, doc.id, id)) {
                _ = self.docs.orderedRemove(at);
                return true;
            }
        }
        return false;
    }

    fn copy(self: *const CollectionModel, arena: std.mem.Allocator) !CollectionModel {
        var out = CollectionModel{};
        try out.docs.appendSlice(arena, self.docs.items);
        return out;
    }
};

const collection_filters = [_][]const u8{
    "",            "",                                "country = dk",
    "rank > 2",    "NOT country = dk",                "tags = a AND rank >= 0",
    "score < 1.5", "country IN [dk, no] OR rank = 5", "geo_radius(at, 55.6, 12.5, 60000)",
    "rank != 3",   "tags = b",
};

fn collectionDoc(arena: std.mem.Allocator, random: std.Random, id: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{{\"id\":\"{s}\",\"name\":\"", .{id});
    for (0..1 + random.uintLessThan(usize, 3)) |i| {
        // Mostly a space between words, and now and then something that is only a break
        // between words under some ways of splitting text.
        if (i > 0) try out.append(arena, ([_]u8{ ' ', ' ', ' ', ' ', '-', '+', '.', '#' })[random.uintLessThan(usize, 8)]);
        try out.appendSlice(arena, fuzz_vocabulary[random.uintLessThan(usize, fuzz_vocabulary.len)]);
    }
    try out.append(arena, '"');
    if (random.boolean()) {
        try out.appendSlice(arena, ",\"city\":[");
        for (0..1 + random.uintLessThan(usize, 2)) |i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "\"{s} {s}\"", .{
                fuzz_vocabulary[random.uintLessThan(usize, fuzz_vocabulary.len)],
                fuzz_vocabulary[random.uintLessThan(usize, fuzz_vocabulary.len)],
            });
        }
        try out.append(arena, ']');
    }
    if (random.uintLessThan(u8, 5) != 0) try out.print(arena, ",\"country\":\"{s}\"", .{([_][]const u8{ "dk", "no", "se" })[random.uintLessThan(usize, 3)]});
    if (random.uintLessThan(u8, 5) != 0) try out.print(arena, ",\"rank\":{d}", .{@as(i64, random.uintLessThan(u8, 9)) - 3});
    if (random.uintLessThan(u8, 4) != 0) try out.print(arena, ",\"score\":{d}", .{([_]f64{ -1.5, 0, 0.25, 1.5, 3 })[random.uintLessThan(usize, 5)]});
    if (random.uintLessThan(u8, 4) != 0) try out.print(arena, ",\"at\":[{d},{d}]", .{ 55 + @as(f64, @floatFromInt(random.uintLessThan(u8, 40))) / 20, 12 + @as(f64, @floatFromInt(random.uintLessThan(u8, 40))) / 20 });
    if (random.boolean()) {
        try out.appendSlice(arena, ",\"tags\":[");
        for (0..random.uintLessThan(usize, 3)) |i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "\"{s}\"", .{([_][]const u8{ "a", "b", "c" })[random.uintLessThan(usize, 3)]});
        }
        try out.append(arena, ']');
    }
    if (random.uintLessThan(u8, 4) != 0) {
        try out.print(arena, ",\"emb\":[{d:.3},{d:.3},{d:.3},{d:.3}]", .{
            random.floatNorm(f32),
            random.floatNorm(f32),
            random.floatNorm(f32),
            random.floatNorm(f32),
        });
    }
    try out.append(arena, '}');
    return out.items;
}

/// Random puts, deletes, commits, flushes, merges and reopenings, some of them after dying
/// with changes that were never committed and rubbish at the end of the log. Whatever is
/// asked, the collection answers as one segment built from the model's documents does.
fn fuzzCollection(allocator: std.mem.Allocator, io: std.Io, random: std.Random, iterations: usize) !void {
    const Collection = search.collection.Collection;
    var schema = search.document.Schema{
        .fields = &fuzz_fields,
        .columns = &.{
            .{ .name = "country", .kind = .keyword },
            .{ .name = "rank", .kind = .int },
            .{ .name = "score", .kind = .float },
            .{ .name = "at", .kind = .geo },
            .{ .name = "tags", .kind = .keyword },
        },
    };
    var parent = try std.Io.Dir.cwd().createDirPathOpen(io, ".zig-cache/tmp/fuzz-collection", .{});
    defer parent.close(io);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        parent.deleteTree(io, "c") catch {};
        // How text is split is the collection's own, and must outlast a reopening.
        schema.text = ([_]search.analysis.Config{
            .{},
            .{},
            .{ .split = .whitespace },
            .{ .split = .whitespace, .separators = "-." },
            .{ .index_symbols = "+#" },
        })[random.uintLessThan(usize, 5)];
        const vec_specs = [_]search.vector.Spec{
            .{ .name = "emb", .dims = 4, .metric = .cosine, .quantization = .int8, .m = 8, .ef_construction = 32 },
        };
        schema.vectors = if (random.boolean()) &vec_specs else &.{};
        const options = search.collection.Options{
            .sync = false,
            .flush_docs = 1 + random.uintLessThan(usize, 12),
            .merge_factor = 2 + random.uintLessThan(usize, 3),
            .max_merged_docs = ([_]u32{ 6, 40, 1_000_000 })[random.uintLessThan(usize, 3)],
            .auto_merge = random.uintLessThan(u8, 4) != 0,
            .fresh_tail = ([_]usize{ 0, 2, 64 })[random.uintLessThan(usize, 3)],
            .background = random.boolean(),
        };
        var collection = try Collection.create(allocator, io, parent, "c", schema, options);
        var open = true;
        defer if (open) collection.close();

        var model = CollectionModel{};
        var committed = CollectionModel{};
        const ids = 4 + random.uintLessThan(usize, 36);
        var query_arena = std.heap.ArenaAllocator.init(allocator);
        defer query_arena.deinit();

        for (0..40 + random.uintLessThan(usize, 160)) |step| {
            const id = try std.fmt.allocPrint(arena, "d{d}", .{random.uintLessThan(usize, ids)});
            switch (random.uintLessThan(u8, 100)) {
                0...44 => {
                    const json = try collectionDoc(arena, random, id);
                    try collection.put(json);
                    _ = model.remove(id);
                    try model.docs.append(arena, .{ .id = id, .json = json });
                },
                45...59 => {
                    const was = try collection.delete(id);
                    if (was != model.remove(id)) return error.FuzzCollectionDelete;
                },
                60...69 => {
                    try collection.commit();
                    committed = try model.copy(arena);
                },
                70...74 => {
                    try collection.flush();
                    committed = try model.copy(arena);
                },
                75...76 => {
                    if (random.boolean()) try collection.merge() else try collection.settle();
                    committed = try model.copy(arena);
                },
                77 => {
                    try collection.optimize();
                    committed = try model.copy(arena);
                },
                78...84 => {
                    // Closed and opened: properly, or as a process that died.
                    const died = random.boolean();
                    if (!died) {
                        try collection.commit();
                        committed = try model.copy(arena);
                    }
                    var name_buf: [40]u8 = undefined;
                    const log_name = try std.fmt.bufPrint(&name_buf, "c/wal-{d}.log", .{collection.wal_id});
                    collection.close();
                    open = false;
                    if (died and random.boolean()) {
                        // What a write cut short leaves at the end of the log.
                        const file = try parent.openFile(io, log_name, .{ .mode = .read_write });
                        defer file.close(io);
                        var junk: [40]u8 = undefined;
                        random.bytes(&junk);
                        var len = 1 + random.uintLessThan(usize, junk.len);
                        switch (random.uintLessThan(u8, 3)) {
                            0 => {},
                            // The start of a record that looks right, and no more.
                            1 => std.mem.writeInt(u32, junk[0..4], 20, .little),
                            // A whole record to remove a document, but for its checksum.
                            else => {
                                const victim = try std.fmt.bufPrint(junk[9..], "d{d}", .{random.uintLessThan(usize, ids)});
                                std.mem.writeInt(u32, junk[0..4], @intCast(victim.len), .little);
                                junk[8] = 2;
                                len = 9 + victim.len;
                            },
                        }
                        try file.writePositionalAll(io, junk[0..len], try file.length(io));
                    }
                    collection = try Collection.open(allocator, io, parent, "c", options);
                    open = true;
                    model = try committed.copy(arena);
                },
                else => {
                    _ = query_arena.reset(.retain_capacity);
                    fuzzCollectionQuery(allocator, query_arena.allocator(), random, &collection, schema, &model) catch |err| {
                        std.debug.print("collection fuzz: step {d}, {d} documents, {d} segments, {d} fresh\n", .{ step, model.docs.items.len, collection.stats().segments, collection.stats().fresh });
                        return err;
                    };
                },
            }
            if (collection.stats().documents != model.docs.items.len) {
                std.debug.print("collection fuzz: step {d}: {d} documents, the model has {d}\n", .{ step, collection.stats().documents, model.docs.items.len });
                return error.FuzzCollectionCount;
            }
        }
        // Every document is there by its id, and no other.
        _ = query_arena.reset(.retain_capacity);
        for (0..ids) |n| {
            const id = try std.fmt.allocPrint(query_arena.allocator(), "d{d}", .{n});
            const got = try collection.get(query_arena.allocator(), id);
            var want: ?[]const u8 = null;
            for (model.docs.items) |doc| {
                if (std.mem.eql(u8, doc.id, id)) want = doc.json;
            }
            if ((got == null) != (want == null)) return error.FuzzCollectionGet;
            if (got != null and !std.mem.eql(u8, got.?, want.?)) return error.FuzzCollectionGet;
        }
    }
}

/// Whether the collection holds the documents of `model` and no others.
fn collectionIs(arena: std.mem.Allocator, collection: *search.collection.Collection, model: *const CollectionModel, ids: usize) !bool {
    if (collection.stats().documents != model.docs.items.len) return false;
    for (0..ids) |n| {
        const id = try std.fmt.allocPrint(arena, "d{d}", .{n});
        const got = try collection.get(arena, id);
        var want: ?[]const u8 = null;
        for (model.docs.items) |doc| {
            if (std.mem.eql(u8, doc.id, id)) want = doc.json;
        }
        if ((got == null) != (want == null)) return false;
        if (got != null and !std.mem.eql(u8, got.?, want.?)) return false;
    }
    return true;
}

/// Histories that end in a power cut, at a step of a commit, a flush or a merge. What the disk
/// is left holding (see `power.zig`) opens as a collection with everything that was committed
/// and, of what was not, the first few changes at most: and it answers as one segment of those
/// documents does.
fn fuzzPower(allocator: std.mem.Allocator, io: std.Io, random: std.Random, iterations: usize) !void {
    const Collection = search.collection.Collection;
    const schema = search.document.Schema{
        .fields = &fuzz_fields,
        .columns = &.{
            .{ .name = "country", .kind = .keyword },
            .{ .name = "rank", .kind = .int },
            .{ .name = "score", .kind = .float },
            .{ .name = "at", .kind = .geo },
            .{ .name = "tags", .kind = .keyword },
        },
    };
    var parent = try std.Io.Dir.cwd().createDirPathOpen(io, ".zig-cache/tmp/fuzz-power", .{});
    defer parent.close(io);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var cuts: usize = 0;
    for (0..iterations) |round| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        parent.deleteTree(io, "live") catch {};
        parent.deleteTree(io, "after") catch {};
        var live = try parent.createDirPathOpen(io, "live", .{ .open_options = .{ .iterate = true } });
        defer live.close(io);
        var after = try parent.createDirPathOpen(io, "after", .{});
        defer after.close(io);
        var tracker = try search.power.Tracker.init(allocator, io, live);
        defer tracker.deinit();
        tracker.arm(random.uintLessThan(u64, ([_]u64{ 12, 50, 160 })[random.uintLessThan(usize, 3)]), after, random);
        var options = search.collection.Options{
            .sync = true,
            .flush_docs = 1 + random.uintLessThan(usize, 12),
            .merge_factor = 2 + random.uintLessThan(usize, 3),
            .max_merged_docs = ([_]u32{ 6, 40, 1_000_000 })[random.uintLessThan(usize, 3)],
            .auto_merge = random.uintLessThan(u8, 4) != 0,
            .fresh_tail = ([_]usize{ 0, 2, 64 })[random.uintLessThan(usize, 3)],
            .power = &tracker,
        };

        // What the collection may hold after the cut: what was committed, and that with each
        // of the changes made since, in turn.
        var allowed: std.ArrayList(CollectionModel) = .empty;
        var model = CollectionModel{};
        try allowed.append(arena, model);
        const ids = 4 + random.uintLessThan(usize, 36);
        var made = false;
        history: {
            var collection = Collection.create(allocator, io, parent, "live", schema, options) catch |err| switch (err) {
                error.PowerCut => break :history,
                else => return err,
            };
            defer collection.close();
            made = true;
            for (0..30 + random.uintLessThan(usize, 120)) |_| {
                const id = try std.fmt.allocPrint(arena, "d{d}", .{random.uintLessThan(usize, ids)});
                const done: anyerror!void = switch (random.uintLessThan(u8, 100)) {
                    0...49 => {
                        const json = try collectionDoc(arena, random, id);
                        try collection.put(json);
                        _ = model.remove(id);
                        try model.docs.append(arena, .{ .id = id, .json = json });
                        try allowed.append(arena, try model.copy(arena));
                        continue;
                    },
                    50...64 => {
                        _ = try collection.delete(id);
                        _ = model.remove(id);
                        try allowed.append(arena, try model.copy(arena));
                        continue;
                    },
                    65...84 => collection.commit(),
                    85...92 => collection.flush(),
                    93...96 => collection.merge(),
                    97...98 => collection.settle(),
                    else => collection.optimize(),
                };
                done catch |err| switch (err) {
                    error.PowerCut => break :history,
                    else => return err,
                };
                // It is committed: nothing before it is allowed any more.
                allowed.clearRetainingCapacity();
                try allowed.append(arena, try model.copy(arena));
            }
        }
        if (!tracker.cut) continue;
        cuts += 1;

        options.power = null;
        options.sync = false;
        var collection = Collection.open(allocator, io, parent, "after", options) catch |err| {
            // Cut while it was being made, there may be no collection yet.
            if (err == error.NoCollection and !made) continue;
            std.debug.print("power fuzz: round {d}: after a cut at step {d}, it does not open: {t}\n", .{ round, tracker.steps, err });
            return err;
        };
        defer collection.close();
        const is: *const CollectionModel = for (allowed.items) |*state| {
            if (try collectionIs(arena, &collection, state, ids)) break state;
        } else {
            std.debug.print("power fuzz: round {d}: after a cut at step {d}, {d} documents: not what was committed ({d}), nor that with the first of the {d} changes since\n", .{
                round, tracker.steps, collection.stats().documents, allowed.items[0].docs.items.len, allowed.items.len - 1,
            });
            return error.FuzzPowerLost;
        };
        for (0..6) |_| try fuzzCollectionQuery(allocator, arena, random, &collection, schema, is);
        // And it goes on as a collection does.
        var next = try is.copy(arena);
        const json = try collectionDoc(arena, random, "d0");
        try collection.put(json);
        _ = next.remove("d0");
        try next.docs.append(arena, .{ .id = "d0", .json = json });
        try collection.optimize();
        if (!try collectionIs(arena, &collection, &next, ids)) return error.FuzzPowerAfter;
        try fuzzCollectionQuery(allocator, arena, random, &collection, schema, &next);
    }
    if (iterations >= 20 and cuts * 3 < iterations) return error.FuzzPowerTooFewCuts;
}

fn fuzzCollectionQuery(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    random: std.Random,
    collection: *search.collection.Collection,
    schema: search.document.Schema,
    model: *const CollectionModel,
) !void {
    const query = search.query;
    var text: std.ArrayList(u8) = .empty;
    for (0..random.uintLessThan(usize, 4)) |_| {
        const pick = random.uintLessThan(usize, fuzz_vocabulary.len + fuzz_misspelt.len);
        try text.appendSlice(arena, if (pick < fuzz_vocabulary.len) fuzz_vocabulary[pick] else fuzz_misspelt[pick - fuzz_vocabulary.len]);
        try text.append(arena, ' ');
    }
    var rules = segment_mod.default_rules;
    if (random.boolean()) random.shuffle(segment_mod.Rule, &rules);
    var options = query.Options{
        .search = .{
            .rules = rules,
            .prefix = random.boolean(),
            .typos = random.uintLessThan(u8, 3),
            .typos_below = ([_]usize{ 1, 3, std.math.maxInt(usize) })[random.uintLessThan(usize, 3)],
            .drop_words = random.uintLessThan(u8, 4) != 0,
            .split_join = random.uintLessThan(u8, 4) != 0,
        },
        .offset = random.uintLessThan(usize, 4),
        .limit = random.uintLessThan(usize, 12),
        .count = random.uintLessThan(u8, 4) == 0,
        .group_limit = 1 + random.uintLessThan(usize, 3),
    };
    const filter_text = collection_filters[random.uintLessThan(usize, collection_filters.len)];
    options.filter = try search.filter.parse(arena, filter_text, null);
    const sort_choices = [_]query.SortBy{
        .relevance,
        .{ .column = .{ .name = "rank" } },
        .{ .column = .{ .name = "rank", .descending = true } },
        .{ .column = .{ .name = "score" } },
        .{ .column = .{ .name = "score", .descending = true } },
        .{ .column = .{ .name = "country" } },
        .{ .column = .{ .name = "tags", .descending = true } },
        .{ .distance = .{ .column = "at", .from = .{ 55.7, 12.6 } } },
        .{ .distance = .{ .column = "at", .from = .{ 56, 13 }, .descending = true } },
    };
    var sort_by: [2]query.SortBy = undefined;
    const sort_count = random.uintLessThan(usize, 3);
    for (sort_by[0..sort_count]) |*by| by.* = sort_choices[random.uintLessThan(usize, sort_choices.len)];
    options.sort = sort_by[0..sort_count];
    const facet_choices = [_]query.FacetRequest{ .{ .column = "country", .limit = 2 }, .{ .column = "rank" }, .{ .column = "tags" }, .{ .column = "score", .limit = 1 } };
    var facet_requests: [2]query.FacetRequest = undefined;
    const facet_count = if (random.uintLessThan(u8, 3) == 0) 1 + random.uintLessThan(usize, 2) else 0;
    for (facet_requests[0..facet_count]) |*request| request.* = facet_choices[random.uintLessThan(usize, facet_choices.len)];
    options.facets = facet_requests[0..facet_count];
    const infix_choices = [_]segment_mod.Infix{ .off, .off, .off, .always, .fallback };
    options.search.infix = infix_choices[random.uintLessThan(usize, infix_choices.len)];
    // Occasionally pass multi-word synonym alternatives to fuzz exact union counts/facets/groups.
    var alts_buf: [2][]const u8 = undefined;
    if (text.items.len > 0 and random.uintLessThan(u8, 6) == 0) {
        const alt_count = 1 + random.uintLessThan(usize, 2);
        for (0..alt_count) |ai| {
            var alt_text: std.ArrayList(u8) = .empty;
            for (0..1 + random.uintLessThan(usize, 2)) |_| {
                const pick = random.uintLessThan(usize, fuzz_vocabulary.len);
                try alt_text.appendSlice(arena, fuzz_vocabulary[pick]);
                try alt_text.append(arena, ' ');
            }
            alts_buf[ai] = alt_text.items;
        }
        options.alternatives = alts_buf[0..alt_count];
    }
    const cgroup_cols = [_][]const u8{ "country", "rank", "tags", "score" };
    var cgroup_buf: [2][]const u8 = undefined;
    const cgroup_mode = random.uintLessThan(u8, 7);
    if (cgroup_mode == 3 or cgroup_mode == 4) {
        options.group_by = cgroup_cols[random.uintLessThan(usize, cgroup_cols.len)];
    } else if (cgroup_mode == 5 or cgroup_mode == 6) {
        cgroup_buf[0] = cgroup_cols[random.uintLessThan(usize, cgroup_cols.len)];
        cgroup_buf[1] = cgroup_cols[random.uintLessThan(usize, cgroup_cols.len)];
        options.group_by_fields = cgroup_buf[0..2];
    }
    options.group_missing_values = random.boolean();

    // Occasionally apply `without` or `only` document ID restrictions.
    var id_list_buf: [3][]const u8 = undefined;
    if (model.docs.items.len > 0 and random.uintLessThan(u8, 5) == 0) {
        const k = 1 + random.uintLessThan(usize, @min(@as(usize, 3), model.docs.items.len));
        for (0..k) |idx| {
            id_list_buf[idx] = model.docs.items[random.uintLessThan(usize, model.docs.items.len)].id;
        }
        if (random.boolean()) {
            options.without = id_list_buf[0..k];
        } else {
            options.only = id_list_buf[0..k];
        }
    }

    const got = try collection.search(arena, text.items, options);

    // Also exercise vectorFind across multi-segment merges/deletes once `search` has refreshed the view.
    if (schema.vectors.len > 0 and model.docs.items.len > 0 and random.uintLessThan(u8, 3) == 0) {
        const qv = [4]f32{ random.floatNorm(f32), random.floatNorm(f32), random.floatNorm(f32), random.floatNorm(f32) };
        const vres = try collection.vectorFind(arena, "emb", &qv, .{ .k = 5, .ef = 24 });
        for (vres.hits) |vhit| {
            var exists = false;
            for (model.docs.items) |doc| {
                if (std.mem.eql(u8, doc.json, vhit.document)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) return error.FuzzCollectionVectorGhost;
        }
    }

    const fail = struct {
        fn because(what: anyerror, query_text: []const u8, filter: []const u8, with: query.Options) anyerror {
            std.debug.print("collection query '{s}' filter '{s}' sort {any} facets {d} group {?s} gfields {d} gmiss {} infix {} alts {d} without {d} only {} offset {d} limit {d} count {} prefix {} typos {d} below {d} drop {} sj {}\n", .{
                query_text,         filter,            with.sort,               with.facets.len,        with.group_by,          with.group_by_fields.len, with.group_missing_values, with.search.infix, with.alternatives.len, with.without.len, with.only != null, with.offset, with.limit, with.count,
                with.search.prefix, with.search.typos, with.search.typos_below, with.search.drop_words, with.search.split_join,
            });
            return what;
        }
    }.because;

    if (model.docs.items.len == 0) {
        if (got.hits.len != 0 or got.found != 0) return fail(error.FuzzCollectionEmpty, text.items, filter_text, options);
        return;
    }
    // One segment of the same documents in the same order.
    var builder = try segment_mod.Builder.init(allocator, schema.fields, schema.text);
    defer builder.deinit();
    try builder.setColumns(schema.columns);
    for (model.docs.items) |doc| {
        const read = try search.document.read(arena, schema, doc.json);
        _ = try builder.addWith(doc.json, read.values, read.column_values);
    }
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    var one = try segment_mod.Segment.init(allocator, bytes);
    defer one.deinit(allocator);
    var one_options = options;
    one_options.without = &.{};
    one_options.only = null;
    if (options.without.len > 0 or options.only != null) {
        const words_needed = (model.docs.items.len + 63) / 64;
        const del_bits = try arena.alloc(u64, words_needed);
        @memset(del_bits, 0);
        var del_count: usize = 0;
        for (model.docs.items, 0..) |doc, di| {
            var excluded = false;
            if (options.without.len > 0) {
                for (options.without) |wid| {
                    if (std.mem.eql(u8, wid, doc.id)) {
                        excluded = true;
                        break;
                    }
                }
            }
            if (!excluded) if (options.only) |only_ids| {
                excluded = true;
                for (only_ids) |oid| {
                    if (std.mem.eql(u8, oid, doc.id)) {
                        excluded = false;
                        break;
                    }
                }
            };
            if (excluded) {
                del_bits[di / 64] |= @as(u64, 1) << @intCast(di % 64);
                del_count += 1;
            }
        }
        if (del_count > 0) one_options.deleted = .{ .bits = del_bits, .count = @intCast(del_count) };
    }
    const want = try query.run(arena, &one, text.items, one_options);

    if (got.hits.len != want.docs.len) {
        std.debug.print("want {d} documents, got {d}\n", .{ want.docs.len, got.hits.len });
        return fail(error.FuzzCollectionPage, text.items, filter_text, options);
    }
    for (got.hits, want.docs, want.scores, 0..) |hit, doc, score, place| {
        if (!std.mem.eql(u8, hit.document, model.docs.items[doc].json)) {
            std.debug.print("place {d}: want {s}\n got {s}\n", .{ place, model.docs.items[doc].json, hit.document });
            return fail(error.FuzzCollectionDocs, text.items, filter_text, options);
        }
        if (hit.score.missing != score.missing or hit.score.keyBy(rules) != score.keyBy(rules)) {
            std.debug.print("place {d}: want {any}\n got {any}\n", .{ place, score, hit.score });
            return fail(error.FuzzCollectionScores, text.items, filter_text, options);
        }
    }
    if (want.found_exact and got.found_exact and want.found != got.found) return fail(error.FuzzCollectionFound, text.items, filter_text, options);
    if (want.found_exact and got.found > want.found) return fail(error.FuzzCollectionFound, text.items, filter_text, options);
    if ((facet_count > 0 or query.hasGroup(options) or options.count) and !got.found_exact) return fail(error.FuzzCollectionNotCounted, text.items, filter_text, options);
    if (query.hasGroup(options)) {
        if (got.found_groups != want.found_groups or got.groups.len != want.groups.len) return fail(error.FuzzCollectionGroups, text.items, filter_text, options);
        for (got.groups, want.groups) |a, b| {
            if (a.first != b.first or a.len != b.len or a.total != b.total) return fail(error.FuzzCollectionGroups, text.items, filter_text, options);
        }
    }
    for (got.facets, want.facets) |a, b| {
        if (a.distinct != b.distinct or a.values.len != b.values.len) return fail(error.FuzzCollectionFacets, text.items, filter_text, options);
        for (a.values, b.values) |x, y| {
            const same = switch (x.value) {
                .keyword => |value| std.mem.eql(u8, value, y.value.keyword),
                .int => |value| value == y.value.int,
                .float => |value| @as(u64, @bitCast(value)) == @as(u64, @bitCast(y.value.float)),
            };
            if (!same or x.count != y.count) return fail(error.FuzzCollectionFacets, text.items, filter_text, options);
        }
        if ((a.stats == null) != (b.stats == null)) return fail(error.FuzzCollectionFacets, text.items, filter_text, options);
        if (a.stats) |stats| {
            const other = b.stats.?;
            if (stats.count != other.count or stats.min != other.min or stats.max != other.max or @abs(stats.sum - other.sum) > 1e-9) return fail(error.FuzzCollectionFacets, text.items, filter_text, options);
        }
    }
}

/// Random HNSW vector indexes, filtered kNN vs exact oracle, and corrupt-byte resilience.
fn fuzzVector(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const vector = search.vector;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const dims: u16 = switch (random.uintLessThan(u8, 4)) {
            0 => 4,
            1 => 16,
            2 => 32,
            else => 64,
        };
        const metric: vector.Metric = switch (random.uintLessThan(u8, 3)) {
            0 => .cosine,
            1 => .dot,
            else => .l2,
        };
        const quant: vector.Quantization = switch (random.uintLessThan(u8, 5)) {
            0 => .int8,
            1 => .binary,
            2 => .f16,
            3 => .sq4,
            else => .f32,
        };
        // Exercise HNSW graph traversal (> 64 vectors) on every iteration!
        const n: usize = 100 + random.uintLessThan(usize, 300);

        var builder = vector.Builder.init(allocator, .{
            .name = "v",
            .dims = dims,
            .metric = metric,
            .quantization = quant,
            .m = 8,
            .ef_construction = 32,
        });
        defer builder.deinit();

        const buf = try arena.alloc(f32, dims);
        for (0..n) |i| {
            for (buf) |*x| x.* = random.floatNorm(f32);
            try builder.add(@intCast(i * 3), buf);
        }
        const bytes = try builder.finish(allocator);
        defer allocator.free(bytes);

        const idx = try vector.Index.open(bytes);
        if (idx.count != n) return error.FuzzVectorCount;

        for (buf) |*x| x.* = random.floatNorm(f32);
        const mask_mod: u32 = 1 + random.uintLessThan(u32, 5);
        const Mask = struct {
            m: u32,
            fn passes(ctx: *const anyopaque, doc: u32) bool {
                const self: *const @This() = @ptrCast(@alignCast(ctx));
                return doc % self.m == 0;
            }
        };
        const mask = Mask{ .m = mask_mod };
        const allow: vector.Allow = .{ .context = &mask, .passes = Mask.passes };
        const k: usize = 1 + random.uintLessThan(usize, 10);
        const got = try idx.search(arena, buf, k, .{ .ef = 32, .allow = allow });
        const exact = try idx.exactSearch(arena, buf, k, allow);
        if (got.len != exact.len) return error.FuzzVectorFilterCount;
        for (got) |h| {
            if (!allow.passes(allow.context, h.doc)) return error.FuzzVectorFilterViolation;
        }
        // Damaged header, truncated prefixes, and interior byte flips must never panic or read OOB.
        if (bytes.len > 16) {
            const bad = try arena.dupe(u8, bytes);
            bad[0] ^= 0xff;
            if (vector.Index.open(bad)) |_| return error.FuzzVectorCorruptAccepted else |_| {}
            _ = vector.Index.open(bytes[0 .. bytes.len / 2]) catch {};

            // Interior byte mutations (header fields, CSR offsets, neighbor lists, payloads).
            for (0..6) |_| {
                const mut = try arena.dupe(u8, bytes);
                for (0..1 + random.uintLessThan(usize, 4)) |_| {
                    mut[random.uintLessThan(usize, mut.len)] = random.int(u8);
                }
                if (vector.Index.open(mut)) |mut_idx| {
                    _ = mut_idx.search(arena, buf, 4, .{ .ef = 16 }) catch {};
                } else |_| {}
            }
        }
    }
}

/// Arbitrary bytes and grammar-mutated filter expressions must parse or return an error cleanly,
/// never panicking, overflowing the stack, or reading out of bounds.
fn fuzzFilterRaw(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const tokens = [_][]const u8{
        "country",     "rank",     "at",      "tags", "AND", "OR",   "NOT", "(",  ")",      "[",    "]",    ",",
        "=",           "!=",       ">",       ">=",   "<",   "<=",   "IN",  "TO", "EXISTS", "IS",   "NULL", "EMPTY",
        "geo_radius(", "geo_box(", "\"str\"", "'s'",  "123", "-4.5", " ",   "\t", "\n",     "\\\"",
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var raw: [256]u8 = undefined;
    var expr_buf: std.ArrayList(u8) = .empty;
    defer expr_buf.deinit(allocator);

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        if (random.boolean()) {
            const len = random.uintLessThan(usize, raw.len + 1);
            random.bytes(raw[0..len]);
            _ = search.filter.parse(arena, raw[0..len], null) catch {};
        } else {
            expr_buf.clearRetainingCapacity();
            const n_toks = 1 + random.uintLessThan(usize, 48);
            for (0..n_toks) |_| {
                try expr_buf.appendSlice(allocator, tokens[random.uintLessThan(usize, tokens.len)]);
                if (random.boolean()) try expr_buf.append(allocator, ' ');
            }
            _ = search.filter.parse(arena, expr_buf.items, null) catch {};
        }
    }
}

/// Deterministic 3-node Raft cluster fuzzer: random elections, Pre-Votes, proposals, drops,
/// reorders, partitions, compactions, and crash restarts verifying Election Safety, Log Matching,
/// and State Machine Safety on every step.
fn fuzzRaft(allocator: std.mem.Allocator, io: std.Io, random: std.Random, iterations: usize) !void {
    const raft = search.raft;
    const specs = [_]raft.PeerSpec{
        .{ .id = 1, .url = "http://127.0.0.1:19101" },
        .{ .id = 2, .url = "http://127.0.0.1:19102" },
        .{ .id = 3, .url = "http://127.0.0.1:19103" },
    };
    var parent = try std.Io.Dir.cwd().createDirPathOpen(io, ".zig-cache/tmp/fuzz-raft", .{});
    defer parent.close(io);

    const Committed = struct { term: u64, kind: raft.CommandKind, payload: []u8 };

    for (0..iterations) |_| {
        var nodes: [3]raft.Node = undefined;
        var dirs: [3]std.Io.Dir = undefined;
        const names = [_][]const u8{ "n1", "n2", "n3" };
        for (0..3) |i| {
            parent.deleteTree(io, names[i]) catch {};
            dirs[i] = try parent.createDirPathOpen(io, names[i], .{});
            nodes[i] = try raft.Node.init(allocator, .{ .node_id = i + 1, .peers = &specs });
        }
        defer for (0..3) |i| {
            nodes[i].deinit();
            dirs[i].close(io);
        };

        var committed_truth = std.AutoHashMapUnmanaged(u64, Committed){};
        defer {
            var it = committed_truth.valueIterator();
            while (it.next()) |v| allocator.free(v.payload);
            committed_truth.deinit(allocator);
        }
        var term_leaders = std.AutoHashMapUnmanaged(u64, u64){};
        defer term_leaders.deinit(allocator);

        var partitioned: [3]bool = .{ false, false, false };
        var seq: u64 = 0;
        for (0..120) |_| {
            const action = random.uintLessThan(u8, 100);
            const i = random.uintLessThan(usize, 3);
            if (action < 12) {
                // Pre-Vote probe (never disrupts terms).
                const pv = nodes[i].startPreVote();
                for (0..3) |j| {
                    if (j == i or partitioned[i] or partitioned[j]) continue;
                    if (random.uintLessThan(u8, 5) == 0) continue; // random drop
                    const before_term = nodes[j].current_term;
                    const before_vote = nodes[j].voted_for;
                    _ = nodes[j].handleRequestVote(pv);
                    if (nodes[j].current_term != before_term or nodes[j].voted_for != before_vote) {
                        return error.FuzzRaftPreVoteMutated;
                    }
                }
            } else if (action < 24) {
                // Start real election and deliver RequestVote to reachable peers.
                const rv = nodes[i].startElection();
                try nodes[i].save(io, dirs[i]);
                for (0..3) |j| {
                    if (j == i or partitioned[i] or partitioned[j]) continue;
                    if (random.uintLessThan(u8, 4) == 0) continue; // drop
                    const rep = nodes[j].handleRequestVote(rv);
                    try nodes[j].save(io, dirs[j]);
                    if (random.uintLessThan(u8, 4) != 0) {
                        _ = nodes[i].handleVoteReply(j + 1, rep);
                    }
                }
            } else if (action < 52) {
                // Propose on leader if node i is leader.
                if (nodes[i].role == .leader) {
                    seq += 1;
                    var pbuf: [32]u8 = undefined;
                    const payload = std.fmt.bufPrint(&pbuf, "{{\"id\":\"{d}\"}}", .{seq}) catch unreachable;
                    const kind: raft.CommandKind = if (random.boolean()) .upsert_doc else .delete_doc;
                    _ = try nodes[i].propose(kind, "default", "items", payload);
                    try nodes[i].save(io, dirs[i]);
                }
            } else if (action < 85) {
                // Replicate AppendEntries from leader i to random peer j.
                if (nodes[i].role == .leader) {
                    const j = (i + 1 + random.uintLessThan(usize, 2)) % 3;
                    if (!partitioned[i] and !partitioned[j] and nodes[i].needsSnapshot(j + 1)) {
                        // Too far behind for the log: it is given the state after some entry.
                        const at = nodes[i].last_applied;
                        const rep = nodes[j].handleInstallSnapshot(.{
                            .term = nodes[i].current_term,
                            .leader_id = i + 1,
                            .last_included_index = at,
                            .last_included_term = nodes[i].termAt(at) orelse return error.FuzzRaftTermLost,
                        });
                        try nodes[j].save(io, dirs[j]);
                        if (random.boolean()) nodes[i].handleSnapshotReply(j + 1, rep);
                    } else if (!partitioned[i] and !partitioned[j]) {
                        if (nodes[i].buildHeartbeat(j + 1)) |beat| {
                            nodes[i].handleHeartbeatReply(j + 1, try nodes[j].handleAppendEntries(beat));
                            try nodes[j].save(io, dirs[j]);
                            if (nodes[i].role != .leader) continue;
                        }
                        const ae = try nodes[i].buildAppendEntries(j + 1);
                        const rep = try nodes[j].handleAppendEntries(ae);
                        try nodes[j].save(io, dirs[j]);
                        if (random.uintLessThan(u8, 5) != 0) {
                            nodes[i].handleAppendReply(j + 1, rep);
                        }
                    }
                }
            } else if (action < 92) {
                // Toggle partition or heal all.
                if (random.boolean()) {
                    partitioned = .{ false, false, false };
                } else {
                    partitioned = .{ false, false, false };
                    partitioned[i] = true;
                }
            } else if (action < 96) {
                // Compact applied log on node i.
                if (nodes[i].last_applied > nodes[i].base_index) {
                    nodes[i].compact(nodes[i].last_applied);
                    try nodes[i].save(io, dirs[i]);
                }
            } else {
                // Crash-restart node i, now and then with half a write at the end of its log.
                if (random.boolean()) try nodes[i].save(io, dirs[i]);
                if (nodes[i].store.file) |file| if (random.boolean()) {
                    var rubbish: [40]u8 = undefined;
                    random.bytes(&rubbish);
                    // As a frame begins.
                    if (random.boolean()) rubbish[0..8].* = nodes[i].store.salt;
                    try file.writePositionalAll(io, rubbish[0 .. 1 + random.uintLessThan(usize, rubbish.len)], nodes[i].store.end);
                };
                nodes[i].deinit();
                nodes[i] = try raft.Node.init(allocator, .{ .node_id = i + 1, .peers = &specs });
                try nodes[i].load(io, dirs[i]);
            }

            // Invariant 1: Election Safety (at most 1 leader per term).
            for (0..3) |k| {
                if (nodes[k].role == .leader) {
                    const gop = try term_leaders.getOrPut(allocator, nodes[k].current_term);
                    if (gop.found_existing) {
                        if (gop.value_ptr.* != nodes[k].node_id) return error.FuzzRaftElectionSafety;
                    } else {
                        gop.value_ptr.* = nodes[k].node_id;
                    }
                }
            }

            // Invariant 2: State Machine Safety (committed entries at index idx match across all nodes).
            for (0..3) |k| {
                for (nodes[k].takeCommitted()) |entry| {
                    const gop = try committed_truth.getOrPut(allocator, entry.index);
                    if (gop.found_existing) {
                        if (gop.value_ptr.term != entry.term or
                            gop.value_ptr.kind != entry.kind or
                            !std.mem.eql(u8, gop.value_ptr.payload, entry.payload))
                        {
                            return error.FuzzRaftStateMachineSafety;
                        }
                    } else {
                        gop.value_ptr.* = .{
                            .term = entry.term,
                            .kind = entry.kind,
                            .payload = try allocator.dupe(u8, entry.payload),
                        };
                    }
                }
            }

            // Invariant 3: Log Matching (identical index & term across two nodes => identical payload).
            for (0..3) |a_idx| {
                for (a_idx + 1..3) |b_idx| {
                    for (nodes[a_idx].log.items) |ea| {
                        if (ea.index <= nodes[b_idx].base_index or ea.index > nodes[b_idx].lastLogIndex()) continue;
                        const eb = nodes[b_idx].log.items[@intCast(ea.index - nodes[b_idx].base_index - 1)];
                        if (ea.term == eb.term) {
                            if (ea.kind != eb.kind or !std.mem.eql(u8, ea.payload, eb.payload)) {
                                return error.FuzzRaftLogMatching;
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Fuzzes Wave 8.1 boolean syntax (`OR`, `-negation`, `field:term`, `*`/`?` wildcards, `"phrase"~N`),
/// BM25F weighted scoring, and `Segment.explain` over random segments and query strings.
fn fuzzQuerySyntaxAndBm25(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const seg_mod = search.segment;
    const query_mod = search.query;
    const vocab = [_][]const u8{ "apple", "banana", "carrot", "delta", "echo", "fox", "grape", "hotel" };
    const syntax_pieces = [_][]const u8{
        "apple",           "banana",     "carrot", "delta",  "-apple", "-delta",           "OR",
        "title:apple",     "body:delta", "ap*",    "c?rrot", "*an*",   "\"apple banana\"", "\"apple carrot\"~2",
        "\"delta fox\"~0",
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var builder = try seg_mod.Builder.init(allocator, &.{ "title", "body" }, .{});
        defer builder.deinit();
        const docs_n = 5 + random.uintLessThan(usize, 25);
        for (0..docs_n) |d| {
            var t_buf: std.ArrayList(u8) = .empty;
            var b_buf: std.ArrayList(u8) = .empty;
            const tw = 1 + random.uintLessThan(usize, 5);
            const bw = 1 + random.uintLessThan(usize, 6);
            for (0..tw) |i| {
                if (i > 0) try t_buf.append(arena, ' ');
                try t_buf.appendSlice(arena, vocab[random.uintLessThan(usize, vocab.len)]);
            }
            for (0..bw) |i| {
                if (i > 0) try b_buf.append(arena, ' ');
                try b_buf.appendSlice(arena, vocab[random.uintLessThan(usize, vocab.len)]);
            }
            const json = try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\"}}", .{d});
            _ = try builder.add(json, &.{ t_buf.items, b_buf.items });
        }
        const bytes = try builder.finish();
        defer allocator.free(bytes);
        var seg = try seg_mod.Segment.init(allocator, bytes);
        defer seg.deinit(allocator);

        var q_buf: std.ArrayList(u8) = .empty;
        for (0..8) |_| {
            q_buf.clearRetainingCapacity();
            const parts = 1 + random.uintLessThan(usize, 4);
            for (0..parts) |pi| {
                if (pi > 0) try q_buf.append(arena, ' ');
                try q_buf.appendSlice(arena, syntax_pieces[random.uintLessThan(usize, syntax_pieces.len)]);
            }
            const res = try query_mod.run(arena, &seg, q_buf.items, .{
                .search = .{
                    .bm25 = random.boolean(),
                    .field_weights = if (random.boolean()) &.{ 3.0, 1.0 } else &.{},
                },
                .limit = 10,
                .count = true,
            });
            if (res.docs.len > 0) {
                _ = try seg.explain(arena, q_buf.items, res.docs[0], .{ .bm25 = true, .field_weights = &.{ 3.0, 1.0 } });
            }
        }
    }
}
