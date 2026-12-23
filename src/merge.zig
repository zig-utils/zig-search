//! Makes one segment of several, without reading their documents as text again.
//!
//! The segments are taken in order and their documents keep that order: the new segment is
//! byte for byte the one a `segment.Builder` would write if it were given the same documents,
//! less the removed ones. What a builder works out from text is here put together from what
//! the segments already hold:
//!
//! - stored documents are unpacked and packed again into blocks (or, with `repack` off, a
//!   block that loses no document is copied as it is, which is quicker and reads the same but
//!   is no longer what a builder would have written);
//! - a term's posting lists are the lists of each segment one after another, with the
//!   documents renumbered and the removed ones left out. The dictionaries are walked side by
//!   side in order, so one term's lists are in memory at a time;
//! - the ready list of a one- or two-character start is joined from the ready lists the same
//!   way;
//! - neighbour lists are joined from the neighbour lists of the segments that have them for a
//!   term. A term that is in enough documents only now, or was in too few of some segment, has
//!   none there: they are made from the starts of each document's words (`segment.Forward`);
//! - a column is written again from each document's value.
//!
//! Memory is a few lists of numbers as long as the longest posting list, a number per
//! document of each segment that has removed ones, and one column at a time.
const std = @import("std");
const segment_mod = @import("segment.zig");
const postings = @import("postings.zig");
const fst = @import("fst.zig");
const columns = @import("columns.zig");
const vector = @import("vector.zig");
const lz4 = @import("lz4.zig");

const Allocator = std.mem.Allocator;
const Segment = segment_mod.Segment;
const Forward = segment_mod.Forward;
const Writer = std.Io.Writer;

pub const Error = error{ InvalidSegment, SegmentsDiffer, TooManyDocuments };

pub const Source = struct {
    segment: *const Segment,
    /// The removed documents: bit `doc % 64` of word `doc / 64`.
    deleted: ?[]const u64 = null,

    fn gone(self: Source, doc: u32) bool {
        const bits = self.deleted orelse return false;
        return doc / 64 < bits.len and bits[doc / 64] >> @intCast(doc % 64) & 1 != 0;
    }
};

pub const Options = struct {
    /// As the fields of the same names in `segment.Builder`.
    store_block: u32 = 8192,
    pair_min_docs: u32 = 4096,
    bucket_docs: u32 = 0,
    bucket_fan: u32 = 0,
    /// Pack every stored document again, so that blocks are cut where a builder would cut
    /// them. Off, a block with no removed document is copied without being unpacked.
    repack: bool = true,
};

/// Where the documents of one segment go.
pub const Remap = struct {
    /// The new number of the segment's first document that is kept.
    base: u32,
    /// How many are kept.
    live: u32,
    /// The new number of each document, or `dropped`: null when all are kept.
    map: ?[]u32,

    pub const dropped = std.math.maxInt(u32);

    pub fn of(self: Remap, doc: u32) ?u32 {
        const map = self.map orelse return self.base + doc;
        return if (map[doc] == dropped) null else map[doc];
    }
};

/// The new number of every document. Free with `freeRemaps`.
pub fn remaps(allocator: Allocator, sources: []const Source) ![]Remap {
    const maps = try allocator.alloc(Remap, sources.len);
    var done: usize = 0;
    errdefer freeRemaps(allocator, maps[0..done], maps);
    var base: u64 = 0;
    for (sources, maps) |source, *slot| {
        const count = source.segment.doc_count;
        var any = false;
        for (0..count) |doc| any = any or source.gone(@intCast(doc));
        var live: u64 = count;
        var map: ?[]u32 = null;
        if (any) {
            const numbers = try allocator.alloc(u32, count);
            var next = base;
            for (numbers, 0..) |*number, doc| {
                if (source.gone(@intCast(doc))) {
                    number.* = Remap.dropped;
                } else {
                    number.* = @intCast(@min(next, Remap.dropped));
                    next += 1;
                }
            }
            live = next - base;
            map = numbers;
        }
        slot.* = .{ .base = @intCast(@min(base, Remap.dropped)), .live = @intCast(live), .map = map };
        done += 1;
        base += live;
        if (base >= postings.no_more) return error.TooManyDocuments;
    }
    return maps;
}

pub fn freeRemaps(allocator: Allocator, made: []Remap, whole: []Remap) void {
    for (made) |slot| if (slot.map) |map| allocator.free(map);
    allocator.free(whole);
}

/// The documents of a posting list or entry, and where the term is in each.
const Lists = struct {
    docs: std.ArrayList(u32) = .empty,
    counts: std.ArrayList(u32) = .empty,
    positions: std.ArrayList(u32) = .empty,

    fn deinit(self: *Lists, allocator: Allocator) void {
        self.docs.deinit(allocator);
        self.counts.deinit(allocator);
        self.positions.deinit(allocator);
    }

    fn clear(self: *Lists) void {
        self.docs.clearRetainingCapacity();
        self.counts.clearRetainingCapacity();
        self.positions.clearRetainingCapacity();
    }
};

const Parts = struct {
    parts: [3]Lists = .{ .{}, .{}, .{} },

    fn deinit(self: *Parts, allocator: Allocator) void {
        for (&self.parts) |*part| part.deinit(allocator);
    }

    fn clear(self: *Parts) void {
        for (&self.parts) |*part| part.clear();
    }

    fn docs(self: *const Parts) usize {
        return self.parts[0].docs.items.len + self.parts[1].docs.items.len + self.parts[2].docs.items.len;
    }

    /// Adds the kept documents of the entry at `offset`, renumbered.
    fn take(self: *Parts, allocator: Allocator, area: []const u8, offset: u64, map: Remap) !void {
        for (segment_mod.entryLists(area, offset), &self.parts) |maybe, *part| {
            var list = postings.Iterator.init(maybe orelse continue);
            while (true) {
                const doc = list.next();
                if (doc == postings.no_more) break;
                const to = map.of(doc) orelse continue;
                try part.docs.append(allocator, to);
                const before = part.positions.items.len;
                try list.positions(allocator, &part.positions);
                try part.counts.append(allocator, @intCast(part.positions.items.len - before));
            }
        }
    }
};

