//! Posting lists: the sorted document ids a term appears in.
//!
//! A list is stored in blocks of 128 ids. Inside a block each id is written as its distance from
//! the one before it, minus one, in the fewest bits that hold the largest distance in the block,
//! so a run of consecutive documents costs no payload at all. The last id of every block is kept
//! in a table at the front, which lets a reader jump straight to the block that can contain a
//! target without decoding the blocks before it.
//!
//! Layout:
//!
//!     varint  count
//!     table   one entry per full block: last id (u32), end of its payload (u32)
//!     blocks  one per full block: bit width (u8), 128 packed distances
//!     tail    the remaining ids (fewer than 128) as varints
const std = @import("std");

pub const block_len = 128;

/// Sentinel returned by `Iterator.doc` once the list is exhausted.
pub const no_more: u32 = std.math.maxInt(u32);

const table_entry_len = 8;

/// Appends the encoding of `docs` to `out`. The ids must be strictly increasing and below
/// `no_more`.
pub fn encode(allocator: std.mem.Allocator, docs: []const u32, out: *std.ArrayList(u8)) !void {
    if (docs.len > std.math.maxInt(u32)) return error.TooManyDocuments;
    try writeVarint(allocator, out, docs.len);

    const full_blocks = docs.len / block_len;
    const table_start = out.items.len;
    try out.appendNTimes(allocator, 0, full_blocks * table_entry_len);
    const payload_start = out.items.len;

    var prev: i64 = -1;
    var distances: [block_len]u32 = undefined;
    for (0..full_blocks) |b| {
        const block = docs[b * block_len ..][0..block_len];
        var widest: u32 = 0;
        for (block, &distances) |doc, *distance| {
            std.debug.assert(doc > prev and doc != no_more);
            distance.* = @intCast(doc - prev - 1);
            widest |= distance.*;
            prev = doc;
        }
        const bits: u6 = @intCast(32 - @clz(widest));
        try out.append(allocator, bits);
        const packed_len = packedLen(bits);
        const dest = try out.addManyAsSlice(allocator, packed_len);
        pack(&distances, bits, dest);

        const entry = out.items[table_start + b * table_entry_len ..][0..table_entry_len];
        std.mem.writeInt(u32, entry[0..4], block[block_len - 1], .little);
        std.mem.writeInt(u32, entry[4..8], @intCast(out.items.len - payload_start), .little);
    }

    for (docs[full_blocks * block_len ..]) |doc| {
        std.debug.assert(doc > prev and doc != no_more);
        try writeVarint(allocator, out, @intCast(doc - prev - 1));
        prev = doc;
    }
}

/// Bytes taken by one block's packed distances.
fn packedLen(bits: u6) usize {
    return (@as(usize, bits) * block_len + 7) / 8;
}

fn pack(values: *const [block_len]u32, bits: u6, out: []u8) void {
    if (bits == 0) return;
    var acc: u64 = 0;
    var have: u7 = 0;
    var pos: usize = 0;
    for (values) |value| {
        acc |= @as(u64, value) << @intCast(have);
        have += bits;
        while (have >= 8) {
            out[pos] = @truncate(acc);
            pos += 1;
            acc >>= 8;
            have -= 8;
        }
    }
    if (have > 0) out[pos] = @truncate(acc);
}

fn unpack(in: []const u8, bits: u6, out: *[block_len]u32) void {
    if (bits == 0) {
        @memset(out, 0);
        return;
    }
    const mask: u64 = (@as(u64, 1) << bits) - 1;
    var acc: u64 = 0;
    var have: u7 = 0;
    var pos: usize = 0;
    for (out) |*value| {
        while (have < bits) {
            acc |= @as(u64, in[pos]) << @intCast(have);
            pos += 1;
            have += 8;
        }
        value.* = @intCast(acc & mask);
        acc >>= bits;
        have -= bits;
    }
}

fn writeVarint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var v = value;
    while (v >= 0x80) {
        try out.append(allocator, @as(u8, @truncate(v)) | 0x80);
        v >>= 7;
    }
    try out.append(allocator, @truncate(v));
}

fn readVarint(data: []const u8, pos: *usize) u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        const byte = data[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7F) << shift;
        if (byte & 0x80 == 0) return value;
        shift += 7;
    }
}

