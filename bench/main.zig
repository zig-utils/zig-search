//! `zig build bench [-- <results.json>]`: benchmarks with zig-bench, writing a JSON result file
//! (default `zig-out/bench.json`) that CI can compare against a stored baseline.
const std = @import("std");
const bench = @import("bench");
const search = @import("search");

var text: [64 * 1024]u8 = undefined;
var sink: u64 = 0;

fn tokenize64k() void {
    var tokenizer = search.analysis.Tokenizer.init(&text, .{});
    var buf: [search.analysis.max_token_len]u8 = undefined;
    while (tokenizer.next(&buf)) |token| sink +%= token.text.len;
}

// A dictionary of 200,000 made-up terms and a posting list of a million documents.
var dictionary: search.fst.Fst = undefined;
var terms: [][]const u8 = undefined;
var encoded_postings: []const u8 = undefined;

fn fstGet1000() void {
    var i: usize = 0;
    while (i < terms.len) : (i += terms.len / 1000) sink +%= dictionary.get(terms[i]) orelse 0;
}

fn fstPrefix2Letters() void {
    const automaton = search.fst.Prefix{ .prefix = "st" };
    var stream = dictionary.search(&automaton);
    while (stream.next()) |entry| sink +%= entry.value;
}

fn postingsScan1M() void {
    var it = search.postings.Iterator.init(encoded_postings);
    while (it.next() != search.postings.no_more) sink +%= it.doc;
}

fn postingsAdvance10k() void {
    var it = search.postings.Iterator.init(encoded_postings);
    var target: u32 = 0;
    while (it.advance(target) != search.postings.no_more) target = it.doc + 300;
}

fn buildFixtures(allocator: std.mem.Allocator) !void {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    const syllables = [_][]const u8{ "st", "ra", "sse", "main", "ave", "nue", "rue", "de", "la", "ber", "lin", "park", "hill", "oak", "ton", "ville", "burg", "ford", "wood", "lake" };

    var list: std.ArrayList([]const u8) = .empty;
    for (0..260_000) |_| {
        var buf: [40]u8 = undefined;
        var len: usize = 0;
        for (0..2 + random.uintLessThan(usize, 4)) |_| {
            const syllable = syllables[random.uintLessThan(usize, syllables.len)];
            @memcpy(buf[len..][0..syllable.len], syllable);
            len += syllable.len;
        }
        if (random.boolean()) {
            buf[len] = 'a' + random.uintLessThan(u8, 26);
            len += 1;
        }
        try list.append(allocator, try allocator.dupe(u8, buf[0..len]));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var builder = try search.fst.Builder.init(allocator, .{});
    var unique: std.ArrayList([]const u8) = .empty;
    for (list.items) |term| {
        if (unique.items.len > 0 and std.mem.eql(u8, unique.items[unique.items.len - 1], term)) continue;
        try unique.append(allocator, term);
        try builder.insert(term, unique.items.len * 37);
    }
    terms = unique.items;
    dictionary = try search.fst.Fst.init(try builder.finish());

    const docs = try allocator.alloc(u32, 1_000_000);
    var doc: u32 = 0;
    for (docs) |*slot| {
        slot.* = doc;
        doc += 1 + random.uintLessThan(u32, 30);
    }
    var encoded: std.ArrayList(u8) = .empty;
    try search.postings.encode(allocator, docs, &encoded);
    encoded_postings = encoded.items;

    var term_bytes: usize = 0;
    for (terms) |term| term_bytes += term.len;
    std.debug.print("fixtures: {d} terms ({d} bytes) in a {d}-byte dictionary; 1,000,000 postings in {d} bytes\n", .{ terms.len, term_bytes, dictionary.data.len, encoded_postings.len });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_path = if (args.len > 1) args[1] else "zig-out/bench.json";

    if (std.fs.path.dirname(out_path)) |dir| try std.Io.Dir.cwd().createDirPath(init.io, dir);

    // Street-like text: short words, some accented, separated by spaces and commas.
    const words = [_][]const u8{ "Rue", "de", "la", "République", "Straße", "Main", "St", "42", "Élysée", "Łódź", "Avenue", "north" };
    var prng = std.Random.DefaultPrng.init(42);
    var len: usize = 0;
    while (true) {
        const word = words[prng.random().uintLessThan(usize, words.len)];
        if (len + word.len + 2 > text.len) break;
        @memcpy(text[len..][0..word.len], word);
        len += word.len;
        text[len] = if (prng.random().uintLessThan(u8, 8) == 0) ',' else ' ';
        len += 1;
    }
    @memset(text[len..], ' ');

    try buildFixtures(init.arena.allocator());

    var suite = bench.BenchmarkSuite.init(init.gpa, init.io);
    defer suite.deinit();
    try suite.add("tokenize 64 KiB of street text", tokenize64k);
    try suite.add("dictionary: 1,000 lookups", fstGet1000);
    try suite.add("dictionary: every term under a 2-letter prefix", fstPrefix2Letters);
    try suite.add("postings: scan 1,000,000 documents", postingsScan1M);
    try suite.add("postings: advance through 1,000,000 in steps of 300", postingsAdvance10k);
    suite.setBaseline(out_path);
    try suite.run();
    std.mem.doNotOptimizeAway(sink);
}
