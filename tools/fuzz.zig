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
