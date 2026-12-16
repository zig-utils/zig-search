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

/// A segment search must return exactly what a scan of every document would.
fn fuzzSegment(allocator: std.mem.Allocator, random: std.Random, iterations: usize) !void {
    const segment_mod = search.segment;
    // Words that are prefixes of one another, so prefix search has something to get wrong.
    const vocabulary = [_][]const u8{ "m", "ma", "main", "maine", "mainz", "st", "street", "strasse", "rue", "ruelle", "de", "la", "park", "paris", "berlin", "b", "oak", "oaks", "1", "12", "123" };
    const field_names = [_][]const u8{ "name", "city" };
    const max_words = 4;
    const Doc = struct { words: [field_names.len][max_words]u8, counts: [field_names.len]u8 };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    for (0..iterations) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const docs = try arena.alloc(Doc, random.uintLessThan(usize, 600));
        var builder = try segment_mod.Builder.init(arena, &field_names, .{});
        var text: std.ArrayList(u8) = .empty;
        for (docs) |*doc| {
            var values: [field_names.len][]const u8 = undefined;
            for (&values, 0..) |*value, f| {
                doc.counts[f] = random.uintLessThan(u8, max_words + 1);
                text.clearRetainingCapacity();
                for (doc.words[f][0..doc.counts[f]]) |*word| {
                    word.* = random.uintLessThan(u8, vocabulary.len);
                    try text.appendSlice(arena, vocabulary[word.*]);
                    try text.append(arena, ' ');
                }
                value.* = try arena.dupe(u8, text.items);
            }
            _ = try builder.add("", &values);
        }
        const bytes = try builder.finish();
        var segment = try segment_mod.Segment.init(arena, bytes);

        for (0..30) |_| {
            var query_words: [3]u8 = undefined;
            const query_len = 1 + random.uintLessThan(usize, query_words.len);
            text.clearRetainingCapacity();
            for (query_words[0..query_len]) |*word| {
                word.* = random.uintLessThan(u8, vocabulary.len);
                try text.appendSlice(arena, vocabulary[word.*]);
                try text.append(arena, ' ');
            }
            const prefix = random.boolean();
            const limit = 1 + random.uintLessThan(usize, 50);
            const only: ?usize = if (random.boolean()) random.uintLessThan(usize, field_names.len) else null;
            const fields: []const []const u8 = if (only) |f| field_names[f..][0..1] else &.{};

            const result = try segment.search(arena, text.items, .{ .prefix = prefix, .limit = limit, .fields = fields });

            var expected: usize = 0;
            var matches: usize = 0;
            for (docs, 0..) |doc, id| {
                var all = true;
                for (query_words[0..query_len], 0..) |wanted, i| {
                    const as_prefix = prefix and i == query_len - 1;
                    var found = false;
                    for (0..field_names.len) |f| {
                        if (only != null and only.? != f) continue;
                        for (doc.words[f][0..doc.counts[f]]) |have| {
                            const hit = if (as_prefix)
                                std.mem.startsWith(u8, vocabulary[have], vocabulary[wanted])
                            else
                                have == wanted;
                            if (hit) found = true;
                        }
                    }
                    if (!found) all = false;
                }
                if (!all) continue;
                matches += 1;
                if (expected < limit) {
                    if (expected >= result.docs.len or result.docs[expected] != id) return error.FuzzSegmentMismatch;
                    expected += 1;
                }
            }
            if (result.docs.len != expected) return error.FuzzSegmentExtra;
            if (result.complete != (matches <= limit)) return error.FuzzSegmentComplete;
        }
    }
}