/// Writes to the segment and counts the bytes.
const Out = struct {
    writer: *Writer,
    pos: u64 = 0,

    fn all(self: *Out, bytes: []const u8) !void {
        try self.writer.writeAll(bytes);
        self.pos += bytes.len;
    }

    fn int(self: *Out, comptime T: type, value: T) !void {
        try self.writer.writeInt(T, value, .little);
        self.pos += @sizeOf(T);
    }

    fn varint(self: *Out, value: u64) !void {
        var buf: [10]u8 = undefined;
        var n: usize = 0;
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) {
            buf[n] = @as(u8, @truncate(rest)) | 0x80;
            n += 1;
        }
        buf[n] = @truncate(rest);
        try self.all(buf[0 .. n + 1]);
    }
};

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    const bytes = try out.addManyAsSlice(allocator, @sizeOf(T));
    std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
}

fn putBytes(allocator: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try putInt(allocator, out, u16, @intCast(bytes.len));
    try out.appendSlice(allocator, bytes);
}

const Merger = struct {
    allocator: Allocator,
    sources: []const Source,
    maps: []const Remap,
    options: Options,
    out: Out,
    /// Packed posting lists on their way out.
    scratch: std.ArrayList(u8) = .empty,
    entry: Parts = .{},

    /// Writes a posting entry as `segment.Builder.writeEntry` does, and returns where it is in
    /// its field's posting area.
    fn writeEntry(self: *Merger, area_start: u64) !u64 {
        const offset = self.out.pos - area_start;
        self.scratch.clearRetainingCapacity();
        var lens: [3]usize = undefined;
        for (&self.entry.parts, &lens) |*part, *len| {
            const before = self.scratch.items.len;
            if (part.docs.items.len > 0) {
                try postings.encodeWithPositions(self.allocator, part.docs.items, part.counts.items, part.positions.items, &self.scratch);
            }
            len.* = self.scratch.items.len - before;
        }
        for (lens) |len| try self.out.varint(len);
        try self.out.all(self.scratch.items);
        return offset;
    }

    // ---- Stored documents ----

    const Blocks = struct {
        firsts: std.ArrayList(u32) = .empty,
        starts: std.ArrayList(u64) = .empty,
        len: u64 = 0,
    };

    fn writeStored(self: *Merger, blocks: *Blocks) !void {
        const allocator = self.allocator;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(allocator);
        var pending_lens: std.ArrayList(u32) = .empty;
        defer pending_lens.deinit(allocator);
        var packed_block: std.ArrayList(u8) = .empty;
        defer packed_block.deinit(allocator);
        var whole: std.ArrayList(u8) = .empty;
        defer whole.deinit(allocator);
        var lens: std.ArrayList(u32) = .empty;
        defer lens.deinit(allocator);
        var docs: u32 = 0;

        for (self.sources, self.maps) |source, map| {
            const segment = source.segment;
            for (0..segment.blocks) |index| {
                const first = std.mem.readInt(u32, segment.block_firsts[index * 4 ..][0..4], .little);
                const start = std.mem.readInt(u64, segment.block_starts[index * 8 ..][0..8], .little);
                const end = std.mem.readInt(u64, segment.block_starts[(index + 1) * 8 ..][0..8], .little);
                if (start >= end or end > segment.stored.len) return error.InvalidSegment;
                const block = segment.stored[@intCast(start)..@intCast(end)];
                var pos: usize = 1;
                const count = try segment_mod.takeVarintChecked(block, &pos);
                if (first > segment.doc_count or count > segment.doc_count - first) return error.InvalidSegment;
                if (!self.options.repack) whole_block: {
                    for (0..@intCast(count)) |i| {
                        if (map.of(first + @as(u32, @intCast(i))) == null) break :whole_block;
                    }
                    try self.closeBlock(blocks, docs, &pending, &pending_lens, &packed_block);
                    try blocks.firsts.append(allocator, docs);
                    try blocks.starts.append(allocator, blocks.len);
                    try self.out.all(block);
                    blocks.len += block.len;
                    docs += @intCast(count);
                    continue;
                }
                lens.clearRetainingCapacity();
                var total: u64 = 0;
                for (0..@intCast(count)) |_| {
                    const len = try segment_mod.takeVarintChecked(block, &pos);
                    if (len > std.math.maxInt(u32)) return error.InvalidSegment;
                    try lens.append(allocator, @intCast(len));
                    total += len;
                }
                var bytes = block[pos..];
                if (block[0] == 0) {
                    if (bytes.len != total) return error.InvalidSegment;
                } else {
                    if (total > @as(u64, bytes.len) * 255 + 64) return error.InvalidSegment;
                    try whole.resize(allocator, @intCast(total));
                    lz4.decompress(bytes, whole.items) catch return error.InvalidSegment;
                    bytes = whole.items;
                }
                var at: usize = 0;
                for (lens.items, 0..) |len, i| {
                    defer at += len;
                    if (map.of(first + @as(u32, @intCast(i))) == null) continue;
                    try pending.appendSlice(allocator, bytes[at..][0..len]);
                    try pending_lens.append(allocator, len);
                    docs += 1;
                    if (pending.items.len >= self.options.store_block) try self.closeBlock(blocks, docs, &pending, &pending_lens, &packed_block);
                }
            }
        }
        try self.closeBlock(blocks, docs, &pending, &pending_lens, &packed_block);
    }

    /// As `segment.Builder.closeBlock`.
    fn closeBlock(self: *Merger, blocks: *Blocks, docs: u32, pending: *std.ArrayList(u8), pending_lens: *std.ArrayList(u32), block: *std.ArrayList(u8)) !void {
        if (pending_lens.items.len == 0) return;
        const allocator = self.allocator;
        block.clearRetainingCapacity();
        try block.append(allocator, 1);
        try segment_mod.putVarint(allocator, block, pending_lens.items.len);
        for (pending_lens.items) |len| try segment_mod.putVarint(allocator, block, len);
        const head = block.items.len;
        try lz4.compress(allocator, pending.items, block);
        if (block.items.len - head >= pending.items.len) {
            block.items.len = head;
            block.items[0] = 0;
            try block.appendSlice(allocator, pending.items);
        }
        try blocks.firsts.append(allocator, docs - @as(u32, @intCast(pending_lens.items.len)));
        try blocks.starts.append(allocator, blocks.len);
        try self.out.all(block.items);
        blocks.len += block.items.len;
        pending.clearRetainingCapacity();
        pending_lens.clearRetainingCapacity();
    }

    // ---- A field ----

    const Cursor = struct {
        stream: fst.Stream(*const fst.Always),
        entry: ?fst.Entry = null,
    };

    const Group = struct {
        key: []const u8,
        /// How many terms start with the key, and where the first one's entry is.
        terms: u32,
        first: u64,

        fn lessThan(_: void, a: Group, b: Group) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    };

    const PairKey = struct {
        key: []const u8,
        offset: u64,

        fn lessThan(_: void, a: PairKey, b: PairKey) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    };

    /// A document where the term at hand and a word with some start are near each other.
    const Near = struct {
        start: u64,
        distance: u8,
        doc: u32,

        fn lessThan(_: void, a: Near, b: Near) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.distance != b.distance) return a.distance < b.distance;
            return a.doc < b.doc;
        }
    };

    /// A neighbour list that a segment holds.
    const Head = struct {
        start: u64,
        distance: u8,
        source: u32,
        offset: u64,

        fn lessThan(_: void, a: Head, b: Head) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.distance != b.distance) return a.distance < b.distance;
            return a.source < b.source;
        }
    };

    const Parted = struct { postings: [2]u64, dictionary: [2]u64, prefixes: [2]u64, pairs: [2]u64, forward: [2]u64 };

    fn writeField(self: *Merger, index: usize) !Parted {
        const allocator = self.allocator;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const cursors = try allocator.alloc(Cursor, self.sources.len);
        defer allocator.free(cursors);
        for (cursors, self.sources) |*cursor, source| {
            cursor.* = .{ .stream = source.segment.fields[index].dictionary.iterator() };
            cursor.entry = cursor.stream.next();
        }

        const area_start = self.out.pos;
        const live_docs: usize = if (self.maps.len == 0) 0 else @as(usize, self.maps[self.maps.len - 1].base) + self.maps[self.maps.len - 1].live;
        const dict_cells = std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(live_docs * 4, 64, 1 << 16));
        var dictionary = try fst.Builder.init(allocator, .{ .registry_cells = dict_cells });
        defer dictionary.deinit();
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(allocator);
        // The group still open for one character and for two.
        var open = [2]?Group{ null, null };
        var common: std.ArrayList([]const u8) = .empty;
        defer common.deinit(allocator);

        var text_buf: [fst.max_key_len]u8 = undefined;
        while (true) {
            var least: ?[]const u8 = null;
            for (cursors) |*cursor| {
                const entry = cursor.entry orelse continue;
                if (least == null or std.mem.lessThan(u8, entry.key, least.?)) least = entry.key;
            }
            const text = text_buf[0..(least orelse break).len];
            @memcpy(text, least.?);

            // Fast path: when the term exists only in source 0 with `base == 0` and no
            // deleted docs (`map == null`), copy its encoded posting entry verbatim without
            // decoding or re-encoding a single doc ID or position.
            var match_count: usize = 0;
            var match_idx: usize = 0;
            for (cursors, 0..) |cursor, ci| {
                const entry = cursor.entry orelse continue;
                if (std.mem.eql(u8, entry.key, text)) {
                    match_count += 1;
                    match_idx = ci;
                }
            }
            var docs: usize = 0;
            var offset: u64 = 0;
            if (match_count == 1 and self.maps[match_idx].base == 0 and self.maps[match_idx].map == null) {
                const entry = cursors[match_idx].entry.?;
                const area = self.sources[match_idx].segment.fields[index].postings;
                const entry_start: usize = @intCast(entry.value);
                var pos: usize = entry_start;
                var lens: [3]usize = undefined;
                for (&lens) |*l| l.* = @intCast(segment_mod.takeVarint(area, &pos));
                for (lens) |l| {
                    if (l > 0) docs += postings.Iterator.init(area[pos..][0..l]).len();
                    pos += l;
                }
                const entry_end = pos;
                cursors[match_idx].entry = cursors[match_idx].stream.next();
                if (docs == 0) continue;
                offset = self.out.pos - area_start;
                try self.out.all(area[entry_start..entry_end]);
            } else {
                self.entry.clear();
                for (cursors, self.sources, self.maps) |*cursor, source, map| {
                    const entry = cursor.entry orelse continue;
                    if (!std.mem.eql(u8, entry.key, text)) continue;
                    try self.entry.take(allocator, source.segment.fields[index].postings, entry.value, map);
                    cursor.entry = cursor.stream.next();
                }
                // Every document that had the term is gone.
                docs = self.entry.docs();
                if (docs == 0) continue;
                offset = try self.writeEntry(area_start);
            }
            try dictionary.insert(text, offset);
            if (docs >= self.options.pair_min_docs) try common.append(allocator, try arena.dupe(u8, text));
            for (&open, 1..) |*slot, chars| {
                const key = segment_mod.firstChars(text, chars) orelse continue;
                if (slot.*) |*group| {
                    if (std.mem.eql(u8, group.key, key)) {
                        group.terms += 1;
                        continue;
                    }
                    try groups.append(allocator, group.*);
                }
                slot.* = .{ .key = try arena.dupe(u8, key), .terms = 1, .first = offset };
            }
        }
        for (open) |slot| if (slot) |group| try groups.append(allocator, group);
        std.sort.pdq(Group, groups.items, {}, Group.lessThan);

        const pref_cells = std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(groups.items.len * 2, 64, 1 << 14));
        var prefixes = try fst.Builder.init(allocator, .{ .registry_cells = pref_cells });
        defer prefixes.deinit();
        for (groups.items) |group| {
            if (group.terms == 1) {
                try prefixes.insert(group.key, group.first);
                continue;
            }
            self.entry.clear();
            for (self.sources, self.maps) |source, map| {
                const field = &source.segment.fields[index];
                const offset = field.prefixes.get(group.key) orelse continue;
                try self.entry.take(allocator, field.postings, offset, map);
            }
            try prefixes.insert(group.key, try self.writeEntry(area_start));
        }

        const pairs_bytes = try self.writePairs(index, common.items, area_start);
        defer allocator.free(pairs_bytes);
        const area_len = self.out.pos - area_start;

        var parted: Parted = undefined;
        parted.postings = .{ area_start, area_len };
        const dictionary_bytes = try dictionary.finish();
        defer allocator.free(dictionary_bytes);
        parted.dictionary = .{ self.out.pos, dictionary_bytes.len };
        try self.out.all(dictionary_bytes);
        const prefixes_bytes = try prefixes.finish();
        defer allocator.free(prefixes_bytes);
        parted.prefixes = .{ self.out.pos, prefixes_bytes.len };
        try self.out.all(prefixes_bytes);
        parted.pairs = .{ self.out.pos, pairs_bytes.len };
        try self.out.all(pairs_bytes);
        parted.forward = try self.writeForward(index);
        return parted;
    }

    /// Writes the neighbour lists of the terms that are in enough documents, and returns the
    /// dictionary to them: see `segment.Builder.writePairs`.
    fn writePairs(self: *Merger, index: usize, common: []const []const u8, area_start: u64) ![]u8 {
        const allocator = self.allocator;
        var dictionary = try fst.Builder.init(allocator, .{ .registry_cells = if (common.len == 0) 16 else (1 << 14) });
        defer dictionary.deinit();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var near: std.ArrayList(Near) = .empty;
        defer near.deinit(allocator);
        var here: std.ArrayList(Near) = .empty;
        defer here.deinit(allocator);
        var words: std.ArrayList(Forward.Start) = .empty;
        defer words.deinit(allocator);
        var places: std.ArrayList(u32) = .empty;
        defer places.deinit(allocator);
        var keys: std.ArrayList(PairKey) = .empty;
        defer keys.deinit(allocator);
        var docs: std.ArrayList(u32) = .empty;
        defer docs.deinit(allocator);

        var heads: std.ArrayList(Head) = .empty;
        defer heads.deinit(allocator);

        for (common) |text| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const marker = try std.mem.concat(arena, u8, &.{ text, "\x00" });
            near.clearRetainingCapacity();
            heads.clearRetainingCapacity();
            for (self.sources, self.maps, 0..) |source, map, source_index| {
                const field = &source.segment.fields[index];
                if (field.pairs.get(marker) != null) {
                    // The segment has the term's lists: each is taken as it is, further down.
                    const under = fst.Prefix{ .prefix = marker };
                    var stream = field.pairs.search(&under);
                    while (stream.next()) |entry| {
                        const rest = entry.key[marker.len..];
                        if (rest.len == 0) continue;
                        if (rest.len > 9) return error.InvalidSegment;
                        var start: [8]u8 = @splat(0);
                        @memcpy(start[0 .. rest.len - 1], rest[0 .. rest.len - 1]);
                        try heads.append(allocator, .{ .start = std.mem.readInt(u64, &start, .big), .distance = rest[rest.len - 1], .source = @intCast(source_index), .offset = entry.value });
                    }
                    continue;
                }
                // It has not: what is near the term in each of its documents there is read
                // from the starts of the document's words.
                const offset = field.dictionary.get(text) orelse continue;
                for (segment_mod.entryLists(field.postings, offset)) |maybe| {
                    var list = postings.Iterator.init(maybe orelse continue);
                    while (true) {
                        const doc = list.next();
                        if (doc == postings.no_more) break;
                        const to = map.of(doc) orelse continue;
                        places.clearRetainingCapacity();
                        try list.positions(allocator, &places);
                        words.clearRetainingCapacity();
                        try Forward.read(allocator, try Forward.record(field.forward, source.segment.doc_count, doc), &words);
                        here.clearRetainingCapacity();
                        var at: usize = 0;
                        for (places.items) |a| {
                            while (at < words.items.len and words.items[at].place < a) at += 1;
                            if (at == words.items.len or words.items[at].place != a) return error.InvalidSegment;
                            const first = at -| segment_mod.max_pair_distance;
                            const last = @min(words.items.len, at + segment_mod.max_pair_distance);
                            for (words.items[first..last]) |*other| {
                                const b = other.place;
                                if (a == b) continue;
                                const distance = if (b > a) b - a else a - b + 1;
                                if (distance >= segment_mod.max_pair_distance) continue;
                                for ([_]usize{ 1, 2 }) |chars| {
                                    const start = other.start(chars) orelse continue;
                                    var packed_start: [8]u8 = @splat(0);
                                    @memcpy(packed_start[0..start.len], start);
                                    try here.append(allocator, .{ .start = std.mem.readInt(u64, &packed_start, .big), .distance = @intCast(distance), .doc = to });
                                }
                            }
                        }
                        // Of a start that is near more than once, the nearest counts.
                        std.sort.pdq(Near, here.items, {}, Near.lessThan);
                        for (here.items, 0..) |one, i| {
                            if (i > 0 and here.items[i - 1].start == one.start) continue;
                            try near.append(allocator, one);
                        }
                    }
                }
            }
            std.sort.pdq(Near, near.items, {}, Near.lessThan);
            std.sort.pdq(Head, heads.items, {}, Head.lessThan);

            keys.clearRetainingCapacity();
            try keys.append(allocator, .{ .key = marker, .offset = 0 });
            var next_near: usize = 0;
            var next_head: usize = 0;
            while (next_near < near.items.len or next_head < heads.items.len) {
                // The next start and distance that has a list: the least of what was made and
                // what the segments hold.
                var start: u64 = undefined;
                var distance: u8 = undefined;
                if (next_head < heads.items.len) {
                    start = heads.items[next_head].start;
                    distance = heads.items[next_head].distance;
                }
                if (next_near < near.items.len) {
                    const one = near.items[next_near];
                    if (next_head == heads.items.len or one.start < start or (one.start == start and one.distance < distance)) {
                        start = one.start;
                        distance = one.distance;
                    }
                }
                docs.clearRetainingCapacity();
                var in_order = true;
                while (next_head < heads.items.len and heads.items[next_head].start == start and heads.items[next_head].distance == distance) : (next_head += 1) {
                    const head = heads.items[next_head];
                    const map = self.maps[head.source];
                    var list = postings.Iterator.init(segment_mod.pairList(self.sources[head.source].segment.fields[index].postings, head.offset));
                    while (true) {
                        const doc = list.next();
                        if (doc == postings.no_more) break;
                        try docs.append(allocator, map.of(doc) orelse continue);
                    }
                }
                while (next_near < near.items.len and near.items[next_near].start == start and near.items[next_near].distance == distance) : (next_near += 1) {
                    const doc = near.items[next_near].doc;
                    if (docs.items.len > 0 and docs.items[docs.items.len - 1] > doc) in_order = false;
                    try docs.append(allocator, doc);
                }
                // Every document of a list a segment held may be gone.
                if (docs.items.len == 0) continue;
                if (!in_order) std.sort.pdq(u32, docs.items, {}, std.sort.asc(u32));

                var packed_start: [8]u8 = undefined;
                std.mem.writeInt(u64, &packed_start, start, .big);
                try keys.append(allocator, .{
                    .key = try std.mem.concat(arena, u8, &.{ marker, std.mem.sliceTo(&packed_start, 0), &.{distance} }),
                    .offset = self.out.pos - area_start,
                });
                self.scratch.clearRetainingCapacity();
                try postings.encode(allocator, docs.items, &self.scratch);
                try self.out.varint(self.scratch.items.len);
                try self.out.all(self.scratch.items);
            }
            std.sort.pdq(PairKey, keys.items, {}, PairKey.lessThan);
            for (keys.items) |key| try dictionary.insert(key.key, key.offset);
        }
        return dictionary.finish();
    }

    /// Writes the starts of each kept document's words, as they were.
    fn writeForward(self: *Merger, index: usize) ![2]u64 {
        const allocator = self.allocator;
        const start = self.out.pos;
        var table: std.ArrayList(u64) = .empty;
        defer table.deinit(allocator);
        var docs: u32 = 0;
        for (self.sources, self.maps) |source, map| {
            const whole = source.segment.fields[index].forward;
            const table_len: usize = @intCast(Forward.tableLen(source.segment.doc_count));
            const records = whole[0 .. whole.len - table_len];
            if (map.map == null) {
                const seg_base_off = self.out.pos - start;
                if (docs % Forward.block == 0) {
                    const seg_table = whole[records.len..];
                    const n_blocks = table_len / 8;
                    try table.ensureUnusedCapacity(allocator, n_blocks);
                    for (0..n_blocks) |bi| {
                        const rel = std.mem.readInt(u64, seg_table[bi * 8 ..][0..8], .little);
                        table.appendAssumeCapacity(seg_base_off + rel);
                    }
                } else {
                    var pos: usize = 0;
                    for (0..source.segment.doc_count) |doc| {
                        if ((docs + @as(u32, @intCast(doc))) % Forward.block == 0) {
                            try table.append(allocator, seg_base_off + pos);
                        }
                        const len = try segment_mod.takeVarintChecked(records, &pos);
                        if (len > records.len - pos) return error.InvalidSegment;
                        pos += @intCast(len);
                    }
                }
                try self.out.all(records);
                docs += source.segment.doc_count;
                continue;
            }
            var pos: usize = 0;
            for (0..source.segment.doc_count) |doc| {
                const from = pos;
                const len = try segment_mod.takeVarintChecked(records, &pos);
                if (len > records.len - pos) return error.InvalidSegment;
                pos += @intCast(len);
                if (map.of(@intCast(doc)) == null) continue;
                if (docs % Forward.block == 0) try table.append(allocator, self.out.pos - start);
                try self.out.all(records[from..pos]);
                docs += 1;
            }
        }
        for (table.items) |at| try self.out.int(u64, at);
        return .{ start, self.out.pos - start };
    }

    // ---- A column ----

    fn writeColumn(self: *Merger, index: usize, area: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        const kind = self.sources[0].segment.columns[index].column.kind;
        var writer = columns.Writer.init(allocator, kind);
        defer writer.deinit();
        if (self.options.bucket_docs > 0) writer.bucket_docs = self.options.bucket_docs;
        if (self.options.bucket_fan > 0) writer.bucket_fan = self.options.bucket_fan;
        var total: usize = 0;
        for (self.maps) |map| total += map.live;
        try writer.reserve(total);
        switch (kind) {
            .keyword => {
                // Intern each source's unique dictionary strings ONCE instead of hashing every doc.
                var remap: std.ArrayList(u32) = .empty;
                defer remap.deinit(allocator);
                var doc_ids: std.ArrayList(u32) = .empty;
                defer doc_ids.deinit(allocator);
                for (self.sources, self.maps) |source, map| {
                    const column = &source.segment.columns[index].column;
                    const unset = std.math.maxInt(u32);
                    try remap.resize(allocator, column.count);
                    @memset(remap.items, unset);
                    if (!column.several) {
                        for (0..source.segment.doc_count) |at| {
                            const doc: u32 = @intCast(at);
                            if (map.of(doc) == null) continue;
                            var numbers = column.numbers(doc);
                            if (numbers.next()) |n| {
                                var id = remap.items[n];
                                if (id == unset) {
                                    id = try writer.internKeyword(column.text(n));
                                    remap.items[n] = id;
                                }
                                try writer.addKeywordId(id);
                            } else {
                                try writer.addKeywordId(null);
                            }
                        }
                    } else {
                        for (0..source.segment.doc_count) |at| {
                            const doc: u32 = @intCast(at);
                            if (map.of(doc) == null) continue;
                            doc_ids.clearRetainingCapacity();
                            var numbers = column.numbers(doc);
                            while (numbers.next()) |n| {
                                var id = remap.items[n];
                                if (id == unset) {
                                    id = try writer.internKeyword(column.text(n));
                                    remap.items[n] = id;
                                }
                                try doc_ids.append(allocator, id);
                            }
                            try writer.addKeywordIds(doc_ids.items);
                        }
                    }
                }
            },
            .geo => {
                for (self.sources, self.maps) |source, map| {
                    const column = &source.segment.columns[index].column;
                    const vals = column.values;
                    const has_missing_bits = column.present.len > 0;
                    for (0..source.segment.doc_count) |at| {
                        const doc: u32 = @intCast(at);
                        if (map.of(doc) == null) continue;
                        if (has_missing_bits and !column.has(doc)) {
                            try writer.addRawGeo(null);
                        } else {
                            const off = at * 8;
                            try writer.addRawGeo(.{
                                std.mem.readInt(i32, vals[off..][0..4], .little),
                                std.mem.readInt(i32, vals[off + 4 ..][0..4], .little),
                            });
                        }
                    }
                }
            },
            .int => {
                for (self.sources, self.maps) |source, map| {
                    const column = &source.segment.columns[index].column;
                    for (0..source.segment.doc_count) |at| {
                        const doc: u32 = @intCast(at);
                        if (map.of(doc) == null) continue;
                        try writer.addUnchecked(if (column.int(doc)) |value| .{ .int = value } else .none);
                    }
                }
            },
            .float => {
                for (self.sources, self.maps) |source, map| {
                    const column = &source.segment.columns[index].column;
                    for (0..source.segment.doc_count) |at| {
                        const doc: u32 = @intCast(at);
                        if (map.of(doc) == null) continue;
                        try writer.addUnchecked(if (column.float(doc)) |value| .{ .float = value } else .none);
                    }
                }
            },
        }
        area.clearRetainingCapacity();
        try writer.finish(area);
    }

    fn run(self: *Merger) !u64 {
        const allocator = self.allocator;
        const model = self.sources[0].segment;
        var total: u64 = 0;
        for (self.maps) |map| total += map.live;

        try self.out.all(segment_mod.magic);
        var blocks = Blocks{};
        defer blocks.firsts.deinit(allocator);
        defer blocks.starts.deinit(allocator);
        try self.writeStored(&blocks);

        var footer: std.ArrayList(u8) = .empty;
        defer footer.deinit(allocator);
        const text_flags: u8 = (@as(u8, @backingInt(model.config.split)) & 0x03) |
            ((@as(u8, @backingInt(model.config.stem)) & 0x1F) << 2) |
            (@as(u8, @intFromBool(model.config.cjk_bigrams)) << 7);
        try putInt(allocator, &footer, u8, text_flags);
        try putBytes(allocator, &footer, model.config.separators);
        try putBytes(allocator, &footer, model.config.index_symbols);
        try putInt(allocator, &footer, u32, @intCast(total));
        try putInt(allocator, &footer, u64, segment_mod.magic.len);
        try putInt(allocator, &footer, u64, blocks.len);
        try putInt(allocator, &footer, u64, self.out.pos);
        try putInt(allocator, &footer, u32, @intCast(blocks.firsts.items.len));
        for (blocks.firsts.items) |first| try self.out.int(u32, first);
        for (blocks.starts.items) |start| try self.out.int(u64, start);
        try self.out.int(u64, blocks.len);

        try putInt(allocator, &footer, u32, @intCast(model.fields.len));
        for (model.fields, 0..) |field, index| {
            const parted = try self.writeField(index);
            try putBytes(allocator, &footer, field.name);
            for ([_][2]u64{ parted.postings, parted.dictionary, parted.prefixes, parted.pairs, parted.forward }) |part| {
                try putInt(allocator, &footer, u64, part[0]);
                try putInt(allocator, &footer, u64, part[1]);
            }
        }

        try putInt(allocator, &footer, u32, @intCast(model.columns.len));
        var area: std.ArrayList(u8) = .empty;
        defer area.deinit(allocator);
        for (model.columns, 0..) |named, index| {
            try self.writeColumn(index, &area);
            try putBytes(allocator, &footer, named.name);
            try putInt(allocator, &footer, u64, self.out.pos);
            try putInt(allocator, &footer, u64, area.items.len);
            try self.out.all(area.items);
        }

        if (model.vectors.len > 0) {
            try putInt(allocator, &footer, u32, @intCast(model.vectors.len));
            for (model.vectors, 0..) |named_vec, v_idx| {
                const tmpl = &named_vec.index;
                if (tmpl.m < vector.min_hnsw_m or tmpl.m > vector.max_hnsw_m) return error.InvalidVectorIndex;
                var vb = vector.Builder.init(allocator, .{
                    .name = named_vec.name,
                    .dims = tmpl.dims,
                    .metric = tmpl.metric,
                    .quantization = tmpl.quantization,
                    .m = tmpl.m,
                    .ef_construction = tmpl.ef_construction,
                });
                defer vb.deinit();
                vb.deferred = true;
                var most: usize = 0;
                for (self.sources) |source| most += source.segment.vectors[v_idx].index.count;
                try vb.reserve(most);
                for (self.sources, self.maps) |source, map| {
                    const src_idx = &source.segment.vectors[v_idx].index;
                    for (0..src_idx.count) |ni| {
                        const node: u32 = @intCast(ni);
                        const old_doc = src_idx.docOf(node);
                        const new_doc = map.of(old_doc) orelse continue;
                        try vb.addRawQuantized(new_doc, src_idx.vecAt(node));
                    }
                }
                try vb.connect();
                const len = try vb.finishLen();
                try putBytes(allocator, &footer, named_vec.name);
                try putInt(allocator, &footer, u64, self.out.pos);
                try putInt(allocator, &footer, u64, len);
                try vb.finishTo(self.out.writer);
                self.out.pos += len;
            }
        }

        try self.out.all(footer.items);
        try self.out.int(u32, @intCast(footer.items.len));
        try self.out.all(segment_mod.magic);
        return self.out.pos;
    }
};

