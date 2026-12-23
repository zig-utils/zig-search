//! `zig build bench [-- <results.json>]`: engine micro-benchmarks with zig-bench, writing a JSON
//! result file (default `zig-out/bench.json`) that tracks every hot inner loop.
const std = @import("std");
const bench = @import("bench");
const search = @import("search");

var text: [64 * 1024]u8 = undefined;
var sink: u64 = 0;

// Fixtures populated once before the suite runs.
var dictionary: search.fst.Fst = undefined;
var terms: [][]const u8 = undefined;
var encoded_postings: []const u8 = undefined;
var lz4_raw: [8192]u8 = undefined;
var lz4_packed: []const u8 = undefined;
var lz4_out: [8192]u8 = undefined;
var lz4_comp_buf: [64 * 1024]u8 = undefined;
var json_docs: [][]const u8 = undefined;
var doc_schema: search.document.Schema = undefined;
var doc_arena_buf: [128 * 1024]u8 = undefined;

var ann_int8: search.vector.Index = undefined;
var ann_bin: search.vector.Index = undefined;
var ann_queries: [64][128]f32 = undefined;
var ann_q_idx: usize = 0;
var ann_arena_buf: [256 * 1024]u8 = undefined;

fn tokenize64k() void {
    var tokenizer = search.analysis.Tokenizer.init(&text, .{});
    var buf: [search.analysis.max_token_len]u8 = undefined;
    while (tokenizer.next(&buf)) |token| sink +%= token.text.len;
}

fn foldAscii64k() void {
    var out: [32 * 1024]u8 = undefined;
    const folded = search.analysis.foldInto(text[0..16384], &out);
    sink +%= folded.len;
}

fn docFastParse1000() void {
    var fba = std.heap.FixedBufferAllocator.init(&doc_arena_buf);
    for (json_docs) |line| {
        fba.reset();
        const parsed = search.document.read(fba.allocator(), doc_schema, line) catch continue;
        if (parsed.id) |id| sink +%= id.len;
    }
}

fn lz4Compress8k() void {
    var fba = std.heap.FixedBufferAllocator.init(&lz4_comp_buf);
    var out: std.ArrayList(u8) = .empty;
    search.lz4.compress(fba.allocator(), &lz4_raw, &out) catch |err| @panic(@errorName(err));
    sink +%= out.items.len;
}

fn lz4Decompress8k() void {
    search.lz4.decompress(lz4_packed, &lz4_out) catch |err| @panic(@errorName(err));
    sink +%= lz4_out[0];
}

fn fstGet1000() void {
    var i: usize = 0;
    while (i < terms.len) : (i += terms.len / 1000) sink +%= dictionary.get(terms[i]) orelse 0;
}

fn fstPrefix2Letters() void {
    const automaton = search.fst.Prefix{ .prefix = "st" };
    var stream = dictionary.search(&automaton);
    while (stream.next()) |entry| sink +%= entry.value;
}

fn fstLev1Typo() void {
    const automaton = search.levenshtein.Automaton.init("strase", 1, true) orelse return;
    var stream = dictionary.search(&automaton);
    while (stream.next()) |entry| sink +%= entry.value;
}

