//! Posting lists: the sorted document ids a term appears in.
//!
//! A list is stored in blocks of 128 ids. Inside a block each id is written as its distance from
//! the one before it, minus one, in the fewest bits that hold the largest distance in the block,
//! so a run of consecutive documents costs no payload at all. The last id of every block is kept
//! in a table at the front, which lets a reader jump straight to the block that can contain a
//! target without decoding the blocks before it.
//!
//! A list can also carry, for every document, the positions the term appears at. Positions sit
//! apart from the ids, so a reader that only wants ids never touches them, and they are grouped
//! by block so the positions of one document can be reached without reading the whole list.
//!
//! Layout:
//!
//!     varint  count * 2 + (1 when the list has positions)
//!     u32     where the positions of the full blocks start, counted from the first block
//!             (only with positions and at least one full block)
//!     table   one entry per full block: last id (u32), end of its payload (u32)
//!     blocks  one per full block: bit width (u8), 128 packed distances
//!     tail    the remaining ids (fewer than 128) as varints
//!
//! and, with positions:
//!
//!     tail positions   for each document of the tail: how many, then each as its distance
//!                      from the one before, minus one, all varints
//!     table            one u32 per full block: where its positions end
//!     block positions  for each full block, its documents written like the tail's
const std = @import("std");

pub const block_len = 128;

/// Sentinel returned by `Iterator.doc` once the list is exhausted.
pub const no_more: u32 = std.math.maxInt(u32);

const table_entry_len = 8;

/// Appends the encoding of `docs` to `out`. The ids must be strictly increasing and below
/// `no_more`.
pub fn encode(allocator: std.mem.Allocator, docs: []const u32, out: *std.ArrayList(u8)) !void {
    return encodeAny(allocator, docs, null, &.{}, out);
}

/// As `encode`, and keeps where the term appears in each document: `counts[i]` positions for
/// `docs[i]`, taken in order from `positions`. The positions of one document must be strictly
/// increasing, and every document needs at least one.
pub fn encodeWithPositions(
    allocator: std.mem.Allocator,
    docs: []const u32,
    counts: []const u32,
    positions: []const u32,
    out: *std.ArrayList(u8),
) !void {
    std.debug.assert(counts.len == docs.len);
    return encodeAny(allocator, docs, counts, positions, out);
}

fn writePositions(
    allocator: std.mem.Allocator,
    counts: []const u32,
    positions: []const u32,
    out: *std.ArrayList(u8),
) !usize {
    try out.ensureUnusedCapacity(allocator, counts.len + positions.len + 16);
    var used: usize = 0;
    for (counts) |count| {
        std.debug.assert(count > 0);
        if (count < 0x80 and out.items.len < out.capacity) {
            out.appendAssumeCapacity(@truncate(count));
        } else {
            try writeVarint(allocator, out, count);
        }
        var prev: i64 = -1;
        for (positions[used..][0..count]) |position| {
            std.debug.assert(position > prev);
            const delta: u64 = @intCast(position - prev - 1);
            if (delta < 0x80 and out.items.len < out.capacity) {
                out.appendAssumeCapacity(@truncate(delta));
            } else {
                try writeVarint(allocator, out, delta);
            }
            prev = position;
        }
        used += count;
    }
    return used;
}