/// Writes one segment of the kept documents of `sources`, in order, and returns its size in
/// bytes. `maps` is what `remaps` gave for the same sources. The segments must have the same
/// fields and columns and split text the same way.
pub fn merge(allocator: Allocator, sources: []const Source, maps: []const Remap, out: *Writer, options: Options) !u64 {
    std.debug.assert(sources.len > 0 and sources.len == maps.len);
    const model = sources[0].segment;
    for (sources[1..]) |source| {
        const other = source.segment;
        if (other.config.split != model.config.split or
            other.config.stem != model.config.stem or
            other.config.cjk_bigrams != model.config.cjk_bigrams or
            !std.mem.eql(u8, other.config.separators, model.config.separators) or
            !std.mem.eql(u8, other.config.index_symbols, model.config.index_symbols) or
            other.fields.len != model.fields.len or other.columns.len != model.columns.len or
            other.vectors.len != model.vectors.len) return error.SegmentsDiffer;
        for (other.fields, model.fields) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name)) return error.SegmentsDiffer;
        }
        for (other.columns, model.columns) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or a.column.kind != b.column.kind) return error.SegmentsDiffer;
        }
        for (other.vectors, model.vectors) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or
                a.index.dims != b.index.dims or
                a.index.metric != b.index.metric or
                a.index.quantization != b.index.quantization) return error.SegmentsDiffer;
        }
    }
    var merger = Merger{ .allocator = allocator, .sources = sources, .maps = maps, .options = options, .out = .{ .writer = out } };
    defer merger.scratch.deinit(allocator);
    defer merger.entry.deinit(allocator);
    return merger.run();
}

