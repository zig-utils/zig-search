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

    var suite = bench.BenchmarkSuite.init(init.gpa, init.io);
    defer suite.deinit();
    try suite.add("tokenize 64 KiB of street text", tokenize64k);
    suite.setBaseline(out_path);
    try suite.run();
    std.mem.doNotOptimizeAway(sink);
}