fn fstLev2Typos() void {
    const automaton = search.levenshtein.Automaton.init("strasselak", 2, true) orelse return;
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

fn annInt8Search10k() void {
    var fba = std.heap.FixedBufferAllocator.init(&ann_arena_buf);
    const q = &ann_queries[ann_q_idx % ann_queries.len];
    ann_q_idx +%= 1;
    const hits = ann_int8.search(fba.allocator(), q, 10, .{ .ef = 96 }) catch return;
    if (hits.len > 0) sink +%= hits[0].doc;
}

fn annBinSearch10k() void {
    var fba = std.heap.FixedBufferAllocator.init(&ann_arena_buf);
    const q = &ann_queries[ann_q_idx % ann_queries.len];
    ann_q_idx +%= 1;
    const hits = ann_bin.search(fba.allocator(), q, 10, .{ .ef = 96 }) catch return;
    if (hits.len > 0) sink +%= hits[0].doc;
}

fn allowMod5(_: *const anyopaque, doc: u32) bool {
    return (doc % 5) == 0;
}

fn annInt8Filtered10k() void {
    var fba = std.heap.FixedBufferAllocator.init(&ann_arena_buf);
    const q = &ann_queries[ann_q_idx % ann_queries.len];
    ann_q_idx +%= 1;
    const allow = search.vector.Allow{ .context = @ptrCast(&sink), .passes = allowMod5 };
    const hits = ann_int8.search(fba.allocator(), q, 10, .{ .ef = 96, .allow = allow }) catch return;
    if (hits.len > 0) sink +%= hits[0].doc;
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

    // 8 KiB realistic JSON document block for LZ4 + 1,000 JSON docs for fast document parser.
    doc_schema = .{
        .fields = &.{ "name", "city" },
        .columns = &.{
            .{ .name = "country", .kind = .keyword },
            .{ .name = "importance", .kind = .int },
            .{ .name = "location", .kind = .geo },
        },
    };
    var jlist: std.ArrayList([]const u8) = .empty;
    var block_len: usize = 0;
    for (0..1000) |i| {
        const line = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{d}\",\"name\":\"Rue de Rivoli {d} Street\",\"city\":\"Paris Centre{d}\",\"country\":\"FR\",\"importance\":{d},\"location\":[48.8566,2.3522],\"ignored_num\":{d},\"ignored_str\":\"unused metadata payload\"}}",
            .{ i + 1, i % 97, 100 + (i % 800), (i * 37) % 1000, i * 13 },
        );
        try jlist.append(allocator, line);
        if (block_len + line.len + 1 <= lz4_raw.len) {
            @memcpy(lz4_raw[block_len..][0..line.len], line);
            block_len += line.len;
            lz4_raw[block_len] = '\n';
            block_len += 1;
        }
    }
    @memset(lz4_raw[block_len..], ' ');
    json_docs = jlist.items;
    var packed_list: std.ArrayList(u8) = .empty;
    try search.lz4.compress(allocator, &lz4_raw, &packed_list);
    lz4_packed = packed_list.items;

    var term_bytes: usize = 0;
    for (terms) |term| term_bytes += term.len;
    std.debug.print("fixtures: {d} terms ({d} bytes) in a {d}-byte dictionary; 1M postings in {d} bytes; 8KiB JSON -> {d}B LZ4\n", .{ terms.len, term_bytes, dictionary.data.len, encoded_postings.len, lz4_packed.len });

    // 10,000 clustered 128-dim int8 & binary HNSW vectors + recall@10 verification.
    const n_vecs: usize = 10_000;
    const n_clusters: usize = 64;
    var centers: [n_clusters][128]f32 = undefined;
    for (&centers) |*c| {
        for (c) |*x| x.* = random.floatNorm(f32);
    }
    const raw_vecs = try allocator.alloc([128]f32, n_vecs);
    var vb_i8 = search.vector.Builder.init(allocator, .{ .name = "emb", .dims = 128, .metric = .cosine, .quantization = .int8, .m = 16, .ef_construction = 128 });
    defer vb_i8.deinit();
    var vb_bin = search.vector.Builder.init(allocator, .{ .name = "emb_b", .dims = 128, .metric = .cosine, .quantization = .binary, .m = 16, .ef_construction = 128 });
    defer vb_bin.deinit();
    for (0..n_vecs) |i| {
        const c = centers[i % n_clusters];
        for (0..128) |d| raw_vecs[i][d] = c[d] + random.floatNorm(f32) * 0.35;
        try vb_i8.add(@intCast(i), &raw_vecs[i]);
        try vb_bin.add(@intCast(i), &raw_vecs[i]);
    }
    const i8_bytes = try vb_i8.finish(allocator);
    ann_int8 = try search.vector.Index.open(i8_bytes);
    const bin_bytes = try vb_bin.finish(allocator);
    ann_bin = try search.vector.Index.open(bin_bytes);

    for (&ann_queries, 0..) |*q, qi| {
        const c = centers[qi % n_clusters];
        for (0..128) |d| q[d] = c[d] + random.floatNorm(f32) * 0.35;
    }

    var hits_total: usize = 0;
    const truth = try allocator.alloc(search.vector.Hit, n_vecs);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    for (&ann_queries) |*q| {
        _ = scratch.reset(.retain_capacity);
        for (0..n_vecs) |i| truth[i] = .{ .doc = @intCast(i), .distance = search.vector.exactF32Distance(q, &raw_vecs[i], .cosine) };
        std.mem.sort(search.vector.Hit, truth, {}, struct {
            fn lt(_: void, a: search.vector.Hit, b: search.vector.Hit) bool {
                return a.distance < b.distance;
            }
        }.lt);
        const got = try ann_int8.search(scratch.allocator(), q, 10, .{ .ef = 96 });
        for (got) |g| {
            for (truth[0..10]) |t| {
                if (g.doc == t.doc) {
                    hits_total += 1;
                    break;
                }
            }
        }
    }
    const recall = @as(f64, @floatFromInt(hits_total)) / @as(f64, @floatFromInt(ann_queries.len * 10));
    std.debug.print("vectors: {d}x128d int8 ({d} B/vec, recall@10 = {d:.4}), binary ({d} B/vec)\n", .{ n_vecs, i8_bytes.len / n_vecs, recall, bin_bytes.len / n_vecs });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_path = if (args.len > 1) args[1] else "zig-out/bench.json";

    if (std.fs.path.dirname(out_path)) |dir| try std.Io.Dir.cwd().createDirPath(init.io, dir);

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
    try suite.add("foldInto 16 KiB of street text", foldAscii64k);
    try suite.add("document: fast JSON parse 1,000 docs", docFastParse1000);
    try suite.add("lz4: compress 8 KiB document block", lz4Compress8k);
    try suite.add("lz4: decompress 8 KiB document block", lz4Decompress8k);
    try suite.add("dictionary: 1,000 exact lookups", fstGet1000);
    try suite.add("dictionary: 2-letter prefix walk", fstPrefix2Letters);
    try suite.add("dictionary: Levenshtein 1-typo walk", fstLev1Typo);
    try suite.add("dictionary: Levenshtein 2-typo walk", fstLev2Typos);
    try suite.add("postings: scan 1,000,000 documents", postingsScan1M);
    try suite.add("postings: advance through 1,000,000 in steps of 300", postingsAdvance10k);
    try suite.add("vectors: HNSW int8 10k x 128d top-10 (ef=96)", annInt8Search10k);
    try suite.add("vectors: HNSW binary 10k x 128d top-10 (ef=96)", annBinSearch10k);
    try suite.add("vectors: HNSW int8 filtered 20% 10k x 128d", annInt8Filtered10k);
    suite.setBaseline(out_path);
    try suite.run();
    std.mem.doNotOptimizeAway(sink);
}