/// Walks a posting list in order. `next` moves one document on; `advance` moves to the first
/// document at or after a target and skips whole blocks to get there.
pub const Iterator = struct {
    count: u32,
    full_blocks: u32,
    table: []const u8,
    payload: []const u8,

    /// The block the buffer holds: `full_blocks` means the tail, anything larger means nothing
    /// is loaded yet.
    block: u32,
    buf: [block_len]u32 = undefined,
    buf_len: u32 = 0,
    index: u32 = 0,
    /// The current document, or `no_more`. Not valid before the first `next` or `advance`.
    doc: u32 = 0,
    started: bool = false,

    pub fn init(data: []const u8) Iterator {
        var pos: usize = 0;
        const count: u32 = @intCast(readVarint(data, &pos));
        const full_blocks = count / block_len;
        const table_len = full_blocks * table_entry_len;
        return .{
            .count = count,
            .full_blocks = full_blocks,
            .table = data[pos..][0..table_len],
            .payload = data[pos + table_len ..],
            .block = std.math.maxInt(u32),
        };
    }

    /// How many documents the list holds.
    pub fn len(self: *const Iterator) u32 {
        return self.count;
    }

    fn lastDocOf(self: *const Iterator, block: u32) u32 {
        return std.mem.readInt(u32, self.table[block * table_entry_len ..][0..4], .little);
    }

    fn payloadEndOf(self: *const Iterator, block: u32) u32 {
        return std.mem.readInt(u32, self.table[block * table_entry_len + 4 ..][0..4], .little);
    }

    /// Decodes `block` (a full block, or the tail when it equals `full_blocks`) into the buffer.
    fn load(self: *Iterator, block: u32) void {
        self.block = block;
        self.index = 0;
        var prev: i64 = if (block == 0) -1 else self.lastDocOf(block - 1);
        const start: usize = if (block == 0) 0 else self.payloadEndOf(block - 1);
        if (block < self.full_blocks) {
            const bits: u6 = @intCast(self.payload[start]);
            unpack(self.payload[start + 1 ..], bits, &self.buf);
            for (&self.buf) |*value| {
                prev += @as(i64, value.*) + 1;
                value.* = @intCast(prev);
            }
            self.buf_len = block_len;
        } else {
            const tail_len = self.count - self.full_blocks * block_len;
            var pos = start;
            for (self.buf[0..tail_len]) |*value| {
                prev += @as(i64, @intCast(readVarint(self.payload, &pos))) + 1;
                value.* = @intCast(prev);
            }
            self.buf_len = tail_len;
        }
    }

    fn finish(self: *Iterator) u32 {
        self.doc = no_more;
        self.block = self.full_blocks + 1;
        self.buf_len = 0;
        self.index = 0;
        return no_more;
    }

    /// Moves to the next document and returns it, or `no_more`.
    pub fn next(self: *Iterator) u32 {
        if (self.doc == no_more and self.started) return no_more;
        if (!self.started) {
            self.started = true;
            self.load(0);
        } else {
            self.index += 1;
        }
        while (self.index >= self.buf_len) {
            if (self.block >= self.full_blocks) return self.finish();
            self.load(self.block + 1);
        }
        self.doc = self.buf[self.index];
        return self.doc;
    }

    /// Moves to the first document at or after `target` and returns it, or `no_more`. Never
    /// moves backwards: a target at or before the current document returns the current one.
    pub fn advance(self: *Iterator, target: u32) u32 {
        if (self.started) {
            if (self.doc == no_more or self.doc >= target) return self.doc;
        } else {
            self.started = true;
        }

        // Pick the block: the first full block whose last id reaches the target, else the tail.
        const current_reaches = self.block < self.full_blocks and self.lastDocOf(self.block) >= target;
        const in_tail = self.block == self.full_blocks;
        if (!current_reaches and !in_tail) {
            var lo: u32 = if (self.block < self.full_blocks) self.block + 1 else 0;
            var hi: u32 = self.full_blocks;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.lastDocOf(mid) < target) lo = mid + 1 else hi = mid;
            }
            self.load(lo);
        }

        // Then the position inside it.
        var lo: u32 = self.index;
        var hi: u32 = self.buf_len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.buf[mid] < target) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.buf_len) return self.finish();
        self.index = lo;
        self.doc = self.buf[lo];
        return self.doc;
    }
};

fn expectRoundTrip(docs: []const u32) !void {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try encode(allocator, docs, &out);

    var it = Iterator.init(out.items);
    try std.testing.expectEqual(docs.len, it.len());
    for (docs) |doc| try std.testing.expectEqual(doc, it.next());
    try std.testing.expectEqual(no_more, it.next());
    try std.testing.expectEqual(no_more, it.next());
}

test "an empty list" {
    try expectRoundTrip(&.{});
}

test "short lists live in the tail" {
    try expectRoundTrip(&.{0});
    try expectRoundTrip(&.{ 3, 9, 4_000_000_000 });
}

test "full blocks, a tail, and every bit width" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for ([_]u6{ 0, 1, 3, 7, 8, 13, 20 }) |bits| {
        for ([_]usize{ 127, 128, 129, 256, 1000 }) |n| {
            const docs = try allocator.alloc(u32, n);
            defer allocator.free(docs);
            var doc: u32 = random.uintLessThan(u32, 5);
            for (docs) |*slot| {
                slot.* = doc;
                const gap: u32 = if (bits == 0) 0 else random.uintLessThan(u32, @as(u32, 1) << @intCast(bits));
                doc += gap + 1;
            }
            try expectRoundTrip(docs);
        }
    }
}

test "consecutive documents cost nine bytes a block" {
    const allocator = std.testing.allocator;
    var docs: [1280]u32 = undefined;
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try encode(allocator, &docs, &out);
    try std.testing.expectEqual(@as(usize, 2 + 10 * 9), out.items.len);
}

test "advance finds the first document at or after a target" {
    const allocator = std.testing.allocator;
    const docs = try allocator.alloc(u32, 1000);
    defer allocator.free(docs);
    for (docs, 0..) |*doc, i| doc.* = @intCast(i * 7 + 3);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try encode(allocator, docs, &out);

    var it = Iterator.init(out.items);
    try std.testing.expectEqual(@as(u32, 3), it.advance(0));
    try std.testing.expectEqual(@as(u32, 3), it.advance(3));
    try std.testing.expectEqual(@as(u32, 10), it.advance(4));
    try std.testing.expectEqual(@as(u32, 10), it.advance(5)); // never backwards
    try std.testing.expectEqual(@as(u32, 17), it.next());
    try std.testing.expectEqual(@as(u32, 3503), it.advance(3500)); // several blocks on
    try std.testing.expectEqual(@as(u32, 6996), it.advance(6996)); // the last document, in the tail
    try std.testing.expectEqual(no_more, it.advance(6997));
    try std.testing.expectEqual(no_more, it.next());

    var fresh = Iterator.init(out.items);
    try std.testing.expectEqual(no_more, fresh.advance(1_000_000));
}