// ---- Tests ----

const testing = std.testing;

const TestDoc = struct { name: []const u8, city: []const u8, n: ?i64 = null, tags: []const []const u8 = &.{}, at: ?[2]f64 = null };

fn buildOf(allocator: Allocator, docs: []const TestDoc, pair_min_docs: u32) ![]u8 {
    var builder = try segment_mod.Builder.init(allocator, &.{ "name", "city" }, .{});
    defer builder.deinit();
    builder.pair_min_docs = pair_min_docs;
    builder.store_block = 64;
    try builder.setColumns(&.{ .{ .name = "n", .kind = .int }, .{ .name = "tags", .kind = .keyword }, .{ .name = "at", .kind = .geo } });
    for (docs) |doc| {
        _ = try builder.addWith(doc.name, &.{ doc.name, doc.city }, &.{
            if (doc.n) |n| .{ .int = n } else .none,
            if (doc.tags.len == 0) .none else .{ .keywords = doc.tags },
            if (doc.at) |at| .{ .geo = at } else .none,
        });
    }
    return builder.finish();
}

test "merged segments are what one built from the same documents would be" {
    const allocator = testing.allocator;
    const all = [_]TestDoc{
        .{ .name = "Main Street", .city = "Springfield", .n = 4, .tags = &.{ "b", "a" }, .at = .{ 55.5, 12.5 } },
        .{ .name = "Main Road\nOld Main Street", .city = "Shelbyville", .n = -2 },
        .{ .name = "Station Road", .city = "Springfield", .tags = &.{"a"} },
        .{ .name = "main", .city = "", .n = 9, .at = .{ -33.25, 151.125 } },
        .{ .name = "Mill Lane", .city = "Springfield North", .n = 4 },
        .{ .name = "Main Street North", .city = "Ogdenville", .tags = &.{"c"} },
        .{ .name = "Maple Street", .city = "Springfield", .n = 100 },
        .{ .name = "Élysée Main", .city = "Paris", .at = .{ 48.87, 2.31 } },
        .{ .name = "S", .city = "Springfield" },
        .{ .name = "Street of the Main Gate", .city = "North Haverbrook", .n = 1 },
    };
    // How the documents are spread over segments, and which are removed.
    const cuts = [_][]const usize{ &.{ 3, 7 }, &.{ 1, 2, 9 }, &.{5}, &.{} };
    const removed = [_][]const usize{ &.{}, &.{ 0, 4, 8 }, &.{ 3, 4, 5, 6 }, &.{ 1, 9 } };
    for ([_]u32{ 1, 2, 3, 5, 4096 }) |pair_min_docs| {
        for (cuts) |cut| {
            for (removed) |gone| {
                var bytes: std.ArrayList([]u8) = .empty;
                defer {
                    for (bytes.items) |one| allocator.free(one);
                    bytes.deinit(allocator);
                }
                var segments: std.ArrayList(Segment) = .empty;
                defer {
                    for (segments.items) |*one| one.deinit(allocator);
                    segments.deinit(allocator);
                }
                var bits: std.ArrayList([1]u64) = .empty;
                defer bits.deinit(allocator);
                var kept: std.ArrayList(TestDoc) = .empty;
                defer kept.deinit(allocator);
                var from: usize = 0;
                for (0..cut.len + 1) |piece| {
                    const to = if (piece < cut.len) cut[piece] else all.len;
                    try bytes.append(allocator, try buildOf(allocator, all[from..to], pair_min_docs));
                    var mask: u64 = 0;
                    for (from..to) |doc| {
                        if (std.mem.indexOfScalar(usize, gone, doc) != null) mask |= @as(u64, 1) << @intCast(doc - from) else try kept.append(allocator, all[doc]);
                    }
                    try bits.append(allocator, .{mask});
                    from = to;
                }
                try segments.ensureTotalCapacity(allocator, bytes.items.len);
                for (bytes.items) |one| segments.appendAssumeCapacity(try Segment.init(allocator, one));
                const sources = try allocator.alloc(Source, segments.items.len);
                defer allocator.free(sources);
                for (sources, segments.items, bits.items) |*source, *one, *mask| source.* = .{ .segment = one, .deleted = mask };

                const maps = try remaps(allocator, sources);
                defer freeRemaps(allocator, maps, maps);
                var out: Writer.Allocating = .init(allocator);
                defer out.deinit();
                const len = try merge(allocator, sources, maps, &out.writer, .{ .store_block = 64, .pair_min_docs = pair_min_docs });
                const want = try buildOf(allocator, kept.items, pair_min_docs);
                defer allocator.free(want);
                try testing.expectEqual(want.len, len);
                try testing.expectEqualSlices(u8, want, out.written());
            }
        }
    }
}