fn encodeAny(
    allocator: std.mem.Allocator,
    docs: []const u32,
    counts: ?[]const u32,
    positions: []const u32,
    out: *std.ArrayList(u8),
) !void {
    if (docs.len > std.math.maxInt(u32)) return error.TooManyDocuments;
    try writeVarint(allocator, out, @as(u64, docs.len) * 2 + @intFromBool(counts != null));

    const full_blocks = docs.len / block_len;
    const positions_field: ?usize = if (counts != null and full_blocks > 0) out.items.len else null;
    if (positions_field != null) try out.appendNTimes(allocator, 0, 4);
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

    const doc_counts = counts orelse return;
    const in_blocks = full_blocks * block_len;
    var block_positions: usize = 0;
    for (doc_counts[0..in_blocks]) |count| block_positions += count;
    _ = try writePositions(allocator, doc_counts[in_blocks..], positions[block_positions..], out);

    const field = positions_field orelse return;
    std.mem.writeInt(u32, out.items[field..][0..4], @intCast(out.items.len - payload_start), .little);
    const ends_start = out.items.len;
    try out.appendNTimes(allocator, 0, full_blocks * 4);
    const positions_start = out.items.len;
    var used: usize = 0;
    for (0..full_blocks) |b| {
        used += try writePositions(allocator, doc_counts[b * block_len ..][0..block_len], positions[used..], out);
        std.mem.writeInt(u32, out.items[ends_start + b * 4 ..][0..4], @intCast(out.items.len - positions_start), .little);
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

fn unpackDeltaFixed(comptime b: u6, in: []const u8, prev_start: u32, out: *[block_len]u32) void {
    var prev: u32 = prev_start;
    if (b == 8) {
        for (out, 0..) |*slot, i| {
            prev +%= @as(u32, in[i]) +% 1;
            slot.* = prev;
        }
        return;
    }
    if (b == 16) {
        for (out, 0..) |*slot, i| {
            prev +%= @as(u32, std.mem.readInt(u16, in[i * 2 ..][0..2], .little)) +% 1;
            slot.* = prev;
        }
        return;
    }
    const mask: u64 = (@as(u64, 1) << b) - 1;

    // 8-element unrolled fast path for b in 1..7: 8 * b <= 56 bits -> 1 u64 load per 8 docs!
    if (b <= 7 and ((block_len - 8) * @as(usize, b)) / 8 + 8 <= in.len) {
        var i: usize = 0;
        var byte_pos: usize = 0;
        while (i < block_len) : ({
            i += 8;
            byte_pos += b;
        }) {
            const w = std.mem.readInt(u64, in[byte_pos..][0..8], .little);
            inline for (0..8) |k| {
                const v: u32 = @intCast((w >> @intCast(k * b)) & mask);
                prev +%= v +% 1;
                out[i + k] = prev;
            }
        }
        return;
    }

    // 4-element unrolled fast path for b in 9..15: 4 * b <= 60 bits -> 1 u64 load per 4 docs!
    if (b >= 9 and b <= 15 and (((block_len - 4) * @as(usize, b)) >> 3) + 8 <= in.len) {
        var i: usize = 0;
        var bit: usize = 0;
        while (i < block_len) : ({
            i += 4;
            bit += 4 * @as(usize, b);
        }) {
            const w = std.mem.readInt(u64, in[bit >> 3 ..][0..8], .little) >> @intCast(bit & 7);
            inline for (0..4) |k| {
                const v: u32 = @intCast((w >> @intCast(k * b)) & mask);
                prev +%= v +% 1;
                out[i + k] = prev;
            }
        }
        return;
    }

    // Single bounds check for the entire 128-doc block when 8-byte windowed loads stay in-bounds.
    if ((((block_len - 1) * @as(usize, b)) >> 3) + 8 <= in.len) {
        var bit: usize = 0;
        for (out) |*slot| {
            const window = std.mem.readInt(u64, in[bit >> 3 ..][0..8], .little);
            const v: u32 = @intCast((window >> @intCast(bit & 7)) & mask);
            prev +%= v +% 1;
            slot.* = prev;
            bit += b;
        }
        return;
    }

    var done: usize = 0;
    var bit: usize = 0;
    while (done < block_len and (bit >> 3) + 8 <= in.len) : (done += 1) {
        const window = std.mem.readInt(u64, in[bit >> 3 ..][0..8], .little);
        const v: u32 = @intCast((window >> @intCast(bit & 7)) & mask);
        prev +%= v +% 1;
        out[done] = prev;
        bit += b;
    }
    if (done == block_len) return;

    var pos: usize = bit >> 3;
    var acc: u64 = 0;
    var have: u7 = 0;
    if (bit & 7 != 0) {
        acc = @as(u64, in[pos]) >> @intCast(bit & 7);
        have = @intCast(8 - (bit & 7));
        pos += 1;
    }
    for (out[done..]) |*value| {
        while (have < b) {
            acc |= @as(u64, in[pos]) << @intCast(have);
            pos += 1;
            have += 8;
        }
        const v: u32 = @intCast(acc & mask);
        acc >>= b;
        have -= b;
        prev +%= v +% 1;
        value.* = prev;
    }
}

fn unpackDeltaGeneric(in: []const u8, bits: u6, prev_start: u32, out: *[block_len]u32) void {
    const mask: u64 = (@as(u64, 1) << bits) - 1;
    var prev: u32 = prev_start;
    var done: usize = 0;
    var bit: usize = 0;
    while (done < block_len and (bit >> 3) + 8 <= in.len) : (done += 1) {
        const window = std.mem.readInt(u64, in[bit >> 3 ..][0..8], .little);
        const v: u32 = @intCast((window >> @intCast(bit & 7)) & mask);
        prev +%= v +% 1;
        out[done] = prev;
        bit += bits;
    }
    if (done == block_len) return;
    var pos: usize = bit >> 3;
    var acc: u64 = 0;
    var have: u7 = 0;
    if (bit & 7 != 0) {
        acc = @as(u64, in[pos]) >> @intCast(bit & 7);
        have = @intCast(8 - (bit & 7));
        pos += 1;
    }
    for (out[done..]) |*value| {
        while (have < bits) {
            acc |= @as(u64, in[pos]) << @intCast(have);
            pos += 1;
            have += 8;
        }
        const v: u32 = @intCast(acc & mask);
        acc >>= bits;
        have -= bits;
        prev +%= v +% 1;
        value.* = prev;
    }
}

fn unpackDelta(in: []const u8, bits: u6, prev_start: u32, out: *[block_len]u32) void {
    switch (bits) {
        0 => {
            const inc: @Vector(4, u32) = .{ 1, 2, 3, 4 };
            var i: usize = 0;
            while (i < block_len) : (i += 4) {
                const base: @Vector(4, u32) = @splat(prev_start +% @as(u32, @intCast(i)));
                out[i..][0..4].* = base +% inc;
            }
        },
        inline 1...16 => |b| unpackDeltaFixed(b, in, prev_start, out),
        else => unpackDeltaGeneric(in, bits, prev_start, out),
    }
}

inline fn writeVarint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    if (value < 0x80) {
        try out.append(allocator, @truncate(value));
        return;
    }
    var buf: [10]u8 = undefined;
    var n: usize = 0;
    var v = value;
    while (v >= 0x80) : (v >>= 7) {
        buf[n] = @as(u8, @truncate(v)) | 0x80;
        n += 1;
    }
    buf[n] = @truncate(v);
    try out.appendSlice(allocator, buf[0 .. n + 1]);
}

inline fn readVarint(data: []const u8, pos: *usize) u64 {
    const b0 = data[pos.*];
    pos.* += 1;
    if (b0 < 0x80) return b0;
    var value: u64 = b0 & 0x7F;
    var shift: u6 = 7;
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
    buf_last: u32 = 0,
    index: u32 = 0,
    /// The current document, or `no_more`. Not valid before the first `next` or `advance`.
    doc: u32 = 0,
    started: bool = false,

    has_positions: bool,
    /// Where each full block's positions end, and the positions themselves.
    positions_ends: []const u8 = &.{},
    positions_data: []const u8 = &.{},
    /// Where the tail's ids end in `payload`, which is where its positions start. Known once
    /// the tail has been loaded.
    tail_end: usize = 0,
    /// The reader of positions: the block it is in, the document of that block it is about to
    /// read, and where that document's positions start.
    cursor_block: u32 = std.math.maxInt(u32),
    cursor_index: u32 = 0,
    cursor_pos: usize = 0,

    pub fn init(data: []const u8) Iterator {
        var pos: usize = 0;
        const header = readVarint(data, &pos);
        const count: u32 = @intCast(header >> 1);
        const has_positions = header & 1 == 1;
        const full_blocks = count / block_len;
        var positions_start: usize = 0;
        if (has_positions and full_blocks > 0) {
            positions_start = std.mem.readInt(u32, data[pos..][0..4], .little);
            pos += 4;
        }
        const table_len = full_blocks * table_entry_len;
        const payload = data[pos + table_len ..];
        var self = Iterator{
            .count = count,
            .full_blocks = full_blocks,
            .table = data[pos..][0..table_len],
            .payload = payload,
            .block = std.math.maxInt(u32),
            .has_positions = has_positions,
        };
        if (has_positions and full_blocks > 0) {
            self.positions_ends = payload[positions_start..][0 .. full_blocks * 4];
            self.positions_data = payload[positions_start + full_blocks * 4 ..];
        }
        return self;
    }

    /// Appends the positions of the current document to `out`, in increasing order. Only for a
    /// list written with positions, and only while the iterator is on a document.
    pub fn positions(self: *Iterator, allocator: std.mem.Allocator, out: *std.ArrayList(u32)) !void {
        std.debug.assert(self.has_positions and self.started and self.doc != no_more);
        const in_tail = self.block == self.full_blocks;
        if (self.cursor_block != self.block or self.cursor_index > self.index) {
            self.cursor_block = self.block;
            self.cursor_index = 0;
            self.cursor_pos = if (in_tail)
                self.tail_end
            else if (self.block == 0)
                0
            else
                std.mem.readInt(u32, self.positions_ends[(self.block - 1) * 4 ..][0..4], .little);
        }
        const data = if (in_tail) self.payload else self.positions_data;
        var pos = self.cursor_pos;
        while (self.cursor_index < self.index) : (self.cursor_index += 1) {
            var skip = readVarint(data, &pos);
            while (skip > 0) {
                if (data[pos] < 0x80) skip -= 1;
                pos += 1;
            }
        }
        const count: usize = @intCast(readVarint(data, &pos));
        const dest = try out.addManyAsSlice(allocator, count);
        var prev: i64 = -1;
        for (dest) |*position| {
            prev += @as(i64, @intCast(readVarint(data, &pos))) + 1;
            position.* = @intCast(prev);
        }
        self.cursor_index = self.index + 1;
        self.cursor_pos = pos;
    }

    /// Returns the number of term occurrences (TF) in the current document without allocating
    /// or decoding position deltas. Leaves the position cursor at `self.index` so a subsequent
    /// `positions()` call on the same document still works in O(1).
    pub fn freq(self: *Iterator) u32 {
        std.debug.assert(self.has_positions and self.started and self.doc != no_more);
        const in_tail = self.block == self.full_blocks;
        if (self.cursor_block != self.block or self.cursor_index > self.index) {
            self.cursor_block = self.block;
            self.cursor_index = 0;
            self.cursor_pos = if (in_tail)
                self.tail_end
            else if (self.block == 0)
                0
            else
                std.mem.readInt(u32, self.positions_ends[(self.block - 1) * 4 ..][0..4], .little);
        }
        const data = if (in_tail) self.payload else self.positions_data;
        var pos = self.cursor_pos;
        while (self.cursor_index < self.index) : (self.cursor_index += 1) {
            var skip = readVarint(data, &pos);
            while (skip > 0) {
                if (data[pos] < 0x80) skip -= 1;
                pos += 1;
            }
        }
        self.cursor_pos = pos;
        var peek = pos;
        return @intCast(readVarint(data, &peek));
    }

    /// Returns the next document ID the iterator will yield without advancing past it, or `no_more`.
    pub inline fn peekDoc(self: *Iterator) u32 {
        if (!self.started) {
            if (self.count == 0) {
                self.started = true;
                return self.finish();
            }
            self.started = true;
            self.load(0);
            if (self.buf_len == 0) return self.finish();
            self.doc = self.buf[0];
        }
        return self.doc;
    }

    /// How many documents the list holds.
    pub fn len(self: *const Iterator) u32 {
        return self.count;
    }

    /// Resets the iterator back to its initial state without reallocating.
    pub fn reset(self: *Iterator) void {
        self.block = std.math.maxInt(u32);
        self.buf_len = 0;
        self.buf_last = 0;
        self.index = 0;
        self.doc = 0;
        self.started = false;
        self.cursor_block = std.math.maxInt(u32);
        self.cursor_index = 0;
        self.cursor_pos = 0;
    }

    /// Returns blocks from the tail down to block 0, each containing ascending doc IDs.
    /// Allows O(limit) newest-first scans on a single posting list without reading earlier blocks.
    pub inline fn prevBlock(self: *Iterator) ?[]const u32 {
        if (!self.started) {
            self.started = true;
            if (self.count == 0) {
                _ = self.finish();
                return null;
            }
            const has_tail = self.count > self.full_blocks * block_len;
            const start_block: u32 = if (has_tail) self.full_blocks else self.full_blocks - 1;
            self.load(start_block);
            return self.buf[0..self.buf_len];
        }
        if (self.block == 0 or self.block > self.full_blocks) {
            _ = self.finish();
            return null;
        }
        self.load(self.block - 1);
        return self.buf[0..self.buf_len];
    }

    /// Returns the next decoded slice of up to 128 document IDs, or null when exhausted.
    /// Avoids per-document iterator overhead for full scans over single/disjoint lists.
    pub inline fn nextBlock(self: *Iterator) ?[]const u32 {
        if (!self.started) {
            self.started = true;
            if (self.count == 0) {
                _ = self.finish();
                return null;
            }
            self.load(0);
            return self.buf[0..self.buf_len];
        }
        if (self.block >= self.full_blocks) {
            _ = self.finish();
            return null;
        }
        self.load(self.block + 1);
        if (self.buf_len == 0) {
            _ = self.finish();
            return null;
        }
        return self.buf[0..self.buf_len];
    }

    /// ORs all documents in `[base, end)` (where `end - base <= 65536`) into `bits[0..1024]`,
    /// leaving the iterator positioned at the first document `>= end` (or `no_more`).
    /// Bypasses per-document iterator/heap dispatch for full blocks inside the window.
    pub fn orWindow(self: *Iterator, base: u32, end: u32, bits: *[1024]u64) void {
        self.orWindowWhere(base, end, null, bits);
    }

    /// `orWindow`, for a caller that keeps only what is in `mask` as well: blocks with nothing
    /// of it between their first and last document are passed over without being unpacked.
    pub fn orWindowMasked(self: *Iterator, base: u32, end: u32, mask: *const [1024]u64, bits: *[1024]u64) void {
        self.orWindowWhere(base, end, mask, bits);
    }

    /// The first block from `from` on that may hold a document of `mask`, or that goes on past
    /// the window. The last document of `from` is at or after `base`.
    fn wantedBlock(self: *const Iterator, from: u32, base: u32, end: u32, mask: *const [1024]u64) u32 {
        var block = from;
        while (block < self.full_blocks) : (block += 1) {
            const last = self.lastDocOf(block);
            if (last >= end) break;
            const first = if (block == 0) 0 else self.lastDocOf(block - 1) + 1;
            for (mask[(first -| base) >> 6 .. ((last - base) >> 6) + 1]) |word| {
                if (word != 0) return block;
            }
        }
        return block;
    }

    inline fn orWindowWhere(self: *Iterator, base: u32, end: u32, mask: ?*const [1024]u64, bits: *[1024]u64) void {
        if (self.count == 0) return;
        if (!self.started) {
            self.started = true;
            var low: u32 = 0;
            var high: u32 = self.full_blocks;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (self.lastDocOf(mid) < base) low = mid + 1 else high = mid;
            }
            if (mask) |wanted| low = self.wantedBlock(low, base, end, wanted);
            self.load(low);
            if (self.buf_len == 0) {
                _ = self.finish();
                return;
            }
            if (self.buf[self.buf_len - 1] < base) {
                _ = self.finish();
                return;
            }
            if (self.buf[0] < base) {
                var lo: u32 = 0;
                var hi: u32 = self.buf_len;
                while (lo < hi) {
                    const m = lo + (hi - lo) / 2;
                    if (self.buf[m] < base) lo = m + 1 else hi = m;
                }
                self.index = lo;
            }
            self.doc = self.buf[self.index];
        } else if (self.doc == no_more) {
            return;
        } else if (self.doc < base) {
            if (self.advance(base) == no_more) return;
        }

        while (self.doc < end) {
            const slice = self.buf[self.index..self.buf_len];
            if (slice[slice.len - 1] < end) {
                if (slice[slice.len - 1] - slice[0] >= 512) {
                    // Sparse/medium block: branchless 4x unrolled OR avoids branch mispredictions
                    // on irregular 64-doc word transitions (common words like "rue", "street", "d").
                    var k: usize = 0;
                    while (k + 4 <= slice.len) : (k += 4) {
                        const r0 = slice[k] - base;
                        const r1 = slice[k + 1] - base;
                        const r2 = slice[k + 2] - base;
                        const r3 = slice[k + 3] - base;
                        bits[r0 >> 6] |= @as(u64, 1) << @truncate(r0);
                        bits[r1 >> 6] |= @as(u64, 1) << @truncate(r1);
                        bits[r2 >> 6] |= @as(u64, 1) << @truncate(r2);
                        bits[r3 >> 6] |= @as(u64, 1) << @truncate(r3);
                    }
                    while (k < slice.len) : (k += 1) {
                        const rel = slice[k] - base;
                        bits[rel >> 6] |= @as(u64, 1) << @truncate(rel);
                    }
                } else {
                    // Ultra-dense block: register-accumulate per 64-doc word to avoid L1 store-forwarding stalls.
                    var cur_w: usize = (slice[0] - base) >> 6;
                    var cur_m: u64 = 0;
                    for (slice) |d| {
                        const rel = d - base;
                        const w: usize = rel >> 6;
                        if (w != cur_w) {
                            bits[cur_w] |= cur_m;
                            cur_w = w;
                            cur_m = 0;
                        }
                        cur_m |= @as(u64, 1) << @truncate(rel);
                    }
                    bits[cur_w] |= cur_m;
                }
                if (self.block >= self.full_blocks) {
                    _ = self.finish();
                    return;
                }
                const after = self.block + 1;
                self.load(if (mask) |wanted| self.wantedBlock(after, base, end, wanted) else after);
                if (self.buf_len == 0) {
                    _ = self.finish();
                    return;
                }
                self.doc = self.buf[0];
            } else {
                var i = self.index;
                while (i < self.buf_len) : (i += 1) {
                    const d = self.buf[i];
                    if (d >= end) {
                        self.index = i;
                        self.doc = d;
                        return;
                    }
                    const rel = d - base;
                    bits[rel >> 6] |= @as(u64, 1) << @truncate(rel);
                }
                _ = self.finish();
                return;
            }
        }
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
        const prev_u32: u32 = if (block == 0) std.math.maxInt(u32) else self.lastDocOf(block - 1);
        const start: usize = if (block == 0) 0 else self.payloadEndOf(block - 1);
        if (block < self.full_blocks) {
            const bits: u6 = @intCast(self.payload[start]);
            unpackDelta(self.payload[start + 1 ..], bits, prev_u32, &self.buf);
            self.buf_len = block_len;
            self.buf_last = self.buf[block_len - 1];
        } else {
            const tail_len = self.count - self.full_blocks * block_len;
            var pos = start;
            var prev: u32 = prev_u32;
            for (self.buf[0..tail_len]) |*value| {
                prev +%= @as(u32, @intCast(readVarint(self.payload, &pos))) +% 1;
                value.* = prev;
            }
            self.tail_end = pos;
            self.buf_len = tail_len;
            self.buf_last = if (tail_len > 0) self.buf[tail_len - 1] else 0;
        }
    }

    fn finish(self: *Iterator) u32 {
        self.doc = no_more;
        self.block = self.full_blocks + 1;
        self.buf_len = 0;
        self.buf_last = 0;
        self.index = 0;
        return no_more;
    }

    /// Moves to the next document and returns it, or `no_more`.
    pub inline fn next(self: *Iterator) u32 {
        if (self.index + 1 < self.buf_len) {
            self.index += 1;
            self.doc = self.buf[self.index];
            return self.doc;
        }
        return self.nextSlow();
    }

    fn nextSlow(self: *Iterator) u32 {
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
    pub inline fn advance(self: *Iterator, target: u32) u32 {
        if (self.started) {
            if (self.doc == no_more or self.doc >= target) return self.doc;
            // Register-only in-block fast path: skips `self.table` memory load on ~85% of advances.
            if (target <= self.buf_last) {
                var idx = self.index + 1;
                if (self.buf[idx] >= target) {
                    self.index = idx;
                    self.doc = self.buf[idx];
                    return self.doc;
                }
                while (idx + 4 < self.buf_len and self.buf[idx + 3] < target) : (idx += 4) {}
                while (self.buf[idx] < target) : (idx += 1) {}
                self.index = idx;
                self.doc = self.buf[idx];
                return self.doc;
            }
        }
        return self.advanceSlow(target);
    }

    fn advanceSlow(self: *Iterator, target: u32) u32 {
        if (!self.started) self.started = true;

        // Pick the block: the first full block whose last id reaches the target, else the tail.
        const current_reaches = self.block < self.full_blocks and self.lastDocOf(self.block) >= target;
        const in_tail = self.block == self.full_blocks;
        var lo: u32 = self.index + 1;
        if (!current_reaches and !in_tail) {
            var blo: u32 = if (self.block < self.full_blocks) self.block + 1 else 0;
            var bhi: u32 = self.full_blocks;
            var probe = blo;
            var step: u32 = 1;
            while (probe < bhi and self.lastDocOf(probe) < target) {
                blo = probe + 1;
                probe += step;
                step *= 2;
            }
            if (probe < bhi) bhi = probe;
            while (blo < bhi) {
                const mid = blo + (bhi - blo) / 2;
                const lt = self.lastDocOf(mid) < target;
                blo = if (lt) mid + 1 else blo;
                bhi = if (lt) bhi else mid;
            }
            self.load(blo);
            lo = 0;
        }

        // Then the position inside it, again looking close by first.
        var hi: u32 = self.buf_len;
        var probe = lo;
        var step: u32 = 1;
        while (probe < hi and self.buf[probe] < target) {
            lo = probe + 1;
            probe += step;
            step *= 2;
        }
        if (probe < hi) hi = probe;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const lt = self.buf[mid] < target;
            lo = if (lt) mid + 1 else lo;
            hi = if (lt) hi else mid;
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

test "positions come back for any document, in any order of asking" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for ([_]usize{ 0, 1, 5, 127, 128, 129, 400, 1000 }) |n| {
        var docs: std.ArrayList(u32) = .empty;
        defer docs.deinit(allocator);
        var counts: std.ArrayList(u32) = .empty;
        defer counts.deinit(allocator);
        var all: std.ArrayList(u32) = .empty;
        defer all.deinit(allocator);
        var doc: u32 = 0;
        for (0..n) |_| {
            doc += 1 + random.uintLessThan(u32, 9);
            try docs.append(allocator, doc);
            const count = 1 + random.uintLessThan(u32, 4);
            try counts.append(allocator, count);
            var position: u32 = random.uintLessThan(u32, 3);
            for (0..count) |_| {
                try all.append(allocator, position);
                position += 1 + random.uintLessThan(u32, 300);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try encodeWithPositions(allocator, docs.items, counts.items, all.items, &out);

        // Every document in order, asking each one twice.
        var it = Iterator.init(out.items);
        var got: std.ArrayList(u32) = .empty;
        defer got.deinit(allocator);
        var used: usize = 0;
        for (docs.items, counts.items) |want, count| {
            try std.testing.expectEqual(want, it.next());
            for (0..2) |_| {
                got.clearRetainingCapacity();
                try it.positions(allocator, &got);
                try std.testing.expectEqualSlices(u32, all.items[used..][0..count], got.items);
            }
            used += count;
        }
        try std.testing.expectEqual(no_more, it.next());

        // Jumping, and asking only now and then.
        var jumper = Iterator.init(out.items);
        var i: usize = 0;
        while (i < n) {
            try std.testing.expectEqual(docs.items[i], jumper.advance(docs.items[i]));
            if (random.boolean()) {
                var start: usize = 0;
                for (counts.items[0..i]) |count| start += count;
                got.clearRetainingCapacity();
                try jumper.positions(allocator, &got);
                try std.testing.expectEqualSlices(u32, all.items[start..][0..counts.items[i]], got.items);
            }
            i += 1 + random.uintLessThan(usize, 40);
        }
    }
}

test "a masked window has what the whole one has of the mask" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    const gaps = [_]u32{ 1, 3, 40, 900 };
    for (0..60) |round| {
        var docs: std.ArrayList(u32) = .empty;
        defer docs.deinit(allocator);
        var doc: u32 = random.uintLessThan(u32, 100_000);
        for (0..random.uintLessThan(usize, 6000)) |_| {
            try docs.append(allocator, doc);
            // Now and then a long way on.
            doc += 1 + random.uintLessThan(u32, if (random.uintLessThan(u16, 700) == 0) 90_000 else gaps[round % gaps.len]);
        }
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try encode(allocator, docs.items, &bytes);
        var whole = Iterator.init(bytes.items);
        var masked = Iterator.init(bytes.items);
        var base: u32 = 0;
        while (base < doc + 1) : (base += 65536) {
            var mask: [1024]u64 = @splat(0);
            for (0..random.uintLessThan(usize, 60)) |_| {
                const start = random.uintLessThan(usize, mask.len);
                for (mask[start..@min(mask.len, start + random.uintLessThan(usize, 9))]) |*word| word.* = random.int(u64);
            }
            var want: [1024]u64 = @splat(0);
            var got: [1024]u64 = @splat(0);
            whole.orWindow(base, base + 65536, &want);
            // A window may be left out altogether, as a search leaves it.
            if (random.uintLessThan(u8, 5) == 0) continue;
            masked.orWindowMasked(base, base + 65536, &mask, &got);
            for (want, got, mask) |a, b, m| try std.testing.expectEqual(a & m, b & m);
        }
    }
}
