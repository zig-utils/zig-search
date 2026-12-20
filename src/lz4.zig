//! LZ4 block compression: what the stored documents are packed with. It is not the smallest
//! there is, but unpacking is close to copying memory, and a hit's document has to be unpacked
//! before it can be returned.
//!
//! The bytes are a plain LZ4 block, readable by any LZ4 tool: a run of sequences, each a token
//! (four bits for how many literal bytes follow, four for the length of a match less 4), the
//! literals, and a two-byte distance back to where the match starts. A length of 15 goes on in
//! the next bytes, each adding up to 255. The last sequence is literals only.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Error = error{InvalidData};

const min_match = 4;
/// A match may not start in the last 12 bytes, and the last 5 are always literals.
const last_literals = 5;
const match_limit = 12;
const hash_bits = 13;

/// Appends `input`, packed, to `out`. Input of up to 4 GiB.
pub fn compress(allocator: Allocator, input: []const u8, out: *std.ArrayList(u8)) !void {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    // Pre-reserve worst-case output capacity with geometric growth so repeated appends stay O(N).
    try out.ensureUnusedCapacity(allocator, input.len + input.len / 255 + 16);
    if (input.len <= 2048) {
        compressTable(u16, 10, input, out);
    } else if (input.len <= 8192) {
        compressTable(u16, 12, input, out);
    } else if (input.len <= std.math.maxInt(u16)) {
        compressTable(u16, hash_bits, input, out);
    } else {
        compressTable(u32, hash_bits, input, out);
    }
}

fn compressTable(comptime Entry: type, comptime hbits: comptime_int, input: []const u8, out: *std.ArrayList(u8)) void {
    // Where a run of four bytes with this hash was last seen, plus one: 0 is never.
    var seen: [1 << hbits]Entry = @splat(0);
    var anchor: usize = 0;
    var at: usize = 0;
    var misses: usize = 0;
    const match_end = if (input.len >= last_literals) input.len - last_literals else 0;
    while (input.len >= match_limit and at <= input.len - match_limit) {
        const four = std.mem.readInt(u32, input[at..][0..4], .little);
        const slot = &seen[(four *% 2654435761) >> (32 - hbits)];
        const before: usize = slot.*;
        slot.* = @intCast(at + 1);
        if (before == 0 or at - (before - 1) > std.math.maxInt(u16) or
            std.mem.readInt(u32, input[before - 1 ..][0..4], .little) != four)
        {
            misses += 1;
            at += 1 + (misses >> 6);
            continue;
        }
        misses = 0;
        const from: usize = before - 1;
        var len: usize = min_match;
        while (at + len + 8 <= match_end) {
            const a = std.mem.readInt(u64, input[from + len ..][0..8], .little);
            const b = std.mem.readInt(u64, input[at + len ..][0..8], .little);
            const diff = a ^ b;
            if (diff != 0) {
                len += @ctz(diff) >> 3;
                break;
            }
            len += 8;
        } else {
            while (at + len < match_end and input[from + len] == input[at + len]) len += 1;
        }
        putSequenceAssume(out, input[anchor..at], @intCast(at - from), len);
        at += len;
        anchor = at;
    }
    putSequenceAssume(out, input[anchor..], 0, 0);
}

/// One sequence: the literals, then a match of `len` bytes `distance` back. A distance of 0 is
/// the last sequence, which has no match.
inline fn putSequenceAssume(out: *std.ArrayList(u8), literals: []const u8, distance: u16, len: usize) void {
    const match_part: usize = if (distance == 0) 0 else len - min_match;
    const token: u8 = (@as(u8, @intCast(@min(literals.len, 15))) << 4) | @as(u8, @intCast(@min(match_part, 15)));
    out.appendAssumeCapacity(token);
    if (literals.len >= 15) putLengthAssume(out, literals.len - 15);
    out.appendSliceAssumeCapacity(literals);
    if (distance == 0) return;
    out.appendSliceAssumeCapacity(&.{ @truncate(distance), @truncate(distance >> 8) });
    if (match_part >= 15) putLengthAssume(out, match_part - 15);
}

inline fn putLengthAssume(out: *std.ArrayList(u8), length: usize) void {
    var rest = length;
    while (rest >= 255) : (rest -= 255) out.appendAssumeCapacity(255);
    out.appendAssumeCapacity(@intCast(rest));
}