test "merged segments preserve stem language and reject mismatched stemmers" {
    const allocator = testing.allocator;
    var b1 = try segment_mod.Builder.init(allocator, &.{"name"}, .{ .stem = .english });
    defer b1.deinit();
    _ = try b1.add("1", &.{"Running trails"});
    const s1_bytes = try b1.finish();
    defer allocator.free(s1_bytes);
    var s1 = try Segment.init(allocator, s1_bytes);
    defer s1.deinit(allocator);

    var b2 = try segment_mod.Builder.init(allocator, &.{"name"}, .{ .stem = .english });
    defer b2.deinit();
    _ = try b2.add("2", &.{"Connected networks"});
    const s2_bytes = try b2.finish();
    defer allocator.free(s2_bytes);
    var s2 = try Segment.init(allocator, s2_bytes);
    defer s2.deinit(allocator);

    const sources = [_]Source{ .{ .segment = &s1 }, .{ .segment = &s2 } };
    const maps = try remaps(allocator, &sources);
    defer freeRemaps(allocator, maps, maps);
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try merge(allocator, &sources, maps, &out.writer, .{});
    var merged = try Segment.init(allocator, out.written());
    defer merged.deinit(allocator);
    try testing.expectEqual(@as(@FieldType(@TypeOf(merged.config), "stem"), .english), merged.config.stem);

    // Byte-identical to building one stemmed segment directly.
    var single = try segment_mod.Builder.init(allocator, &.{"name"}, .{ .stem = .english });
    defer single.deinit();
    _ = try single.add("1", &.{"Running trails"});
    _ = try single.add("2", &.{"Connected networks"});
    const want = try single.finish();
    defer allocator.free(want);
    try testing.expectEqualSlices(u8, want, out.written());

    // Mismatched stemmer must fail with SegmentsDiffer.
    var b_none = try segment_mod.Builder.init(allocator, &.{"name"}, .{ .stem = .none });
    defer b_none.deinit();
    _ = try b_none.add("3", &.{"Plain text"});
    const s_none_bytes = try b_none.finish();
    defer allocator.free(s_none_bytes);
    var s_none = try Segment.init(allocator, s_none_bytes);
    defer s_none.deinit(allocator);
    const mixed = [_]Source{ .{ .segment = &s1 }, .{ .segment = &s_none } };
    const mixed_maps = try remaps(allocator, &mixed);
    defer freeRemaps(allocator, mixed_maps, mixed_maps);
    var bad_out: Writer.Allocating = .init(allocator);
    defer bad_out.deinit();
    try testing.expectError(error.SegmentsDiffer, merge(allocator, &mixed, mixed_maps, &bad_out.writer, .{}));
}