/// Unpacks `input` into `out`, which must be exactly as long as what was packed. Bytes that
/// are not a block of that length are an error, never a read or a write out of bounds.
pub fn decompress(input: []const u8, out: []u8) Error!void {
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        if (ip >= input.len) return error.InvalidData;
        const token = input[ip];
        ip += 1;
        var literals: usize = token >> 4;
        if (literals == 15) literals += try takeLength(input, &ip);
        if (literals > input.len - ip or literals > out.len - op) return error.InvalidData;
        if (literals <= 16 and ip + 16 <= input.len and op + 16 <= out.len) {
            out[op..][0..16].* = input[ip..][0..16].*;
        } else if (literals > 0) {
            @memcpy(out[op..][0..literals], input[ip..][0..literals]);
        }
        ip += literals;
        op += literals;
        if (ip == input.len) break;

        if (input.len - ip < 2) return error.InvalidData;
        const distance: usize = @as(usize, input[ip]) | @as(usize, input[ip + 1]) << 8;
        ip += 2;
        if (distance == 0 or distance > op) return error.InvalidData;
        var len: usize = token & 15;
        if (len == 15) len += try takeLength(input, &ip);
        len += min_match;
        if (len > out.len - op) return error.InvalidData;
        // A match may run into the bytes it is writing, so it is copied in order.
        if (distance >= 16 and len <= 16 and op + 16 <= out.len) {
            out[op..][0..16].* = out[op - distance ..][0..16].*;
        } else if (distance >= len) {
            @memcpy(out[op..][0..len], out[op - distance ..][0..len]);
        } else if (distance == 1) {
            @memset(out[op..][0..len], out[op - 1]);
        } else if (distance >= 8) {
            var copied: usize = 0;
            while (copied + 8 <= len) : (copied += 8) {
                out[op + copied ..][0..8].* = out[op - distance + copied ..][0..8].*;
            }
            while (copied < len) : (copied += 1) {
                out[op + copied] = out[op - distance + copied];
            }
        } else {
            for (0..len) |i| out[op + i] = out[op - distance + i];
        }
        op += len;
    }
    if (op != out.len) return error.InvalidData;
}

fn takeLength(input: []const u8, ip: *usize) Error!usize {
    var length: usize = 0;
    while (true) {
        if (ip.* >= input.len) return error.InvalidData;
        const more = input[ip.*];
        ip.* += 1;
        length = std.math.add(usize, length, more) catch return error.InvalidData;
        if (more != 255) return length;
    }
}

fn expectRoundTrip(input: []const u8) !usize {
    const allocator = std.testing.allocator;
    var packed_bytes: std.ArrayList(u8) = .empty;
    defer packed_bytes.deinit(allocator);
    try compress(allocator, input, &packed_bytes);
    const back = try allocator.alloc(u8, input.len);
    defer allocator.free(back);
    try decompress(packed_bytes.items, back);
    try std.testing.expectEqualSlices(u8, input, back);
    return packed_bytes.items.len;
}

test "what is packed comes back" {
    _ = try expectRoundTrip("");
    _ = try expectRoundTrip("a");
    _ = try expectRoundTrip("hello, world");
    _ = try expectRoundTrip("abcabcabcabcabcabcabcabcabcabcabcabc");
    // A long run, and long literals: lengths that go on past one byte.
    const run: [5000]u8 = @splat('x');
    try std.testing.expect(try expectRoundTrip(&run) < 40);
    var mixed: [5000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(7);
    random.random().bytes(&mixed);
    _ = try expectRoundTrip(&mixed);
}

test "documents that look alike pack well" {
    const allocator = std.testing.allocator;
    var docs: std.ArrayList(u8) = .empty;
    defer docs.deinit(allocator);
    for (0..40) |i| {
        try docs.print(allocator, "{{\"id\":\"{d}\",\"name\":\"street {d}\",\"locality\":[\"town\"],\"country\":\"DK\"}}", .{ i * 7919, i });
    }
    const size = try expectRoundTrip(docs.items);
    try std.testing.expect(size * 2 < docs.items.len);
}

test "bytes that are no block are refused" {
    var out: [16]u8 = undefined;
    // Nothing at all, a match before the start, a length that runs off the end, and a block
    // that unpacks to fewer bytes than asked for.
    try std.testing.expectError(error.InvalidData, decompress("", &out));
    try std.testing.expectError(error.InvalidData, decompress(&.{ 0x10, 'a', 5, 0 }, &out));
    try std.testing.expectError(error.InvalidData, decompress(&.{ 0xf0, 255, 255 }, &out));
    try std.testing.expectError(error.InvalidData, decompress(&.{ 0x10, 'a' }, &out));
    try std.testing.expectError(error.InvalidData, decompress(&.{ 0x1f, 'a', 1, 0, 255, 255, 255 }, &out));
}
