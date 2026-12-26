//! A collection: documents that can be added, replaced and removed while they are searched.
//!
//! A segment is written once and never changed, so a collection is several of them and the
//! little that is not in one yet:
//!
//! - **The log.** Every change is first a record in a write-ahead log (wal.zig). `commit`
//!   writes the records out, and a change is done when `commit` returns.
//! - **Fresh documents.** Documents added since the last flush are kept in memory, and a small
//!   segment is built from them when a search needs it.
//! - **Segments on disk.** A flush writes the fresh documents as a segment file. Each segment
//!   has a table beside it that finds a document by its id.
//! - **Removed documents.** Removing or replacing a document sets a bit for it in its segment.
//!   Searches leave those out, and a merge drops them for good.
//! - **The manifest.** One small file says which segments make up the collection, which of
//!   their documents are removed, and which log goes with them. It is replaced whole, by
//!   writing a new file and renaming it over the old one, so it is always one state or the
//!   next and never between.
//!
//! Opening a collection reads the manifest, opens its segments, and plays the log back over
//! them. Playing a record twice does no harm: a put removes whatever has its id first, and a
//! delete of a document that is gone does nothing. So a log may be older than the manifest
//! beside it, which is what a merge leaves.
//!
//! A segment is merged with its neighbours when enough small ones have gathered, by building
//! a new segment from their stored documents. Merging only neighbours keeps documents in the
//! order they were last written, which is the order equal matches come back in.
//!
//! A search asks every segment and puts the answers together. What it returns does not depend
//! on how the documents happen to be spread over segments: whether enough match as typed, and
//! which words to leave out when nothing has them all, is decided for all segments together
//! and each is then asked for that step (`segment.Stage`).
//!
//! One thread at a time: a collection has no locks of its own.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const columns = @import("columns.zig");
const analysis = @import("analysis.zig");
const document = @import("document.zig");
const query = @import("query.zig");
const segment_mod = @import("segment.zig");
const merge_mod = @import("merge.zig");
const wal = @import("wal.zig");
const power = @import("power.zig");
const vector = @import("vector.zig");
const filter_mod = @import("filter.zig");
const Segment = segment_mod.Segment;
const Score = segment_mod.Score;

pub const Schema = document.Schema;

pub const Options = struct {
    /// Whether `commit` waits until its records are on disk. Without, they are with the
    /// operating system when it returns: safe from this process dying, not from a power cut.
    sync: bool = true,
    /// Fresh documents are written as a segment once there are this many, or this many bytes.
    flush_docs: usize = 8192,
    flush_bytes: usize = 16 * 1024 * 1024,
    /// This many neighbouring segments of about one size are merged into one.
    merge_factor: usize = 8,
    /// A merge never makes a segment of more documents than this.
    max_merged_docs: u32 = 1_000_000,
    /// Merge after a flush when there is something to merge.
    auto_merge: bool = true,
    /// Such a merge runs on a thread of its own while the collection goes on being written
    /// and searched, and is taken up by a later `commit`. The allocator must then be one
    /// that threads can share. Off, a merge is done before the commit that set it off
    /// returns.
    background: bool = true,
    /// For tests of what a power cut leaves: told of each sync in place of it, see
    /// `power.zig`. With one, merges are not done on another thread.
    power: ?*power.Tracker = null,
    /// A search builds a segment of the fresh documents. When only a few have come since it
    /// last did, it builds a second small one of just those: up to this many, or a quarter of
    /// what the first holds if that is more.
    fresh_tail: usize = 64,
    /// Or up to this many bytes: what the second holds is read again with every change.
    fresh_tail_bytes: usize = 256 * 1024,
    /// Read every segment through as the collection is opened, and fail with
    /// `error.CorruptCollection` when one is not what was written. See `Collection.check`.
    check: bool = false,
};

pub const Hit = struct {
    /// The document as it was put.
    document: []const u8,
    score: Score,
    /// For whoever puts hits of a search by vector among others.
    distance: ?f32 = null,
    fused: ?f32 = null,
};

pub const Result = struct {
    /// The page, in order.
    hits: []const Hit,
    /// With `group_by`: the page's groups, as places in `hits`.
    groups: []const query.Group = &.{},
    /// How many documents match. When `found_exact` is false there are at least this many.
    found: usize,
    found_exact: bool,
    found_groups: usize = 0,
    facets: []const query.Facet = &.{},
    /// The deadline passed before every step of the search was done: these are the best
    /// found by then. With no deadline, never.
    partial: bool = false,
    /// Total live documents across the collection at search time (avoids a second RwLock for `out_of`).
    total_docs: u64 = 0,
};

pub const Stats = struct {
    /// Documents that a search can find.
    documents: u64,
    /// Segments on disk.
    segments: usize,
    /// Documents not yet in a segment on disk.
    fresh: usize,
    /// Removed documents still taking up room in segments on disk.
    removed: u64,
};

/// Where a reading of every document has got to: see `Collection.page`.
/// Nobody types more than this, and each alternative (` OR `) of a query is a search.
pub const max_query_bytes = 16 * 1024;

/// Where the documents of a segment, or those that were in none yet, are now: in the segment
/// `to` from `first` on, in the same order, without the ones that were removed.
const Move = struct {
    from: From,
    removed: ?[]u64,
    to: ?u64,
    first: u32,

    const From = union(enum) { disk: u64, fresh: u64 };
    /// Kept of the newest. A reader further behind than that starts again.
    const most = 512;
};

/// How many bits below `end` are set.
fn setBefore(bits: []const u64, end: u32) u32 {
    var count: u32 = 0;
    for (bits, 0..) |word, at| {
        const from = at * 64;
        if (from >= end) break;
        const here = end - from;
        count += @popCount(if (here >= 64) word else word & ((@as(u64, 1) << @intCast(here)) - 1));
    }
    return count;
}

pub const Cursor = union(enum) {
    /// The next document of the segment with this id. `anchor` is of older versions, which
    /// had the id of the last document there: it says nothing of a document written since.
    disk: struct { id: u64, doc: u32, anchor: []const u8 = "" },
    /// The next of the documents not yet in a segment on disk: those in the log of the number
    /// `after`.
    fresh: struct { after: u64, doc: u32, anchor: []const u8 = "" },

    pub const none = std.math.maxInt(u64);

    pub fn parse(text: []const u8) ?Cursor {
        if (text.len < 4) return null;
        const dot = std.mem.indexOfScalar(u8, text, '.') orelse return null;
        const first = std.fmt.parseInt(u64, text[1..dot], 10) catch return null;
        const rest = text[dot + 1 ..];
        const colon = std.mem.indexOfScalar(u8, rest, ':');
        const doc_str = if (colon) |c| rest[0..c] else rest;
        const anchor = if (colon) |c| rest[c + 1 ..] else "";
        if (anchor.len > 0) {
            if (anchor.len % 2 != 0) return null;
            for (anchor) |ch| {
                if (!std.ascii.isHex(ch)) return null;
            }
        }
        const doc = std.fmt.parseInt(u32, doc_str, 10) catch return null;
        return switch (text[0]) {
            's' => .{ .disk = .{ .id = first, .doc = doc, .anchor = anchor } },
            'f' => .{ .fresh = .{ .after = first, .doc = doc, .anchor = anchor } },
            else => null,
        };
    }

    pub fn format(self: Cursor, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .disk => |it| {
                try writer.print("s{d}.{d}", .{ it.id, it.doc });
                if (it.anchor.len > 0) try writer.print(":{s}", .{it.anchor});
            },
            .fresh => |it| {
                try writer.print("f{d}.{d}", .{ it.after, it.doc });
                if (it.anchor.len > 0) try writer.print(":{s}", .{it.anchor});
            },
        }
    }
};

pub const Page = struct {
    documents: []const []const u8,
    /// Where the next page starts, when there is one.
    next: ?Cursor,
};

const manifest_name = "MANIFEST";
const manifest_tmp = "MANIFEST.tmp";
/// Locked by whoever has the collection open to write. Empty, and never part of a snapshot.
pub const lock_name = "LOCK";
const manifest_magic = "ZCOL0002";
const ids_magic = "ZIDS0002";
const ids_head = 16;

fn bitSet(bits: []u64, doc: u32) void {
    bits[doc / 64] |= @as(u64, 1) << @intCast(doc % 64);
}

fn bitHas(bits: []const u64, doc: u32) bool {
    return bits[doc / 64] >> @intCast(doc % 64) & 1 != 0;
}

fn idHash(id: []const u8) u64 {
    return std.hash.Wyhash.hash(0x5ea5c4, id);
}

/// Notes in a table of ids that the document `doc` has an id whose hash ends in `tag`. A
/// slot is the tag and the document's number plus one, and is looked for from the place the
/// tag gives: the whole hash is not needed again, so tables can be merged as they are.
const WritableIds = struct {
    file: Io.File,
    map: Io.File.MemoryMap,

    fn open(io: Io, dir: Io.Dir, ids_name: []const u8, slots: u64, tracker: ?*power.Tracker) !WritableIds {
        try power.creating(tracker, ids_name);
        const file = try dir.createFile(io, ids_name, .{ .read = true, .truncate = true });
        errdefer file.close(io);
        const table_len: usize = ids_head + @as(usize, @intCast(slots)) * 8;
        try file.setLength(io, table_len);
        var map = try file.createMemoryMap(io, .{ .len = table_len, .protection = .{ .read = true, .write = true }, .populate = false });
        @memcpy(map.memory[0..ids_magic.len], ids_magic);
        std.mem.writeInt(u64, map.memory[8..16], slots, .little);
        return .{ .file = file, .map = map };
    }

    fn finish(self: *WritableIds, io: Io, tracker: ?*power.Tracker, ids_name: []const u8, sync: bool) !void {
        // Nothing to do for a file that is really mapped. Where it could not be, what is in memory
        // reaches the file here and nowhere else.
        try self.map.write(io);
        self.map.destroy(io);
        if (sync or tracker != null) try power.sync(tracker, io, self.file, ids_name);
        self.file.close(io);
    }

    fn abort(self: *WritableIds, io: Io) void {
        self.map.destroy(io);
        self.file.close(io);
    }
};

/// Slots for so many documents: at most two thirds of them full, so that a search for an id
/// that is not there soon ends.
fn idsSlots(documents: u64) u64 {
    return std.math.ceilPowerOfTwoAssert(u64, @max(documents + documents / 2, 2));
}

fn idsPut(table: []u8, slots: u64, tag: u64, doc: u32) void {
    var at = tag & (slots - 1);
    while (std.mem.readInt(u64, table[ids_head + at * 8 ..][0..8], .little) != 0) at = (at + 1) & (slots - 1);
    std.mem.writeInt(u64, table[ids_head + at * 8 ..][0..8], tag << 32 | (@as(u64, doc) + 1), .little);
}

/// How much of a mapped file is read before it is let go of, see `letGo`.
const let_go_bytes = 8 * 1024 * 1024;

/// How many ids are looked for before it is worth letting go of the tables for a search. While
/// documents are written and searched for at once these are mapped again each time.
const idle_ids_after = 4096;

/// Takes a part of a file mapped for reading out of the memory of the process, after a pass
/// over all of it that searches do not make. The system may keep the file at hand, and what is
/// read again is mapped again. `from` must be at the start of a page.
fn letGo(map: *const Io.File.MemoryMap, from: usize, to: usize) void {
    if (builtin.os.tag != .linux) return;
    // Where the file could not be mapped this is a copy of it, which would be lost.
    if (map.section == null or from >= to) return;
    std.posix.madvise(@alignCast(map.memory[from..].ptr), to - from, std.posix.MADV.DONTNEED) catch {};
}

/// The hash of a mapped file, with no more than a part of it in memory at a time.
fn hashMapped(seed: u64, map: *const Io.File.MemoryMap) u64 {
    var hash = std.hash.Wyhash.init(seed);
    var at: usize = 0;
    while (at < map.memory.len) {
        const to = @min(at + let_go_bytes, map.memory.len);
        hash.update(map.memory[at..to]);
        letGo(map, at, to);
        at = to;
    }
    return hash.final();
}

/// A segment on disk, with the table that finds its documents by id.
const Disk = struct {
    id: u64,
    file: Io.File,
    map: Io.File.MemoryMap,
    segment: Segment,
    ids_file: Io.File,
    ids_map: Io.File.MemoryMap,
    deleted: []u64,
    deleted_count: u32 = 0,
    /// Of the two files as they were written: see `sumOf`. 0 when it is not known.
    sum: u64 = 0,
    /// Which documents are removed as searches see it: `deleted` as it was when what has
    /// changed was last shown, see `Collection.refresh`.
    seen: []u64,
    seen_count: u32 = 0,
    /// Compact 2-hash in-RAM Bloom filter over `tag` (10 bits/doc, <1% false positive rate)
    /// so `Collection.put()` misses skip cold `.ids` mmap pages completely.
    bloom: []u64,
    bloom_mask: u64,

    fn open(allocator: Allocator, io: Io, dir: Io.Dir, id: u64) !*Disk {
        var name_buf: [32]u8 = undefined;
        const file = try dir.openFile(io, try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id}), .{});
        errdefer file.close(io);
        // An empty file cannot be mapped, and is no segment.
        const len = try file.length(io);
        if (len == 0) return error.CorruptCollection;
        var map = try file.createMemoryMap(io, .{ .len = @intCast(len), .protection = .{ .read = true }, .populate = false });
        errdefer map.destroy(io);
        var segment = try Segment.init(allocator, map.memory);
        errdefer segment.deinit(allocator);

        const ids_file = try dir.openFile(io, try std.fmt.bufPrint(&name_buf, "{d}.ids", .{id}), .{});
        errdefer ids_file.close(io);
        const ids_len = try ids_file.length(io);
        if (ids_len == 0) return error.CorruptCollection;
        var ids_map = try ids_file.createMemoryMap(io, .{ .len = @intCast(ids_len), .protection = .{ .read = true }, .populate = false });
        errdefer ids_map.destroy(io);
        const ids = ids_map.memory;
        if (ids.len < ids_head or !std.mem.eql(u8, ids[0..ids_magic.len], ids_magic)) return error.CorruptCollection;
        const slots = std.mem.readInt(u64, ids[8..16], .little);
        if (slots == 0 or slots & (slots - 1) != 0 or ids.len != ids_head + slots * 8 or slots <= segment.doc_count) return error.CorruptCollection;

        const deleted = try allocator.alloc(u64, (@as(usize, segment.doc_count) + 63) / 64);
        errdefer allocator.free(deleted);
        @memset(deleted, 0);
        const seen = try allocator.alloc(u64, deleted.len);
        errdefer allocator.free(seen);
        @memset(seen, 0);
        // Build compact 2-hash Bloom filter in RAM over all 32-bit id tags in `.ids`.
        const bloom_bits = std.math.ceilPowerOfTwoAssert(u64, @max(@as(u64, segment.doc_count) * 10, 64));
        const bloom_words: usize = @intCast(bloom_bits / 64);
        const bloom = try allocator.alloc(u64, bloom_words);
        errdefer allocator.free(bloom);
        @memset(bloom, 0);
        const bloom_mask = bloom_bits - 1;
        {
            var off: usize = ids_head;
            while (off < ids.len) : (off += 8) {
                const slot = std.mem.readInt(u64, ids[off..][0..8], .little);
                if (slot == 0) continue;
                const tag: u64 = slot >> 32;
                const h1 = (tag *% 0x9e3779b97f4a7c15) >> 32;
                const b0 = tag & bloom_mask;
                const b1 = h1 & bloom_mask;
                bloom[@intCast(b0 >> 6)] |= @as(u64, 1) << @truncate(b0);
                bloom[@intCast(b1 >> 6)] |= @as(u64, 1) << @truncate(b1);
            }
        }
        // Opening it looked over the whole table and the columns.
        letGo(&ids_map, 0, ids.len);
        letGo(&map, 0, map.memory.len);
        const self = try allocator.create(Disk);
        self.* = .{ .id = id, .file = file, .map = map, .segment = segment, .ids_file = ids_file, .ids_map = ids_map, .deleted = deleted, .seen = seen, .bloom = bloom, .bloom_mask = bloom_mask };
        return self;
    }

    /// Tells whether the files are what was written. It guards against accidents only.
    fn sumOf(self: *const Disk) u64 {
        const of_segment = hashMapped(0x5e6_5ca1e, &self.map);
        return @max(hashMapped(of_segment, &self.ids_map), 1);
    }

    /// Opens files that were just written, which are what they are to stay.
    fn openNew(allocator: Allocator, io: Io, dir: Io.Dir, id: u64) !*Disk {
        const self = try open(allocator, io, dir, id);
        self.sum = self.sumOf();
        return self;
    }

    /// Lets go of what has been read of it. A search that is reading it goes on as before.
    fn rest(self: *const Disk) void {
        letGo(&self.map, 0, self.map.memory.len);
        self.restIds();
    }

    fn restIds(self: *const Disk) void {
        letGo(&self.ids_map, 0, self.ids_map.memory.len);
    }

    fn close(self: *Disk, allocator: Allocator, io: Io) void {
        allocator.free(self.bloom);
        allocator.free(self.deleted);
        allocator.free(self.seen);
        self.segment.deinit(allocator);
        self.ids_map.destroy(io);
        self.ids_file.close(io);
        self.map.destroy(io);
        self.file.close(io);
        allocator.destroy(self);
    }

    fn live(self: *const Disk) u32 {
        return self.segment.doc_count - self.deleted_count;
    }

    /// Shows searches every removal so far.
    fn show(self: *Disk) void {
        @memcpy(self.seen, self.deleted);
        self.seen_count = self.deleted_count;
    }

    const FoundDoc = struct { doc: u32, bytes: []const u8 };

    /// The document with this id, skipping removed docs when `skip_deleted` is given.
    /// Returns both the doc id and its already-decompressed bytes so `Collection.get`
    /// never decompresses the same LZ4 block twice.
    fn findHashed(self: *const Disk, scratch: Allocator, schema: Schema, id: []const u8, hash: u64, skip_deleted: ?[]const u64) !?FoundDoc {
        const tag: u64 = hash & 0xffff_ffff;
        // Fast Bloom check in RAM: skip cold `.ids` mmap pages on definite misses.
        const h1 = (tag *% 0x9e3779b97f4a7c15) >> 32;
        const b0 = tag & self.bloom_mask;
        const b1 = h1 & self.bloom_mask;
        if ((self.bloom[@intCast(b0 >> 6)] & (@as(u64, 1) << @truncate(b0))) == 0 or
            (self.bloom[@intCast(b1 >> 6)] & (@as(u64, 1) << @truncate(b1))) == 0)
        {
            return null;
        }
        const ids = self.ids_map.memory;
        const mask = std.mem.readInt(u64, ids[8..16], .little) - 1;
        var at = tag & mask;
        while (true) : (at = (at + 1) & mask) {
            const slot = std.mem.readInt(u64, ids[ids_head + at * 8 ..][0..8], .little);
            if (slot == 0) return null;
            if (slot >> 32 != tag) continue;
            const doc: u32 = @intCast((slot & 0xffff_ffff) - 1);
            if (doc >= self.segment.doc_count) return error.CorruptCollection;
            if (skip_deleted) |bits| {
                if (bitHas(bits, doc)) continue;
            }
            // Two ids can share a tag, so the document is asked.
            const bytes = try self.segment.document(scratch, doc);
            const have = try document.idOf(scratch, schema, bytes) orelse continue;
            if (std.mem.eql(u8, have, id)) return .{ .doc = doc, .bytes = bytes };
        }
    }

    /// The document with this id, removed or not.
    fn find(self: *const Disk, scratch: Allocator, schema: Schema, id: []const u8) !?u32 {
        const hit = try self.findHashed(scratch, schema, id, idHash(id), null) orelse return null;
        return hit.doc;
    }
};

/// Writes one segment, with its table of ids, of the documents of `old` that are not in
/// `removed`: from what the segments hold and not from their documents, see `merge.zig`.
/// False, and nothing written, when no document is left. Touches nothing but the two files
/// it makes, so it can run beside everything else.
fn writeMerged(allocator: Allocator, io: Io, dir: Io.Dir, tracker: ?*power.Tracker, sync: bool, id: u64, old: []const *Disk, removed: []const ?[]u64) !bool {
    const sources = try allocator.alloc(merge_mod.Source, old.len);
    defer allocator.free(sources);
    for (sources, old, removed) |*source, disk, bits| source.* = .{ .segment = &disk.segment, .deleted = bits };
    const maps = try merge_mod.remaps(allocator, sources);
    defer merge_mod.freeRemaps(allocator, maps, maps);
    var total: u64 = 0;
    for (maps) |map| total += map.live;
    if (total == 0) return false;

    var name_buf: [32]u8 = undefined;
    var ids_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id});
    const ids_name = try std.fmt.bufPrint(&ids_buf, "{d}.ids", .{id});
    errdefer {
        power.remove(tracker, io, dir, name);
        power.remove(tracker, io, dir, ids_name);
    }
    {
        try power.creating(tracker, name);
        const file = try dir.createFile(io, name, .{});
        defer file.close(io);
        const buffer = try allocator.alloc(u8, 256 * 1024);
        defer allocator.free(buffer);
        var writer = file.writer(io, buffer);
        _ = try merge_mod.merge(allocator, sources, maps, &writer.interface, .{ .repack = false });
        try writer.interface.flush();
        if (sync or tracker != null) try power.sync(tracker, io, file, name);
    }
    {
        const slots = idsSlots(total);
        var ids_out = try WritableIds.open(io, dir, ids_name, slots, tracker);
        var finished = false;
        defer if (!finished) ids_out.abort(io);
        for (old, maps) |disk, map| {
            const ids = disk.ids_map.memory;
            var at: usize = ids_head;
            while (at < ids.len) : (at += 8) {
                const slot = std.mem.readInt(u64, ids[at..][0..8], .little);
                if (slot == 0) continue;
                const doc: u32 = @intCast((slot & 0xffff_ffff) - 1);
                if (doc >= disk.segment.doc_count) return error.CorruptCollection;
                idsPut(ids_out.map.memory, slots, slot >> 32, map.of(doc) orelse continue);
            }
        }
        try ids_out.finish(io, tracker, ids_name, sync or tracker != null);
        finished = true;
    }
    return true;
}

/// Makes the names in a directory safe from a power cut, where a directory can be synced.
fn syncDir(io: Io, dir: Io.Dir) void {
    const file = dir.openFile(io, ".", .{}) catch return;
    defer file.close(io);
    power.syncFile(io, file) catch {};
}

const FreshPart = struct {
    segment: Segment,
    bytes: []u8,
    first: usize,
    docs: usize,
    seen_deleted: u32 = 0,
};

/// Documents not yet in a segment on disk.
const Fresh = struct {
    arena: std.heap.ArenaAllocator,
    docs: std.ArrayList([]const u8) = .empty,
    id_hashes: std.ArrayList(u64) = .empty,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    deleted: std.ArrayList(u64) = .empty,
    deleted_count: u32 = 0,
    /// `deleted` as searches see it, and how many of the documents of the tail it removes.
    seen: std.ArrayList(u64) = .empty,
    seen_deleted_count: u32 = 0,
    seen_tail: u32 = 0,
    bytes: usize = 0,
    /// Immutable segments covering the first `parts_docs` documents without quadratic rebuilds.
    parts: std.ArrayList(FreshPart) = .empty,
    parts_docs: usize = 0,
    /// A small segment of the `tail_docs` documents after `parts_docs`.
    tail: ?Segment = null,
    tail_bytes: []u8 = &.{},
    tail_docs: usize = 0,

    fn deinit(self: *Fresh, allocator: Allocator) void {
        self.dropParts(allocator);
        self.parts.deinit(allocator);
        self.docs.deinit(allocator);
        self.id_hashes.deinit(allocator);
        self.by_id.deinit(allocator);
        self.deleted.deinit(allocator);
        self.seen.deinit(allocator);
        self.arena.deinit();
    }

    fn dropParts(self: *Fresh, allocator: Allocator) void {
        self.dropTail(allocator);
        for (self.parts.items) |*part| {
            part.segment.deinit(allocator);
            allocator.free(part.bytes);
        }
        self.parts.clearRetainingCapacity();
        self.parts_docs = 0;
    }

    fn dropTail(self: *Fresh, allocator: Allocator) void {
        if (self.tail) |*tail| {
            tail.deinit(allocator);
            allocator.free(self.tail_bytes);
            self.tail = null;
        }
        self.tail_docs = 0;
    }

    /// How many of the documents from `from` up to `to` are removed.
    fn removedIn(self: *const Fresh, from: usize, to: usize) u32 {
        if (self.deleted_count == 0 or from >= to) return 0;
        var count: u32 = 0;
        for (from..to) |doc| count += @intFromBool(bitHas(self.deleted.items, @intCast(doc)));
        return count;
    }

    fn clear(self: *Fresh, allocator: Allocator) void {
        self.dropParts(allocator);
        self.docs.clearRetainingCapacity();
        self.id_hashes.clearRetainingCapacity();
        self.by_id.clearRetainingCapacity();
        self.deleted.clearRetainingCapacity();
        self.deleted_count = 0;
        self.seen.clearRetainingCapacity();
        self.seen_deleted_count = 0;
        self.seen_tail = 0;
        self.bytes = 0;
        _ = self.arena.reset(.retain_capacity);
    }

    fn live(self: *const Fresh) usize {
        return self.docs.items.len - self.deleted_count;
    }

    fn add(self: *Fresh, allocator: Allocator, id: []const u8, hash: u64, json: []const u8) !void {
        const a = self.arena.allocator();
        const doc: u32 = @intCast(self.docs.items.len);
        try self.docs.ensureUnusedCapacity(allocator, 1);
        try self.id_hashes.ensureUnusedCapacity(allocator, 1);
        try self.by_id.ensureUnusedCapacity(allocator, 1);
        try self.seen.ensureTotalCapacity(allocator, self.deleted.items.len + 1);
        if (doc / 64 == self.deleted.items.len) try self.deleted.append(allocator, 0);
        const kept_json = try a.dupe(u8, json);
        const json_start = @intFromPtr(json.ptr);
        const id_start = @intFromPtr(id.ptr);
        const kept_id = if (id_start >= json_start and id_start + id.len <= json_start + json.len)
            kept_json[id_start - json_start ..][0..id.len]
        else
            try a.dupe(u8, id);
        self.docs.appendAssumeCapacity(kept_json);
        self.id_hashes.appendAssumeCapacity(hash);
        self.by_id.putAssumeCapacity(kept_id, doc);
        self.bytes += json.len;
    }

    fn remove(self: *Fresh, id: []const u8) bool {
        const entry = self.by_id.fetchRemove(id) orelse return false;
        bitSet(self.deleted.items, entry.value);
        self.deleted_count += 1;
        return true;
    }
};

/// One segment as a search sees it.
const View = struct {
    segment: *const Segment,
    deleted: query.Deleted,
};

/// What one document is ordered by, for one of the orders asked for.
const Key = struct {
    /// A document with no value comes last, whichever way the order goes.
    missing: bool = false,
    number: u128 = 0,
    text: []const u8 = "",
    text_descending: bool = false,
};

const Candidate = struct {
    view: u32,
    doc: u32,
    score: Score,
    keys: []const Key,

    fn before(newest_first: bool, a: Candidate, b: Candidate) bool {
        for (a.keys, b.keys) |x, y| {
            if (x.missing != y.missing) return y.missing;
            if (x.missing) continue;
            if (x.number != y.number) return x.number < y.number;
            const order = std.mem.order(u8, x.text, y.text);
            if (order != .eq) return (order == .lt) != x.text_descending;
        }
        if (newest_first) {
            if (a.view != b.view) return a.view > b.view;
            return a.doc > b.doc;
        }
        if (a.view != b.view) return a.view < b.view;
        return a.doc < b.doc;
    }
};

pub const Collection = struct {
    allocator: Allocator,
    io: Io,
    dir: Io.Dir,
    options: Options,
    /// Holds the schema.
    arena: std.heap.ArenaAllocator,
    schema: Schema,
    disks: std.ArrayList(*Disk) = .empty,
    fresh: Fresh,
    log: wal.Log,
    wal_id: u64,
    next_segment: u64,
    /// For the work of one call.
    scratch: std.heap.ArenaAllocator,
    /// The merge that is being done on another thread, if any.
    running: ?*Running = null,
    /// Set atomically by the background merge worker once `writeMerged` finishes,
    /// allowing readers/searches to opportunistically adopt completed merges in ~1 ns.
    merge_ready: std.atomic.Value(bool) = .init(false),
    /// How many ids were looked for in the segments since these last let go of their tables.
    looked_up: std.atomic.Value(u32) = .init(0),
    /// Held shared by whoever reads what searches see, and alone by the one thread that
    /// writes while it changes any of it. See `find`.
    guard: Io.RwLock = .init,
    /// What was left out of documents that were put, for whoever writes to tell of: it is known
    /// after `refresh`. See `Misfits`.
    misfits: Misfits = .{},
    /// How many wait to read. See `lockRead`.
    waiting: std.atomic.Value(u32) = .init(0),
    /// Removals from segments on disk that searches have not been shown yet.
    pending: std.ArrayList(Pending) = .empty,
    /// Whether anything has changed since searches were last shown.
    dirty: bool = true,
    /// Held for as long as the collection is open to be written, so that no other process
    /// (or other handle in this one) writes it too. Null when it is only read, and on a file
    /// system that has no locks.
    lock: ?Io.File = null,
    /// Opened by `openReadOnly`: nothing on disk is touched, and every change is refused.
    read_only: bool = false,
    /// Bytes of the log that were damaged when the collection was opened, with whole records
    /// after them: changes are lost. See `repairLog`.
    log_damage: u64 = 0,
    /// See `publish`.
    published: [4]std.atomic.Value(u64) = @splat(.init(0)),
    /// Where the documents of segments that are gone went, for the pages of `page`: the
    /// newest last. See `Move`.
    moves: std.ArrayList(Move) = .empty,

    const Pending = struct { disk: *Disk, doc: u32 };

    /// Values that are not of the kind their column has, and vectors of another length than
    /// theirs: the document is kept as it is, and is not found by them.
    pub const Misfits = struct {
        values: u64 = 0,
        /// The first few: which document, and which column or vector of it.
        some: [10]One = undefined,
        count: usize = 0,
        /// Fresh documents before this one have been looked at.
        looked: usize = 0,

        pub const One = struct { id: [64]u8, id_len: u8, column: []const u8 };

        fn look(self: *Misfits, doc: usize, read: document.Read) void {
            if (doc < self.looked) return;
            self.looked = doc + 1;
            if (read.mistyped == 0) return;
            self.values += read.mistyped;
            if (self.count == self.some.len) return;
            var id = read.id orelse "";
            id = id[0..@min(id.len, 64)];
            // Not in the middle of a character.
            while (id.len > 0 and !std.unicode.utf8ValidateSlice(id)) id.len -= 1;
            const one = &self.some[self.count];
            one.* = .{ .id = undefined, .id_len = @intCast(id.len), .column = read.misfit };
            @memcpy(one.id[0..id.len], id);
            self.count += 1;
        }

        /// Counts from here on.
        pub fn forget(self: *Misfits) void {
            self.values = 0;
            self.count = 0;
        }
    };

    /// A merge on its own thread. It reads segments, which never change, and a copy of which
    /// documents were removed when it began; it writes two new files and touches nothing else.
    const Running = struct {
        thread: std.Thread,
        done: std.atomic.Value(bool) = .init(false),
        ready_flag: *std.atomic.Value(bool),
        allocator: Allocator,
        io: Io,
        dir: Io.Dir,
        sync: bool,
        id: u64,
        old: []*Disk,
        /// Which documents of each were removed when the merge began: null for none.
        removed: []?[]u64,
        /// Whether a segment was written: not when every document was removed.
        result: anyerror!bool = false,
        /// What `Disk.sumOf` says of it. Read here, not by the search that takes it up.
        sum: u64 = 0,

        fn work(self: *Running) void {
            self.result = writeMerged(self.allocator, self.io, self.dir, null, self.sync, self.id, self.old, self.removed);
            // It read all of them, and they stay until the next write takes up what it made.
            for (self.old) |disk| disk.rest();
            if (self.result) |wrote| {
                if (wrote) if (Disk.openNew(self.allocator, self.io, self.dir, self.id)) |disk| {
                    self.sum = disk.sum;
                    disk.close(self.allocator, self.io);
                } else |_| {};
            } else |_| {}
            self.done.store(true, .release);
            self.ready_flag.store(true, .release);
        }

        fn free(self: *Running) void {
            const allocator = self.allocator;
            for (self.removed) |maybe| if (maybe) |bits| allocator.free(bits);
            allocator.free(self.removed);
            allocator.free(self.old);
            allocator.destroy(self);
        }
    };

    /// Makes a new collection in `path` under `parent`, which must not hold one already.
    pub fn create(allocator: Allocator, io: Io, parent: Io.Dir, path: []const u8, schema: Schema, options: Options) !Collection {
        if (schema.fields.len == 0) return error.NoFields;
        try schema.checkNames();
        for (schema.vectors) |v| try v.validate();
        var dir = try parent.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);
        if (dir.access(io, manifest_name, .{})) |_| return error.CollectionExists else |_| {}
        const lock = try lockDir(io, dir);
        errdefer if (lock) |file| file.close(io);
        // Another may have made one between the look and the lock.
        if (dir.access(io, manifest_name, .{})) |_| return error.CollectionExists else |_| {}

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const kept = try schema.dupe(arena.allocator());
        var log = try wal.Log.createWithSync(allocator, io, dir, "wal-1.log", options.power, options.sync);
        errdefer log.close();
        var self = Collection{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .options = options,
            .arena = arena,
            .schema = kept,
            .fresh = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .log = log,
            .wal_id = 1,
            .next_segment = 1,
            .scratch = std.heap.ArenaAllocator.init(allocator),
            .lock = lock,
        };
        try self.writeManifest(self.disks.items, 1);
        // The collection's own name is in the directory above.
        syncDir(io, parent);
        return self;
    }

    /// Takes the lock of a collection's directory: whoever has it is the one that writes
    /// there. It goes with the process, so one that dies leaves nothing to clear away. Null
    /// on a file system without locks.
    pub fn lockDir(io: Io, dir: Io.Dir) !?Io.File {
        return dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => error.CollectionInUse,
            error.FileLocksUnsupported => null,
            else => err,
        };
    }

    /// Opens the collection in `path` under `parent`, as it was at its last commit. Fails with
    /// `error.CollectionInUse` while another has it open: what is not in the manifest is
    /// cleared away here, and that may be what the other is writing.
    pub fn open(allocator: Allocator, io: Io, parent: Io.Dir, path: []const u8, options: Options) !Collection {
        return openAs(allocator, io, parent, path, options, false);
    }

    /// Opens the collection only to read it, as it was at its last commit. Nothing on disk is
    /// changed, so another process may have it open and be writing it; what that one does
    /// afterwards is not seen here.
    pub fn openReadOnly(allocator: Allocator, io: Io, parent: Io.Dir, path: []const u8, options: Options) !Collection {
        // A flush or a merge may remove a file of the manifest just read, but only once another
        // manifest is in its place. So a file that is missing while the manifest stays the same
        // is lost, and otherwise there is a newer state to read.
        var before = try readManifestFile(allocator, io, parent, path);
        defer allocator.free(before);
        var tries: usize = 0;
        while (true) : (tries += 1) {
            return openAs(allocator, io, parent, path, options, true) catch |err| {
                if (err != error.FileNotFound or tries == 10_000) return err;
                const after = try readManifestFile(allocator, io, parent, path);
                const same = std.mem.eql(u8, before, after);
                allocator.free(before);
                before = after;
                if (same) return err;
                continue;
            };
        }
    }

    fn readManifestFile(allocator: Allocator, io: Io, parent: Io.Dir, path: []const u8) ![]u8 {
        var dir = try parent.openDir(io, path, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, manifest_name, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => error.NoCollection,
            else => err,
        };
    }

    fn openAs(allocator: Allocator, io: Io, parent: Io.Dir, path: []const u8, options: Options, read_only: bool) !Collection {
        var dir = try parent.openDir(io, path, .{ .iterate = true });
        errdefer dir.close(io);
        // Looked for first, so that no lock is left in a directory with no collection in it.
        dir.access(io, manifest_name, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.NoCollection,
            else => return err,
        };
        const lock = if (read_only) null else try lockDir(io, dir);
        errdefer if (lock) |file| file.close(io);
        const bytes = dir.readFileAlloc(io, manifest_name, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return error.NoCollection,
            else => return err,
        };
        defer allocator.free(bytes);

        var self = Collection{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .options = options,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .schema = undefined,
            .fresh = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .log = undefined,
            .wal_id = 0,
            .next_segment = 0,
            .scratch = std.heap.ArenaAllocator.init(allocator),
            .lock = lock,
            .read_only = read_only,
        };
        errdefer {
            for (self.disks.items) |disk| disk.close(allocator, io);
            self.disks.deinit(allocator);
            self.pending.deinit(allocator);
            self.fresh.deinit(allocator);
            self.scratch.deinit();
            self.arena.deinit();
        }
        try self.readManifest(bytes);
        if (options.check) _ = try self.check();
        if (!read_only) try self.sweep();

        // What the log holds is done again over the segments.
        var name_buf: [40]u8 = undefined;
        const log_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{self.wal_id});
        const logged = try dir.readFileAlloc(io, log_name, allocator, .unlimited);
        defer allocator.free(logged);
        // A log is this short when its first write was cut: nothing was ever in it.
        const unwritten = logged.len < wal.magic.len;
        var reader = try wal.Reader.init(if (unwritten) wal.magic else logged);
        // Where the whole records are, when there is damage among them.
        var whole: std.ArrayList([2]usize) = .empty;
        defer whole.deinit(allocator);
        var from: usize = 0;
        while (true) {
            const record = reader.next() orelse {
                const good = reader.good;
                if (!reader.resumeAfter()) break;
                try whole.append(allocator, .{ from, good });
                from = reader.good;
                self.log_damage += from - good;
                continue;
            };
            _ = self.scratch.reset(.retain_capacity);
            switch (record.kind) {
                .put => {
                    const id = try document.idOf(self.scratch.allocator(), self.schema, record.payload) orelse return error.CorruptLog;
                    try self.applyPut(id, record.payload);
                },
                .delete => _ = try self.applyDelete(record.payload),
            }
        }
        if (self.log_damage > 0 and !read_only) {
            try whole.append(allocator, .{ from, reader.good });
            reader.good = try self.repairLog(log_name, logged, whole.items);
        }
        self.log = if (read_only)
            try wal.Log.openRead(allocator, io, dir, log_name, reader.good)
        else if (unwritten)
            try wal.Log.createWithSync(allocator, io, dir, log_name, options.power, options.sync)
        else
            try wal.Log.openAt(allocator, io, dir, log_name, reader.good, options.power);
        for (self.disks.items) |disk| disk.show();
        self.pending.clearRetainingCapacity();
        return self;
    }

    /// Writes a damaged log again with the records of it that are whole, and keeps the one
    /// that was found beside it, as `wal-3.log.damaged`. Returns the length of the new one.
    fn repairLog(self: *Collection, name: []const u8, found: []const u8, whole: []const [2]usize) !u64 {
        const io = self.io;
        const tracker = self.options.power;
        var kept_buf: [64]u8 = undefined;
        var nth: usize = 0;
        // One of an earlier time is not written over.
        const kept_file = while (true) : (nth += 1) {
            const kept_name = if (nth == 0) try std.fmt.bufPrint(&kept_buf, "{s}.damaged", .{name}) else try std.fmt.bufPrint(&kept_buf, "{s}.damaged-{d}", .{ name, nth });
            break self.dir.createFile(io, kept_name, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => if (nth < 1000) continue else return err,
                else => return err,
            };
        };
        {
            defer kept_file.close(io);
            try kept_file.writePositionalAll(io, found, 0);
            try power.syncFile(io, kept_file);
        }
        var tmp_buf: [64]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{name});
        var length: u64 = 0;
        {
            try power.creating(tracker, tmp);
            const file = try self.dir.createFile(io, tmp, .{});
            defer file.close(io);
            for (whole) |part| {
                try file.writePositionalAll(io, found[part[0]..part[1]], length);
                length += part[1] - part[0];
            }
            try power.sync(tracker, io, file, tmp);
        }
        if (tracker) |it| try it.renaming(tmp, name);
        try self.dir.rename(tmp, self.dir, name, io);
        syncDir(io, self.dir);
        return length;
    }

    /// Reads every segment through, and fails with `error.CorruptCollection` when one is not
    /// what was written. Returns how many were written before there was anything to tell it by.
    pub fn check(self: *const Collection) !usize {
        var unknown: usize = 0;
        for (self.disks.items) |disk| {
            if (disk.sum == 0) {
                unknown += 1;
                for (disk.segment.vectors) |*one| if (one.index.verify() == false) return error.CorruptCollection;
            } else if (disk.sumOf() != disk.sum) return error.CorruptCollection;
        }
        return unknown;
    }

    /// Closes the collection. Changes since the last commit are lost.
    pub fn close(self: *Collection) void {
        // A merge still running is waited for and thrown away: taking it up would write
        // down removals that may not have been committed.
        if (self.running) |running| {
            running.thread.join();
            self.removeFiles(running.id);
            running.free();
        }
        self.log.close();
        for (self.disks.items) |disk| disk.close(self.allocator, self.io);
        self.disks.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.forgetMoves();
        self.moves.deinit(self.allocator);
        self.fresh.deinit(self.allocator);
        self.scratch.deinit();
        self.arena.deinit();
        if (self.lock) |file| file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }

    /// Takes the guard to read. A batch that holds it sees that somebody waits: `Batch.giveWay`.
    pub fn lockRead(self: *Collection) void {
        if (self.guard.tryLockShared(self.io)) return;
        _ = self.waiting.fetchAdd(1, .acq_rel);
        self.guard.lockSharedUncancelable(self.io);
        _ = self.waiting.fetchSub(1, .acq_rel);
    }

    /// Never waits for a write: while one is going on this is how things were before it.
    pub fn stats(self: *Collection) Stats {
        if (self.guard.tryLockShared(self.io)) {
            defer self.guard.unlockShared(self.io);
            return self.tally();
        }
        return .{
            .documents = @intCast(self.published[0].load(.monotonic)),
            .segments = @intCast(self.published[1].load(.monotonic)),
            .fresh = @intCast(self.published[2].load(.monotonic)),
            .removed = @intCast(self.published[3].load(.monotonic)),
        };
    }

    fn tally(self: *const Collection) Stats {
        var out = Stats{ .documents = self.fresh.live(), .segments = self.disks.items.len, .fresh = self.fresh.live(), .removed = 0 };
        for (self.disks.items) |disk| {
            out.documents += disk.live();
            out.removed += disk.deleted_count;
        }
        return out;
    }

    /// Keeps the numbers for a `stats` that cannot count. The guard is held alone.
    fn publish(self: *Collection) void {
        const now = self.tally();
        self.published[0].store(now.documents, .monotonic);
        self.published[1].store(now.segments, .monotonic);
        self.published[2].store(now.fresh, .monotonic);
        self.published[3].store(now.removed, .monotonic);
    }

    /// Adds a document, in place of any other with its id. It can be searched for at once,
    /// and is done when `commit` returns.
    pub fn put(self: *Collection, json: []const u8) !void {
        if (self.read_only) return error.ReadOnly;
        _ = self.scratch.reset(.retain_capacity);
        const line = std.mem.trim(u8, json, " \t\r\n");
        const id = try document.validateId(self.scratch.allocator(), self.schema, line) orelse return error.NoId;
        const wal_mark = self.log.pending.items.len;
        try self.log.append(.put, line);
        errdefer self.log.pending.items.len = wal_mark;
        try self.applyPut(id, line);
    }

    /// Holds `self.guard` across a sequence of `put` / `putValidated` calls to eliminate
    /// per-document RwLock overhead during bulk imports. Searches do not wait for all of it:
    /// now and then those that have come are let in.
    pub const Batch = struct {
        collection: *Collection,
        locked: bool = false,
        /// When the guard was taken, and how many documents since that was looked at.
        since: Io.Timestamp = .zero,
        unasked: u32 = 0,
        /// How many more documents there may be: with none left only those that take the
        /// place of another are put, and the rest are `error.QuotaExceeded`.
        room: u64 = std.math.maxInt(u64),
        /// Whether `put` refuses a document whose id cannot be written in an address, with
        /// `error.UnaddressableId`: see `document.addressable`.
        addressed: bool = false,

        /// How long searches may be kept waiting, about.
        const hold_ns = 4 * std.time.ns_per_ms;

        fn hold(self: *Batch) void {
            const col = self.collection;
            if (self.locked) {
                self.unasked += 1;
                if (self.unasked < 16) return;
                self.unasked = 0;
                if (col.waiting.load(.monotonic) == 0) return;
                if (self.since.untilNow(col.io, .awake).toNanoseconds() < hold_ns) return;
                self.end();
                // The guard is anybody's now, and this thread would be the first to take it
                // again: those that wait have to wake up. They are not waited for forever.
                var turns: usize = 0;
                while (turns < 100 and col.waiting.load(.acquire) > 0) : (turns += 1) {
                    col.io.sleep(.fromMicroseconds(20), .awake) catch break;
                }
            }
            col.guard.lockUncancelable(col.io);
            self.locked = true;
            self.since = .now(col.io, .awake);
        }

        pub fn put(self: *Batch, json: []const u8) !void {
            const col = self.collection;
            _ = col.scratch.reset(.retain_capacity);
            const line = std.mem.trim(u8, json, " \t\r\n");
            const id = try document.validateId(col.scratch.allocator(), col.schema, line) orelse return error.NoId;
            if (self.addressed and !document.addressable(id)) return error.UnaddressableId;
            try self.putChecked(id, line);
        }

        /// Fast path when the caller has already validated JSON object syntax and extracted `id`.
        pub fn putValidated(self: *Batch, id: []const u8, line: []const u8) !void {
            _ = self.collection.scratch.reset(.retain_capacity);
            return self.putChecked(id, line);
        }

        fn putChecked(self: *Batch, id: []const u8, line: []const u8) !void {
            const col = self.collection;
            if (col.read_only) return error.ReadOnly;
            const wal_mark = col.log.pending.items.len;
            try col.log.append(.put, line);
            errdefer col.log.pending.items.len = wal_mark;
            self.hold();
            const hash = idHash(id);
            try col.fresh.docs.ensureUnusedCapacity(col.allocator, 1);
            try col.fresh.id_hashes.ensureUnusedCapacity(col.allocator, 1);
            try col.fresh.by_id.ensureUnusedCapacity(col.allocator, 1);
            if (!try col.removeOneHashed(id, hash)) {
                if (self.room == 0) return error.QuotaExceeded;
                self.room -= 1;
            }
            try col.fresh.add(col.allocator, id, hash, line);
            col.dirty = true;
        }

        /// Fast path for `action=create`: checks existence under the held batch guard
        /// without decompressing docs on miss, and inserts if absent. Returns `false` if `id` already exists.
        pub fn putIfAbsent(self: *Batch, id: []const u8, line: []const u8) !bool {
            const col = self.collection;
            if (col.read_only) return error.ReadOnly;
            self.hold();
            if (col.fresh.by_id.contains(id)) return false;
            const hash = idHash(id);
            if (col.disks.items.len > 0) {
                _ = col.scratch.reset(.retain_capacity);
                col.countLookup();
                var at = col.disks.items.len;
                while (at > 0) {
                    at -= 1;
                    const disk = col.disks.items[at];
                    if (disk.live() == 0) continue;
                    if (try disk.findHashed(col.scratch.allocator(), col.schema, id, hash, disk.deleted) != null) return false;
                }
            }
            if (self.room == 0) return error.QuotaExceeded;
            const wal_mark = col.log.pending.items.len;
            try col.log.append(.put, line);
            errdefer col.log.pending.items.len = wal_mark;
            try col.fresh.add(col.allocator, id, hash, line);
            self.room -= 1;
            col.dirty = true;
            return true;
        }

        pub fn end(self: *Batch) void {
            if (self.locked) {
                self.collection.guard.unlock(self.collection.io);
                self.locked = false;
            }
        }
    };

    pub fn beginBatch(self: *Collection) Batch {
        return .{ .collection = self };
    }

    /// Removes the document with this id. Returns whether there was one.
    pub fn delete(self: *Collection, id: []const u8) !bool {
        if (self.read_only) return error.ReadOnly;
        _ = self.scratch.reset(.retain_capacity);
        const wal_mark = self.log.pending.items.len;
        try self.log.append(.delete, id);
        errdefer self.log.pending.items.len = wal_mark;
        return self.applyDelete(id);
    }

    /// Makes every change so far done: they outlast this process. Now and then this also
    /// writes the fresh documents as a segment, and merges segments. `flush`, `merge` and
    /// `optimize` commit too.
    pub fn commit(self: *Collection) !void {
        if (self.read_only) return error.ReadOnly;
        try self.log.commit(self.options.sync);
        if (self.fresh.docs.items.len >= self.options.flush_docs or self.fresh.bytes >= self.options.flush_bytes) return self.flush();
        try self.takeUp(false);
    }

    fn applyPut(self: *Collection, id: []const u8, json: []const u8) !void {
        const hash = idHash(id);
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        try self.fresh.docs.ensureUnusedCapacity(self.allocator, 1);
        try self.fresh.id_hashes.ensureUnusedCapacity(self.allocator, 1);
        try self.fresh.by_id.ensureUnusedCapacity(self.allocator, 1);
        _ = try self.removeOneHashed(id, hash);
        try self.fresh.add(self.allocator, id, hash, json);
        self.dirty = true;
    }

    fn applyDelete(self: *Collection, id: []const u8) !bool {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        return self.removeOneHashed(id, idHash(id));
    }

    /// Only whoever writes counts, so nothing is lost between the two steps.
    inline fn countLookup(self: *Collection) void {
        self.looked_up.store(self.looked_up.load(.monotonic) +| 1, .monotonic);
    }

    fn removeOneHashed(self: *Collection, id: []const u8, hash: u64) !bool {
        self.dirty = true;
        if (self.fresh.remove(id)) return true;
        if (self.disks.items.len == 0) return false;
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        self.countLookup();
        // At most one segment has it and not removed.
        var at = self.disks.items.len;
        while (at > 0) {
            at -= 1;
            const disk = self.disks.items[at];
            if (disk.live() == 0) continue;
            const hit = try disk.findHashed(self.scratch.allocator(), self.schema, id, hash, disk.deleted) orelse continue;
            bitSet(disk.deleted, hit.doc);
            disk.deleted_count += 1;
            self.pending.appendAssumeCapacity(.{ .disk = disk, .doc = hit.doc });
            return true;
        }
        return false;
    }

    /// The document with this id as it was put, or null.
    pub fn get(self: *Collection, arena: Allocator, id: []const u8) !?[]const u8 {
        self.lockRead();
        defer self.guard.unlockShared(self.io);
        if (self.fresh.by_id.get(id)) |doc| return try arena.dupe(u8, self.fresh.docs.items[doc]);
        const hash = idHash(id);
        var at = self.disks.items.len;
        while (at > 0) {
            at -= 1;
            const disk = self.disks.items[at];
            if (disk.live() == 0) continue;
            const hit = try disk.findHashed(arena, self.schema, id, hash, disk.deleted) orelse continue;
            if (hit.bytes.len > 0 and disk.segment.stored.len > 0) {
                const base = @intFromPtr(disk.segment.stored.ptr);
                const ptr = @intFromPtr(hit.bytes.ptr);
                if (ptr >= base and ptr < base + disk.segment.stored.len) {
                    return try arena.dupe(u8, hit.bytes);
                }
            }
            return hit.bytes;
        }
        return null;
    }

    /// Remembers where documents went, for the readers that are between two pages of them.
    /// The guard is held alone.
    fn remember(self: *Collection, from: Move.From, docs: u32, removed: ?[]const u64, to: ?u64, first: u32) u32 {
        var gone: u32 = 0;
        const kept: ?[]u64 = if (removed) |bits| kept: {
            for (bits) |word| gone += @popCount(word);
            break :kept self.allocator.dupe(u64, bits) catch {
                // Better to say that the segments have changed than to be wrong about how.
                self.forgetMoves();
                return docs - gone;
            };
        } else null;
        if (self.moves.items.len >= Move.most) {
            if (self.moves.orderedRemove(0).removed) |bits| self.allocator.free(bits);
        }
        self.moves.append(self.allocator, .{ .from = from, .removed = kept, .to = to, .first = first }) catch {
            if (kept) |bits| self.allocator.free(bits);
            self.forgetMoves();
        };
        return docs - gone;
    }

    fn forgetMoves(self: *Collection) void {
        for (self.moves.items) |move| if (move.removed) |bits| self.allocator.free(bits);
        self.moves.clearRetainingCapacity();
    }

    /// Follows a place to where its document, or the first that is left after it, is now.
    fn follow(self: *const Collection, start: Move.From, start_doc: u32) ?struct { at: usize, doc: u32 } {
        var from = start;
        var doc = start_doc;
        for (self.moves.items) |move| {
            if (!std.meta.eql(move.from, from)) continue;
            from = .{ .disk = move.to orelse return null };
            doc = move.first + doc - (if (move.removed) |bits| setBefore(bits, doc) else 0);
        }
        if (from != .disk) return null;
        for (self.disks.items, 0..) |disk, at| {
            if (disk.id == from.disk and doc <= disk.segment.doc_count) return .{ .at = at, .doc = doc };
        }
        return null;
    }

    /// Reads up to `limit` published documents (and at most `max_bytes`, always at least one
    /// document) starting at `from`. Segments are read in their order, so a document written
    /// while the pages are read is in them or not. When segments were flushed or merged since
    /// `from` was given out, it is followed to where they went; `error.Moved` says that this
    /// is not known, as when the collection was opened again in between.
    pub fn page(self: *Collection, arena: Allocator, from: ?Cursor, limit: usize, max_bytes: usize) !Page {
        self.lockRead();
        defer self.guard.unlockShared(self.io);
        const disks = self.disks.items;
        const fresh = &self.fresh;
        const shown = fresh.parts_docs + (if (fresh.tail != null) fresh.tail_docs else 0);
        var documents: std.ArrayList([]const u8) = .empty;
        var bytes: usize = 0;
        var at: usize = 0;
        var doc: u32 = 0;
        if (from) |cursor| switch (cursor) {
            .disk => |it| {
                const place = self.follow(.{ .disk = it.id }, it.doc) orelse return error.Moved;
                at = place.at;
                doc = place.doc;
            },
            .fresh => |it| {
                if (it.after == self.wal_id and it.doc <= shown) {
                    at = disks.len;
                    doc = it.doc;
                } else {
                    const place = self.follow(.{ .fresh = it.after }, it.doc) orelse return error.Moved;
                    at = place.at;
                    doc = place.doc;
                }
            },
        };
        while (at < disks.len) : ({
            at += 1;
            doc = 0;
        }) {
            const disk = disks[at];
            var doc_cache = Segment.DocCache{};
            while (doc < disk.segment.doc_count) : (doc += 1) {
                if (bitHas(disk.seen, doc)) continue;
                if (documents.items.len >= limit or (documents.items.len > 0 and bytes >= max_bytes)) {
                    return .{ .documents = documents.items, .next = .{ .disk = .{ .id = disk.id, .doc = doc } } };
                }
                const one = try disk.segment.documentOwned(arena, doc, &doc_cache);
                try documents.append(arena, one);
                bytes += one.len;
            }
        }
        if (doc > shown) return error.Moved;
        while (doc < shown) : (doc += 1) {
            if (doc / 64 < fresh.seen.items.len and bitHas(fresh.seen.items, doc)) continue;
            if (documents.items.len >= limit or (documents.items.len > 0 and bytes >= max_bytes)) {
                return .{ .documents = documents.items, .next = .{ .fresh = .{ .after = self.wal_id, .doc = doc } } };
            }
            const one = try arena.dupe(u8, fresh.docs.items[doc]);
            try documents.append(arena, one);
            bytes += one.len;
        }
        return .{ .documents = documents.items, .next = null };
    }

    // ---- Flushing and merging ----

    /// The documents a new segment is made of, in order.
    const FeedItem = struct {
        json: []const u8,
        hash: ?u64 = null,
    };

    const Feed = struct {
        fresh: ?*const Fresh = null,
        disks: []const *Disk = &.{},
        at: usize = 0,
        doc: u32 = 0,

        fn next(self: *Feed, scratch: Allocator) !?FeedItem {
            if (self.fresh) |fresh| {
                while (self.doc < fresh.docs.items.len) {
                    const doc = self.doc;
                    self.doc += 1;
                    if (!bitHas(fresh.deleted.items, doc)) return .{ .json = fresh.docs.items[doc], .hash = fresh.id_hashes.items[doc] };
                }
                return null;
            }
            while (self.at < self.disks.len) {
                const disk = self.disks[self.at];
                while (self.doc < disk.segment.doc_count) {
                    const doc = self.doc;
                    self.doc += 1;
                    if (!bitHas(disk.deleted, doc)) return .{ .json = try disk.segment.document(scratch, doc) };
                }
                self.at += 1;
                self.doc = 0;
            }
            return null;
        }
    };

    /// Writes a segment of the documents `feed` gives, with its table of ids, and opens it.
    /// Null when there were no documents. The files are on disk when this returns, and are
    /// part of the collection only once a manifest names them.
    fn writeSegment(self: *Collection, feed: *Feed) !?*Disk {
        const allocator = self.allocator;
        const io = self.io;
        const id = self.next_segment;
        self.next_segment += 1;
        errdefer self.removeFiles(id);
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id});
        var ids_buf: [32]u8 = undefined;
        const ids_name = try std.fmt.bufPrint(&ids_buf, "{d}.ids", .{id});

        var hashes: std.ArrayList(u64) = .empty;
        defer hashes.deinit(allocator);
        {
            try power.creating(self.options.power, name);
            const file = try self.dir.createFile(io, name, .{});
            defer file.close(io);
            const buffer = try allocator.alloc(u8, 256 * 1024);
            defer allocator.free(buffer);
            var writer = file.writer(io, buffer);
            var builder = try segment_mod.Builder.initTo(allocator, self.schema.fields, self.schema.text, &writer.interface);
            defer builder.deinit();
            try builder.setColumns(self.schema.columns);
            try builder.setVectors(self.schema.vectors);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            while (try feed.next(scratch.allocator())) |item| {
                const read = try document.read(scratch.allocator(), self.schema, item.json);
                if (feed.fresh != null) self.misfits.look(feed.doc - 1, read);
                _ = try builder.addFull(item.json, read.values, read.column_values, read.vector_values);
                try hashes.append(allocator, item.hash orelse idHash(read.id orelse return error.CorruptCollection));
                _ = scratch.reset(.retain_capacity);
            }
            if (hashes.items.len == 0) {
                power.remove(self.options.power, io, self.dir, name);
                return null;
            }
            _ = try builder.finishTo();
            try writer.interface.flush();
            if (self.options.sync or self.options.power != null) try power.sync(self.options.power, io, file, name);
        }
        {
            const slots = idsSlots(hashes.items.len);
            var ids_out = try WritableIds.open(io, self.dir, ids_name, slots, self.options.power);
            var finished = false;
            defer if (!finished) ids_out.abort(io);
            for (hashes.items, 0..) |hash, doc| {
                idsPut(ids_out.map.memory, slots, hash & 0xffff_ffff, @intCast(doc));
            }
            try ids_out.finish(io, self.options.power, ids_name, self.options.sync);
            finished = true;
        }
        return try Disk.openNew(allocator, io, self.dir, id);
    }

    fn removeFiles(self: *Collection, id: u64) void {
        var name_buf: [32]u8 = undefined;
        if (std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id})) |name| power.remove(self.options.power, self.io, self.dir, name) else |_| {}
        if (std.fmt.bufPrint(&name_buf, "{d}.ids", .{id})) |name| power.remove(self.options.power, self.io, self.dir, name) else |_| {}
    }

    /// Writes the fresh documents as a segment and starts a new log. After an error the
    /// collection should be closed and opened again.
    pub fn flush(self: *Collection) !void {
        if (self.read_only) return error.ReadOnly;
        try self.log.commit(self.options.sync);
        try self.writeFresh();
        try self.takeUp(false);
        if (!self.options.auto_merge) return;
        if (self.options.background and self.options.power == null) try self.startMerge() else try self.merge();
    }

    fn writeIdsFromHashes(self: *Collection, id: u64, hashes: []const u64) !void {
        var ids_buf: [32]u8 = undefined;
        const ids_name = try std.fmt.bufPrint(&ids_buf, "{d}.ids", .{id});
        const slots = idsSlots(hashes.len);
        var ids_out = try WritableIds.open(self.io, self.dir, ids_name, slots, self.options.power);
        var finished = false;
        defer if (!finished) ids_out.abort(self.io);
        for (hashes, 0..) |hash, doc| {
            idsPut(ids_out.map.memory, slots, hash & 0xffff_ffff, @intCast(doc));
        }
        try ids_out.finish(self.io, self.options.power, ids_name, self.options.sync);
        finished = true;
    }

    /// Writes `fresh` as a disk segment, reusing already-built `fresh.parts` when clean.
    fn writeFreshSegment(self: *Collection) !?*Disk {
        const fresh = &self.fresh;
        const count = fresh.docs.items.len;
        if (count == 0 or count == fresh.deleted_count) return null;

        // Fast Path A: a single clean FreshPart already covers all fresh documents verbatim.
        if (fresh.deleted_count == 0 and fresh.parts.items.len == 1 and fresh.parts_docs == count) {
            const id = self.next_segment;
            self.next_segment += 1;
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id});
            errdefer self.removeFiles(id);
            {
                try power.creating(self.options.power, name);
                const file = try self.dir.createFile(self.io, name, .{});
                defer file.close(self.io);
                try file.writePositionalAll(self.io, fresh.parts.items[0].bytes, 0);
                if (self.options.sync or self.options.power != null) try power.sync(self.options.power, self.io, file, name);
            }
            try self.writeIdsFromHashes(id, fresh.id_hashes.items);
            return try Disk.openNew(self.allocator, self.io, self.dir, id);
        }

        // Fast Path B: clean fresh docs where at least half are already indexed in `fresh.parts`.
        // Build only the new delta and merge without re-parsing/re-tokenizing/re-LZ4 (supports vector segments too).
        if (fresh.deleted_count == 0 and fresh.parts.items.len > 0 and fresh.parts_docs * 2 >= count) {
            const allocator = self.allocator;
            var delta_bytes: ?[]u8 = null;
            var delta_seg: ?Segment = null;
            defer {
                if (delta_seg) |*s| s.deinit(allocator);
                if (delta_bytes) |b| allocator.free(b);
            }
            if (count > fresh.parts_docs) {
                delta_bytes = try self.buildFrom(fresh.parts_docs, count);
                delta_seg = try Segment.init(allocator, delta_bytes.?);
            }
            const src_count = fresh.parts.items.len + @intFromBool(delta_seg != null);
            const sources = try allocator.alloc(merge_mod.Source, src_count);
            defer allocator.free(sources);
            for (fresh.parts.items, 0..) |*part, i| sources[i] = .{ .segment = &part.segment, .deleted = null };
            if (delta_seg) |*seg| sources[fresh.parts.items.len] = .{ .segment = seg, .deleted = null };
            const maps = try merge_mod.remaps(allocator, sources);
            defer merge_mod.freeRemaps(allocator, maps, maps);

            const id = self.next_segment;
            self.next_segment += 1;
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{id});
            var ok = true;
            {
                try power.creating(self.options.power, name);
                const file = try self.dir.createFile(self.io, name, .{});
                defer file.close(self.io);
                const buffer = try allocator.alloc(u8, 256 * 1024);
                defer allocator.free(buffer);
                var writer = file.writer(self.io, buffer);
                _ = merge_mod.merge(allocator, sources, maps, &writer.interface, .{ .repack = false }) catch |err| switch (err) {
                    error.KeyOutOfOrder => {
                        ok = false;
                    },
                    else => {
                        self.removeFiles(id);
                        return err;
                    },
                };
                if (ok) {
                    try writer.interface.flush();
                    if (self.options.sync or self.options.power != null) try power.sync(self.options.power, self.io, file, name);
                }
            }
            if (ok) {
                errdefer self.removeFiles(id);
                try self.writeIdsFromHashes(id, fresh.id_hashes.items);
                return try Disk.openNew(allocator, self.io, self.dir, id);
            }
            self.removeFiles(id);
        }

        var feed = Feed{ .fresh = fresh };
        return self.writeSegment(&feed);
    }

    /// The fresh documents become a segment, and the log starts again. All of it or none:
    /// when it fails the collection is as it was.
    fn writeFresh(self: *Collection) !void {
        // Nothing has changed since the last flush.
        if (self.log.written == wal.magic.len) return;

        const made = try self.writeFreshSegment();
        errdefer if (made) |disk| {
            const id = disk.id;
            disk.close(self.allocator, self.io);
            self.removeFiles(id);
        };
        var list: std.ArrayList(*Disk) = .empty;
        errdefer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, self.disks.items);
        if (made) |disk| try list.append(self.allocator, disk);

        var name_buf: [40]u8 = undefined;
        const new_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{self.wal_id + 1});
        var new_log = try wal.Log.createWithSync(self.allocator, self.io, self.dir, new_name, self.options.power, self.options.sync);
        errdefer new_log.close();
        try self.writeManifest(list.items, self.wal_id + 1);

        // The new state is the collection now.
        var old_buf: [40]u8 = undefined;
        const old_name = try std.fmt.bufPrint(&old_buf, "wal-{d}.log", .{self.wal_id});
        self.log.close();
        self.log = new_log;
        {
            self.guard.lockUncancelable(self.io);
            defer self.guard.unlock(self.io);
            defer self.publish();
            const fresh = &self.fresh;
            _ = self.remember(.{ .fresh = self.wal_id }, @intCast(fresh.docs.items.len), if (fresh.deleted_count > 0) fresh.deleted.items else null, if (made) |disk| disk.id else null, 0);
            self.wal_id += 1;
            self.disks.deinit(self.allocator);
            self.disks = list;
            self.fresh.clear(self.allocator);
            self.misfits.looked = 0;
            // Searches go from the fresh documents they had to the segment of all of them, and
            // are shown what was removed with what took its place.
            self.showRemoved();
            self.dirty = false;
        }
        power.remove(self.options.power, self.io, self.dir, old_name);
        if (self.hasReadyMerge()) {
            if (self.log.commit(self.options.sync)) |_| {
                self.takeUp(false) catch {};
            } else |_| {}
        }
    }

    /// Shows searches the removals from segments on disk that they have not seen. The guard
    /// is held alone.
    fn showRemoved(self: *Collection) void {
        for (self.pending.items) |item| {
            if (bitHas(item.disk.seen, item.doc)) continue;
            bitSet(item.disk.seen, item.doc);
            item.disk.seen_count += 1;
        }
        self.pending.clearRetainingCapacity();
    }

    /// Merges segments until none are due: neighbours of about one size once there are
    /// `merge_factor` of them, and any segment more than half removed. Commits first: a merge
    /// writes down which documents are removed, and that must not run ahead of the log.
    pub fn merge(self: *Collection) !void {
        if (self.read_only) return error.ReadOnly;
        try self.log.commit(self.options.sync);
        try self.takeUp(true);
        while (self.dueForMerge()) |run| try self.mergeRun(run.start, run.len);
    }

    /// Starts on another thread the merge that is due, if one is and none is running.
    fn startMerge(self: *Collection) !void {
        if (self.running != null) return;
        const run = self.dueForMerge() orelse return;
        const allocator = self.allocator;
        const running = try allocator.create(Running);
        errdefer allocator.destroy(running);
        const old = try allocator.dupe(*Disk, self.disks.items[run.start..][0..run.len]);
        errdefer allocator.free(old);
        const removed = try allocator.alloc(?[]u64, old.len);
        var copied: usize = 0;
        errdefer {
            for (removed[0..copied]) |maybe| if (maybe) |bits| allocator.free(bits);
            allocator.free(removed);
        }
        for (removed, old) |*slot, disk| {
            slot.* = if (disk.deleted_count > 0) try allocator.dupe(u64, disk.deleted) else null;
            copied += 1;
        }
        running.* = .{ .thread = undefined, .ready_flag = &self.merge_ready, .allocator = allocator, .io = self.io, .dir = self.dir, .sync = self.options.sync, .id = self.next_segment, .old = old, .removed = removed };
        running.thread = try std.Thread.spawn(.{}, Running.work, .{running});
        self.next_segment += 1;
        self.running = running;
    }

    /// Whether writes have left tables of ids in memory, which searches do not read.
    pub inline fn hasIdleIds(self: *const Collection) bool {
        return self.looked_up.load(.monotonic) >= idle_ids_after;
    }

    /// Lets go of the tables of ids. For whoever writes, or holds what keeps writes away.
    pub fn restIds(self: *Collection) void {
        self.looked_up.store(0, .monotonic);
        for (self.disks.items) |disk| disk.restIds();
    }

    pub inline fn hasReadyMerge(self: *const Collection) bool {
        return self.merge_ready.load(.acquire);
    }

    /// Takes up the merge done on another thread, once it is done or, with `wait`, now. The
    /// log must be committed: this writes down which documents are removed.
    pub fn takeUp(self: *Collection, wait: bool) !void {
        const running = self.running orelse {
            self.merge_ready.store(false, .release);
            return;
        };
        if (!wait and !running.done.load(.acquire)) return;
        running.thread.join();
        self.running = null;
        self.merge_ready.store(false, .release);
        defer running.free();
        var start: usize = 0;
        while (self.disks.items[start] != running.old[0]) start += 1;
        const wrote = running.result catch |err| switch (err) {
            // See `mergeRun`, which does it the other way.
            error.KeyOutOfOrder => return self.mergeRun(start, running.old.len),
            else => return err,
        };
        {
            const made = if (wrote) try Disk.open(self.allocator, self.io, self.dir, running.id) else null;
            errdefer if (made) |disk| {
                disk.close(self.allocator, self.io);
                self.removeFiles(running.id);
            };
            if (made) |disk| disk.sum = running.sum;
            // What was removed while the merge ran is removed from what it made.
            const sources = try self.allocator.alloc(merge_mod.Source, running.old.len);
            defer self.allocator.free(sources);
            for (sources, running.old, running.removed) |*source, disk, before| source.* = .{ .segment = &disk.segment, .deleted = before };
            const maps = try merge_mod.remaps(self.allocator, sources);
            defer merge_mod.freeRemaps(self.allocator, maps, maps);
            for (running.old, maps) |disk, map| {
                if (disk.deleted_count == 0) continue;
                for (0..disk.segment.doc_count) |at| {
                    const doc: u32 = @intCast(at);
                    if (!bitHas(disk.deleted, doc)) continue;
                    const to = map.of(doc) orelse continue;
                    bitSet(made.?.deleted, to);
                    made.?.deleted_count += 1;
                }
            }
            try self.replace(start, running.old.len, made, running.removed);
        }
        // Each document written is looked for in every segment, here and there in its table: in
        // time that is all of the tables, and none of what searches read.
        for (self.disks.items) |disk| disk.rest();
        self.looked_up.store(0, .monotonic);
        // What the merge made is the collection's from here on, whatever comes of the next.
        if (!wait and self.options.auto_merge and self.options.power == null) try self.startMerge();
    }

    /// Waits for the merges going on in the background, and those they set off, and takes
    /// them up. Commits first.
    pub fn settle(self: *Collection) !void {
        if (self.read_only) return error.ReadOnly;
        try self.log.commit(self.options.sync);
        while (self.running != null) {
            try self.takeUp(true);
            if (self.options.auto_merge and self.options.background and self.options.power == null) try self.startMerge();
        }
    }

    fn dueForMerge(self: *const Collection) ?struct { start: usize, len: usize } {
        std.debug.assert(self.running == null);
        const disks = self.disks.items;
        for (disks, 0..) |disk, at| {
            if (@as(u64, disk.deleted_count) * 2 > disk.segment.doc_count) return .{ .start = at, .len = 1 };
        }
        // Segments are of a size when they hold more documents than the size below and no
        // more than their own: only neighbours of one size are merged, so that a document
        // is written again only when its segment has grown `factor` times.
        const factor = @max(self.options.merge_factor, 2);
        var below: u64 = 0;
        var bound: u64 = @max(self.options.flush_docs, 1);
        while (true) {
            var start: usize = 0;
            while (start < disks.len) {
                var len: usize = 0;
                var total: u64 = 0;
                // How many fit in one segment, of all that are of this size.
                var fit: usize = 0;
                while (start + len < disks.len) : (len += 1) {
                    const live = disks[start + len].live();
                    if (live <= below or live > bound) break;
                    if (fit == len and total + live <= self.options.max_merged_docs) {
                        total += live;
                        fit += 1;
                    }
                }
                // Fewer than `factor` when no more go in: else these would never be merged.
                if (len >= factor and fit >= 2) return .{ .start = start, .len = fit };
                start += len + 1;
            }
            if (bound >= self.options.max_merged_docs) return null;
            below = bound;
            bound *|= factor;
        }
    }

    /// Makes one segment of all that is in the collection, dropping every removed document.
    pub fn optimize(self: *Collection) !void {
        if (self.read_only) return error.ReadOnly;
        try self.flush();
        try self.takeUp(true);
        var removed = false;
        for (self.disks.items) |disk| removed = removed or disk.deleted_count > 0;
        if (self.disks.items.len > 1 or removed) try self.mergeRun(0, self.disks.items.len);
    }

    /// Merges the segments `start` to `start + len` here and now.
    fn mergeRun(self: *Collection, start: usize, len: usize) !void {
        std.debug.assert(self.running == null);
        const old = self.disks.items[start..][0..len];
        const id = self.next_segment;
        self.next_segment += 1;
        const removed = try self.allocator.alloc(?[]u64, len);
        defer self.allocator.free(removed);
        for (removed, old) |*slot, disk| slot.* = if (disk.deleted_count > 0) disk.deleted else null;
        const made = made: {
            const wrote = writeMerged(self.allocator, self.io, self.dir, self.options.power, self.options.sync, id, old, removed) catch |err| switch (err) {
                // A term with a byte in it that the order of neighbour lists does not allow
                // for: the segment is built from the documents instead.
                error.KeyOutOfOrder => {
                    var feed = Feed{ .disks = old };
                    break :made try self.writeSegment(&feed);
                },
                else => return err,
            };
            break :made if (wrote) try Disk.openNew(self.allocator, self.io, self.dir, id) else null;
        };
        errdefer if (made) |disk| {
            const made_id = disk.id;
            disk.close(self.allocator, self.io);
            self.removeFiles(made_id);
        };
        try self.replace(start, len, made, removed);
    }

    /// Puts `made`, or nothing, in the place of the segments `start` to `start + len`, writes
    /// that down, and clears the old ones away.
    fn replace(self: *Collection, start: usize, len: usize, made: ?*Disk, removed: []const ?[]u64) !void {
        var list: std.ArrayList(*Disk) = .empty;
        errdefer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, self.disks.items[0..start]);
        if (made) |disk| try list.append(self.allocator, disk);
        try list.appendSlice(self.allocator, self.disks.items[start + len ..]);
        // Only refresh if unrefreshed deletes target one of the segments being replaced;
        // otherwise avoid building a throwaway in-memory fresh segment during bulk ingestion.
        const replaced = self.disks.items[start..][0..len];
        const gone = try self.allocator.dupe(*Disk, replaced);
        defer self.allocator.free(gone);
        var needs_refresh = false;
        for (self.pending.items) |item| {
            for (replaced) |disk| {
                if (item.disk == disk) {
                    needs_refresh = true;
                    break;
                }
            }
            if (needs_refresh) break;
        }
        if (needs_refresh) try self.refresh();
        try self.writeManifest(list.items, self.wal_id);

        {
            self.guard.lockUncancelable(self.io);
            defer self.guard.unlock(self.io);
            defer self.publish();
            if (made) |disk| disk.show();
            var first: u32 = 0;
            for (gone, removed) |disk, bits| {
                first += self.remember(.{ .disk = disk.id }, disk.segment.doc_count, bits, if (made) |one| one.id else null, first);
            }
            self.disks.deinit(self.allocator);
            self.disks = list;
        }
        // No search has them any more, and none waits while large files are let go of.
        for (gone) |disk| {
            const id = disk.id;
            disk.close(self.allocator, self.io);
            self.removeFiles(id);
        }
    }

    // ---- The manifest ----

    fn writeManifest(self: *Collection, disks: []const *Disk, wal_id: u64) !void {
        const allocator = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, manifest_magic);
        try out.appendNTimes(allocator, 0, 4);
        try putInt(allocator, &out, u64, wal_id);
        try putInt(allocator, &out, u64, self.next_segment);
        try putText(allocator, &out, self.schema.id);
        try putInt(allocator, &out, u32, @intCast(self.schema.fields.len));
        for (self.schema.fields) |name| try putText(allocator, &out, name);
        try putInt(allocator, &out, u32, @intCast(self.schema.columns.len));
        for (self.schema.columns) |spec| {
            try putText(allocator, &out, spec.name);
            try out.append(allocator, @backingInt(spec.kind));
        }
        try out.append(allocator, self.schema.text.flags());
        try putText(allocator, &out, self.schema.text.separators);
        try putText(allocator, &out, self.schema.text.index_symbols);
        try putInt(allocator, &out, u32, @intCast(disks.len));
        for (disks) |disk| {
            try putInt(allocator, &out, u64, disk.id);
            try putInt(allocator, &out, u32, disk.segment.doc_count);
            try putInt(allocator, &out, u32, disk.deleted_count);
            for (disk.deleted) |word| try putInt(allocator, &out, u64, word);
        }
        var summed = false;
        for (disks) |disk| summed = summed or disk.sum != 0;
        if (self.schema.vectors.len > 0 or summed) {
            try putInt(allocator, &out, u32, @intCast(self.schema.vectors.len));
            for (self.schema.vectors) |spec| {
                try putText(allocator, &out, spec.name);
                try putInt(allocator, &out, u16, spec.dims);
                try out.append(allocator, @backingInt(spec.metric));
                try out.append(allocator, @backingInt(spec.quantization));
                try putInt(allocator, &out, u16, spec.m);
                try putInt(allocator, &out, u16, spec.ef_construction);
            }
        }
        if (summed) for (disks) |disk| try putInt(allocator, &out, u64, disk.sum);
        std.mem.writeInt(u32, out.items[8..12], std.hash.Crc32.hash(out.items[12..]), .little);

        const io = self.io;
        {
            try power.creating(self.options.power, manifest_tmp);
            const file = try self.dir.createFile(io, manifest_tmp, .{});
            defer file.close(io);
            try file.writePositionalAll(io, out.items, 0);
            if (self.options.sync or self.options.power != null) try power.sync(self.options.power, io, file, manifest_tmp);
        }
        if (self.options.power) |tracker| try tracker.renaming(manifest_tmp, manifest_name);
        try self.dir.rename(manifest_tmp, self.dir, manifest_name, io);
        // The new name is in the directory, which is a file to be made safe like any other.
        if (self.options.power) |tracker| try tracker.dirSynced() else if (self.options.sync) syncDir(io, self.dir);
    }

    fn readManifest(self: *Collection, bytes: []const u8) !void {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..8], manifest_magic)) return error.CorruptCollection;
        if (std.hash.Crc32.hash(bytes[12..]) != std.mem.readInt(u32, bytes[8..12], .little)) return error.CorruptCollection;
        const a = self.arena.allocator();
        var pos: usize = 12;
        self.wal_id = try takeInt(bytes, &pos, u64);
        self.next_segment = try takeInt(bytes, &pos, u64);
        const id = try a.dupe(u8, try takeText(bytes, &pos));
        const fields = try a.alloc([]const u8, try takeInt(bytes, &pos, u32));
        for (fields) |*slot| slot.* = try a.dupe(u8, try takeText(bytes, &pos));
        const specs = try a.alloc(columns.Spec, try takeInt(bytes, &pos, u32));
        for (specs) |*slot| {
            const name = try a.dupe(u8, try takeText(bytes, &pos));
            if (pos >= bytes.len) return error.CorruptCollection;
            const kind = std.enums.fromInt(columns.Kind, bytes[pos]) orelse return error.CorruptCollection;
            pos += 1;
            slot.* = .{ .name = name, .kind = kind };
        }
        if (pos >= bytes.len) return error.CorruptCollection;
        const text_flags = bytes[pos];
        pos += 1;
        const separators = try a.dupe(u8, try takeText(bytes, &pos));
        const index_symbols = try a.dupe(u8, try takeText(bytes, &pos));
        self.schema = .{ .id = id, .fields = fields, .columns = specs, .text = analysis.Config.fromFlags(text_flags, separators, index_symbols) orelse return error.CorruptCollection };
        const count = try takeInt(bytes, &pos, u32);
        for (0..count) |_| {
            const disk_id = try takeInt(bytes, &pos, u64);
            const docs = try takeInt(bytes, &pos, u32);
            const deleted_count = try takeInt(bytes, &pos, u32);
            const disk = try Disk.open(self.allocator, self.io, self.dir, disk_id);
            errdefer disk.close(self.allocator, self.io);
            if (disk.segment.doc_count != docs) return error.CorruptCollection;
            for (disk.deleted) |*word| word.* = try takeInt(bytes, &pos, u64);
            var set: u32 = 0;
            for (disk.deleted) |word| set += @popCount(word);
            if (set != deleted_count) return error.CorruptCollection;
            disk.deleted_count = deleted_count;
            try self.disks.append(self.allocator, disk);
        }
        if (pos < bytes.len) {
            const vec_count = try takeInt(bytes, &pos, u32);
            const vec_specs = try a.alloc(vector.Spec, vec_count);
            for (vec_specs) |*slot| {
                const vname = try a.dupe(u8, try takeText(bytes, &pos));
                const dims = try takeInt(bytes, &pos, u16);
                if (pos + 2 > bytes.len) return error.CorruptCollection;
                const metric = std.enums.fromInt(vector.Metric, bytes[pos]) orelse return error.CorruptCollection;
                const quant = std.enums.fromInt(vector.Quantization, bytes[pos + 1]) orelse return error.CorruptCollection;
                pos += 2;
                const m = try takeInt(bytes, &pos, u16);
                const efc = try takeInt(bytes, &pos, u16);
                slot.* = .{ .name = vname, .dims = dims, .metric = metric, .quantization = quant, .m = m, .ef_construction = efc };
            }
            self.schema.vectors = vec_specs;
        }
        // Not in one written before there were any.
        if (pos < bytes.len) {
            for (self.disks.items) |disk| disk.sum = try takeInt(bytes, &pos, u64);
        }
        if (pos != bytes.len) return error.CorruptCollection;
    }

    /// Removes files that are not part of the collection: what a flush or a merge was writing
    /// when the process died, and what it had not yet cleared away.
    fn sweep(self: *Collection) !void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer {
            for (stale.items) |name| self.allocator.free(name);
            stale.deinit(self.allocator);
        }
        var entries = self.dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            const name = entry.name;
            var keep = std.mem.eql(u8, name, manifest_name);
            if (std.mem.startsWith(u8, name, "wal-") and std.mem.endsWith(u8, name, ".log")) {
                const number = std.fmt.parseInt(u64, name[4 .. name.len - 4], 10) catch continue;
                keep = number == self.wal_id;
            } else if (std.mem.endsWith(u8, name, ".zseg") or std.mem.endsWith(u8, name, ".ids")) {
                const dot = std.mem.lastIndexOfScalar(u8, name, '.').?;
                const number = std.fmt.parseInt(u64, name[0..dot], 10) catch continue;
                for (self.disks.items) |disk| keep = keep or disk.id == number;
            } else if (!std.mem.eql(u8, name, manifest_tmp)) continue;
            if (!keep) try stale.append(self.allocator, try self.allocator.dupe(u8, name));
        }
        for (stale.items) |name| power.remove(self.options.power, self.io, self.dir, name);
    }

    // ---- Searching ----

    /// A segment of the fresh documents from `from` up to `to`.
    fn buildFrom(self: *Collection, from: usize, to: usize) ![]u8 {
        var builder = try segment_mod.Builder.init(self.allocator, self.schema.fields, self.schema.text);
        defer builder.deinit();
        try builder.setColumns(self.schema.columns);
        try builder.setVectors(self.schema.vectors);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        // Removed ones too, so that a document's number is its place among the fresh ones.
        for (self.fresh.docs.items[from..to], from..) |json, doc| {
            const read = try document.read(scratch.allocator(), self.schema, json);
            self.misfits.look(doc, read);
            _ = try builder.addFull(json, read.values, read.column_values, read.vector_values);
            _ = scratch.reset(.retain_capacity);
        }
        return builder.finish();
    }

    /// Shows searches every change made so far: until this is called `find` answers as the
    /// collection was when it was last called, with each document either as it was or as it
    /// is now, never gone in between. For the thread that writes. It builds segments of the
    /// fresh documents that are not up to date, one of nearly all of them and one of the few
    /// that have come since, and holds searches up only while it puts them in place.
    pub fn refresh(self: *Collection) !void {
        if (!self.dirty) return;
        const allocator = self.allocator;
        const fresh = &self.fresh;
        const count = fresh.docs.items.len;
        const covered = fresh.parts_docs;
        const delta = count - covered;

        const long_tail = delta > self.options.fresh_tail or blk: {
            var bytes: usize = 0;
            break :blk for (fresh.docs.items[covered..]) |json| {
                bytes += json.len;
                if (bytes > self.options.fresh_tail_bytes) break true;
            } else false;
        };
        const Mode = enum { none, coalesce, append_part, build_tail };
        const mode: Mode = if (count == 0)
            .none
        else if (fresh.parts.items.len == 0 or (long_tail and fresh.parts.items.len >= 8))
            .coalesce
        else if (delta == 0 or delta == fresh.tail_docs)
            .none
        else if (long_tail)
            .append_part
        else
            .build_tail;

        const from: usize = switch (mode) {
            .none => count,
            .coalesce => 0,
            .append_part, .build_tail => covered,
        };
        var bytes: []u8 = &.{};
        var made: ?Segment = null;
        if (mode != .none and count > from) {
            bytes = try self.buildFrom(from, count);
            errdefer allocator.free(bytes);
            made = try Segment.init(allocator, bytes);
        }
        errdefer if (made) |*s| s.deinit(allocator);

        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        // Not before the guard is held: searches point into the list, and it may move.
        if (mode == .coalesce or mode == .append_part) {
            try fresh.parts.ensureUnusedCapacity(allocator, 1);
        }
        defer self.publish();
        switch (mode) {
            .none => {
                if (count == 0) fresh.dropParts(allocator);
            },
            .coalesce => {
                fresh.dropParts(allocator);
                if (made) |seg| {
                    fresh.parts.appendAssumeCapacity(.{ .segment = seg, .bytes = bytes, .first = 0, .docs = count });
                    fresh.parts_docs = count;
                }
            },
            .append_part => {
                fresh.dropTail(allocator);
                if (made) |seg| {
                    fresh.parts.appendAssumeCapacity(.{ .segment = seg, .bytes = bytes, .first = covered, .docs = delta });
                    fresh.parts_docs = count;
                }
            },
            .build_tail => {
                fresh.dropTail(allocator);
                if (made) |seg| {
                    fresh.tail = seg;
                    fresh.tail_bytes = bytes;
                    fresh.tail_docs = delta;
                }
            },
        }
        fresh.seen.clearRetainingCapacity();
        fresh.seen.appendSliceAssumeCapacity(fresh.deleted.items);
        fresh.seen_deleted_count = fresh.deleted_count;
        if (fresh.deleted_count == 0) {
            for (fresh.parts.items) |*part| part.seen_deleted = 0;
            fresh.seen_tail = 0;
        } else {
            for (fresh.parts.items) |*part| {
                part.seen_deleted = fresh.removedIn(part.first, part.first + part.docs);
            }
            fresh.seen_tail = fresh.removedIn(fresh.parts_docs, count);
        }
        self.showRemoved();
        self.dirty = false;
    }

    /// Searches the collection as it is now, with every change made so far. `options` are
    /// those of a search of one segment; `deleted` and the stage of `search` are not used.
    /// For the thread that writes: other threads call `find`.
    pub fn search(self: *Collection, arena: Allocator, text: []const u8, options: query.Options) !Result {
        try self.refresh();
        return self.find(arena, text, options);
    }

    /// Explains how the live document with `id` matches `text` across segments (or null if
    /// missing or unmatched). Uses corpus-wide DF/N when BM25 is enabled.
    pub fn explain(self: *Collection, arena: Allocator, text: []const u8, id: []const u8, options: segment_mod.SearchOptions) !?segment_mod.DocExplain {
        if (!options.parse_syntax or !options.parse_phrases) return self.explainOne(arena, text, id, options);
        // Of the ways a query with OR can match, the one the document is ranked by.
        var best: ?segment_mod.DocExplain = null;
        for (try segment_mod.splitOrClauses(arena, text)) |clause| {
            const one = try self.explainOne(arena, clause, id, options) orelse continue;
            if (best == null or one.score_key < best.?.score_key) best = one;
        }
        return best;
    }

    fn explainOne(self: *Collection, arena: Allocator, text: []const u8, id: []const u8, options: segment_mod.SearchOptions) !?segment_mod.DocExplain {
        self.lockRead();
        defer self.guard.unlockShared(self.io);
        const views = try self.collectViews(arena);
        var opts = options;
        if (views.items.len > 1 and opts.bm25 and opts.corpus_docs == 0) {
            opts = try acrossSegments(arena, views.items, text, opts);
        }
        // Check newest views first so replaced documents resolve to their latest live version.
        var vi = views.items.len;
        while (vi > 0) {
            vi -= 1;
            const view = views.items[vi];
            const doc = (try self.docIn(arena, view, id)) orelse continue;
            if (view.deleted.has(doc)) continue;
            return view.segment.explain(arena, text, doc, opts);
        }
        return null;
    }

    /// Deletes every live document matching `expr` in a single batch and returns the count removed.
    pub fn deleteByFilter(self: *Collection, arena: Allocator, expr: filter_mod.Expr) !usize {
        try self.refresh();
        const res = try self.find(arena, "", .{
            .filter = expr,
            .limit = std.math.maxInt(usize),
            .count = true,
        });
        if (res.hits.len == 0) return 0;
        var removed: usize = 0;
        for (res.hits) |hit| {
            const id = (try document.idOf(arena, self.schema, hit.document)) orelse continue;
            if (try self.delete(id)) removed += 1;
        }
        try self.commit();
        return removed;
    }

    /// Searches the collection as `refresh` last showed it. Any number of threads may call
    /// this at once, and while another writes. What is returned is in `arena`.
    /// The number in `view`'s segment of the document with this id, when it has one.
    /// Respects the published `seen` snapshot even when a fresh document has been replaced
    /// or deleted in memory before `refresh` publishes the change.
    fn docIn(self: *Collection, arena: Allocator, view: View, id: []const u8) !?u32 {
        for (self.disks.items) |disk| {
            if (view.segment == &disk.segment) return disk.find(arena, self.schema, id);
        }
        const first: u32 = view.deleted.offset;
        const count: u32 = view.segment.doc_count;
        if (self.fresh.by_id.get(id)) |doc| {
            if (doc >= first and doc - first < count) return doc - first;
        }
        // Fallback when `fresh` has unpublished removals/replacements: scan only bits
        // set in `fresh.deleted` that are still visible in `fresh.seen`.
        if (self.fresh.deleted_count > self.fresh.seen_deleted_count) {
            const hash = idHash(id);
            const end: u32 = first + count;
            var word_idx: usize = first / 64;
            const last_word: usize = (end + 63) / 64;
            const del_words = self.fresh.deleted.items;
            const seen_words = self.fresh.seen.items;
            while (word_idx < last_word and word_idx < del_words.len) : (word_idx += 1) {
                const seen_word: u64 = if (word_idx < seen_words.len) seen_words[word_idx] else 0;
                var diff = del_words[word_idx] & ~seen_word;
                while (diff != 0) {
                    const bit: u32 = @ctz(diff);
                    diff &= diff - 1;
                    const abs_doc: u32 = @intCast(word_idx * 64 + bit);
                    if (abs_doc < first or abs_doc >= end) continue;
                    if (self.fresh.id_hashes.items[abs_doc] != hash) continue;
                    const have = try document.idOf(arena, self.schema, self.fresh.docs.items[abs_doc]) orelse continue;
                    if (std.mem.eql(u8, have, id)) return abs_doc - first;
                }
            }
        }
        return null;
    }

    /// The filter with every comparison of the document's id, where no column has its name,
    /// replaced by the documents of those ids. Only `=`, `!=` and `IN` are said of an id.
    fn placeIds(self: *Collection, arena: Allocator, views: []const View, expr: filter_mod.Expr) !filter_mod.Expr {
        const id_name = self.schema.id;
        for (self.schema.columns) |spec| {
            if (std.mem.eql(u8, spec.name, id_name)) return expr;
        }
        for (expr.nodes) |node| {
            const named = switch (node) {
                .compare => |it| (it.op == .eq or it.op == .ne) and std.mem.eql(u8, it.column, id_name),
                .in => |it| std.mem.eql(u8, it.column, id_name),
                else => false,
            };
            if (named) break;
        } else return expr;

        var nodes: std.ArrayList(filter_mod.Node) = .empty;
        try nodes.appendSlice(arena, expr.nodes);
        for (expr.nodes, 0..) |node, at| {
            var single: [1]filter_mod.Literal = undefined;
            var opposite = false;
            const wanted: []const filter_mod.Literal = switch (node) {
                .compare => |it| one: {
                    if ((it.op != .eq and it.op != .ne) or !std.mem.eql(u8, it.column, id_name)) continue;
                    single[0] = it.value;
                    opposite = it.op == .ne;
                    break :one &single;
                },
                .in => |it| if (std.mem.eql(u8, it.column, id_name)) it.values else continue,
                else => continue,
            };
            const placed = try arena.alloc(filter_mod.Placed, views.len);
            for (views, placed) |view, *slot| {
                var docs: std.ArrayList(u32) = .empty;
                for (wanted) |id| {
                    if (try self.docIn(arena, view, id.text)) |doc| try docs.append(arena, doc);
                }
                std.sort.pdq(u32, docs.items, {}, std.sort.asc(u32));
                var kept: usize = 0;
                for (docs.items) |doc| {
                    if (kept > 0 and docs.items[kept - 1] == doc) continue;
                    docs.items[kept] = doc;
                    kept += 1;
                }
                slot.* = .{ .index = view.segment, .docs = docs.items[0..kept] };
            }
            if (opposite) {
                nodes.items[at] = .{ .not = @intCast(nodes.items.len) };
                try nodes.append(arena, .{ .placed = placed });
            } else nodes.items[at] = .{ .placed = placed };
        }
        return .{ .nodes = nodes.items, .root = expr.root };
    }

    pub fn find(self: *Collection, arena: Allocator, raw_text: []const u8, raw_options: query.Options) !Result {
        if (raw_text.len > max_query_bytes) return error.TooComplex;
        var text = raw_text;
        var options = raw_options;
        options.sort = try query.placed(arena, options.sort);
        if (options.search.parse_syntax and options.search.parse_phrases and options.alternatives.len == 0) {
            if (std.mem.indexOf(u8, text, " OR ") != null or std.mem.indexOf(u8, text, "\tOR ") != null) {
                const clauses = try segment_mod.splitOrClauses(arena, text);
                if (clauses.len > 1) {
                    text = clauses[0];
                    options.alternatives = clauses[1..];
                }
            }
        }
        self.lockRead();
        defer self.guard.unlockShared(self.io);
        var views = try self.collectViews(arena);
        var total_docs: u64 = 0;
        for (views.items) |view| total_docs += view.segment.doc_count - view.deleted.count;
        if (options.filter) |expr| options.filter = try self.placeIds(arena, views.items, expr);
        try self.narrow(arena, &views, options.only, options.without);
        if (views.items.len == 0) return self.findNothing(arena, text, options, total_docs);
        var result = try findIn(arena, views.items, text, options);
        result.total_docs = total_docs;
        return result;
    }

    /// The answer when there is no document to look at: the same mistakes are told of as when
    /// there are some.
    fn findNothing(self: *Collection, arena: Allocator, text: []const u8, options: query.Options, total_docs: u64) !Result {
        const empty = Result{ .hits = &.{}, .found = 0, .found_exact = true, .total_docs = total_docs };
        if (options.filter == null and options.sort.len == 0 and options.facets.len == 0 and !query.hasGroup(options) and options.search.fields.len == 0) return empty;
        var builder = try segment_mod.Builder.init(self.allocator, self.schema.fields, self.schema.text);
        defer builder.deinit();
        try builder.setColumns(self.schema.columns);
        const bytes = try builder.finish();
        defer self.allocator.free(bytes);
        var none = try Segment.init(self.allocator, bytes);
        defer none.deinit(self.allocator);
        var asked = options;
        // Those by id are of places in segments there are none of.
        if (options.filter) |expr| {
            const nodes = try arena.dupe(filter_mod.Node, expr.nodes);
            const placed = try arena.alloc(filter_mod.Placed, 1);
            placed[0] = .{ .index = &none, .docs = &.{} };
            for (nodes) |*node| if (node.* == .placed) {
                node.* = .{ .placed = placed };
            };
            asked.filter = .{ .nodes = nodes, .root = expr.root };
        }
        asked.deadline = null;
        asked.deleted = null;
        const facets = (try query.run(arena, &none, text, asked)).facets;
        // Names in them are those that were asked for, but values would be of `none`.
        for (facets) |facet| std.debug.assert(facet.values.len == 0);
        var out = empty;
        out.facets = facets;
        return out;
    }

    fn findIn(arena: Allocator, views: []const View, text: []const u8, options: query.Options) !Result {
        const page_end = options.offset +| options.limit;
        var partial = false;
        var timed = options;
        var stop: segment_mod.Stop = undefined;
        if (options.deadline) |deadline| {
            stop = .{ .context = deadline.context, .expired = deadline.expired };
            timed.search.stop = &stop;
        }
        // Single-segment fast path: bypass `staged()` + `gather()` completely.
        // `query.run` already handles stages, offsets, limits, sorting, grouping, and facets in one pass.
        if (views.len == 1) {
            const view = views[0];
            timed.deleted = view.deleted;
            const qr = try query.run(arena, view.segment, text, timed);
            if (timed.search.stop != null and stop.hit) partial = true;
            var doc_cache = Segment.DocCache{};
            const hits = try arena.alloc(Hit, qr.docs.len);
            for (hits, qr.docs, qr.scores) |*hit, doc, score| {
                hit.* = .{ .document = try view.segment.documentOwned(arena, doc, &doc_cache), .score = score };
            }
            return .{
                .hits = hits,
                .groups = qr.groups,
                .found = qr.found,
                .found_exact = qr.found_exact and !partial,
                .found_groups = qr.found_groups,
                .facets = qr.facets,
                .partial = partial,
            };
        }
        const results = try staged(arena, views, text, timed, page_end, &partial);
        var result = try gather(arena, views, results, timed, page_end);
        // A step that was cut short has not seen every match.
        if (timed.search.stop != null and stop.hit) partial = true;
        result.partial = partial;
        if (partial) result.found_exact = false;
        return result;
    }

    pub const VectorHit = struct {
        document: []const u8,
        distance: f32,
    };

    pub const VectorSearchOptions = struct {
        filter: ?filter_mod.Expr = null,
        k: usize = 10,
        offset: usize = 0,
        ef: usize = 64,
        max_distance: ?f32 = null,
        /// As those of `query.Options`.
        only: ?[]const []const u8 = null,
        without: []const []const u8 = &.{},
        /// Nothing farther than this many is found, whatever page is asked for.
        most: usize = std.math.maxInt(usize),
        /// Of what is found, which is the nearest and not all that there are.
        facets: []const query.FacetRequest = &.{},
        group_by_fields: []const []const u8 = &.{},
        group_limit: usize = 1,
        group_missing_values: bool = false,
        deadline: ?query.Deadline = null,
    };

    pub const VectorResult = struct {
        hits: []const VectorHit,
        found: usize,
        found_exact: bool = true,
        partial: bool = false,
        /// As those of `Result`.
        groups: []const query.Group = &.{},
        found_groups: usize = 0,
        facets: []const query.Facet = &.{},
    };

    /// A document that a search by vector found, with others or without.
    const Pooled = struct { view: u32, doc: u32 };

    /// The facets of just these documents.
    fn facetsOf(arena: Allocator, views: []const View, pool: []const Pooled, requests: []const query.FacetRequest) ![]const query.Facet {
        if (requests.len == 0) return &.{};
        const only = try arena.alloc(View, views.len);
        for (views, only) |view, *slot| {
            const bits = try arena.alloc(u64, (@as(usize, view.segment.doc_count) + 63) / 64);
            @memset(bits, std.math.maxInt(u64));
            slot.* = .{ .segment = view.segment, .deleted = .{ .bits = bits, .count = view.segment.doc_count } };
        }
        for (pool) |one| {
            const deleted = &only[one.view].deleted;
            const bits: []u64 = @constCast(deleted.bits);
            bits[one.doc / 64] &= ~(@as(u64, 1) << @intCast(one.doc % 64));
            deleted.count -= 1;
        }
        return (try findIn(arena, only, "", .{ .facets = requests, .count = true, .limit = 0 })).facets;
    }

    const Paged = struct { places: []const usize, groups: []const query.Group = &.{}, found_groups: usize = 0 };

    /// Which of the documents, best first, are on the page: with groups, a page of those.
    fn pageOf(arena: Allocator, views: []const View, pool: []const Pooled, fields: []const []const u8, group_limit: usize, missing_together: bool, offset: usize, limit: usize) !Paged {
        const Members = struct { places: std.ArrayList(usize) = .empty, total: usize = 0 };
        var places: std.ArrayList(usize) = .empty;
        if (fields.len == 0) {
            for (@min(offset, pool.len)..@min(offset +| limit, pool.len)) |place| try places.append(arena, place);
            return .{ .places = places.items };
        }
        const cols = try arena.alloc(*const columns.Column, views.len * fields.len);
        for (views, 0..) |view, at| {
            for (fields, 0..) |name, field| {
                const col = view.segment.column(name) orelse return error.UnknownColumn;
                if (col.kind == .geo) return error.WrongType;
                cols[at * fields.len + field] = col;
            }
        }
        var groups: std.ArrayList(Members) = .empty;
        var by_value: std.StringHashMapUnmanaged(usize) = .empty;
        var bufs: [2]std.ArrayList(u8) = @splat(.empty);
        for (pool, 0..) |one, place| {
            const key = try groupKeyOf(arena, &bufs, cols[one.view * fields.len ..][0..fields.len], one.doc);
            const alone = key.len == 0 and !missing_together;
            const entry = if (alone) null else try by_value.getOrPut(arena, key);
            const at = if (entry) |have| if (have.found_existing) have.value_ptr.* else null else null;
            if (at == null) {
                if (entry) |new| {
                    new.key_ptr.* = try arena.dupe(u8, key);
                    new.value_ptr.* = groups.items.len;
                }
                try groups.append(arena, .{});
            }
            const members = &groups.items[at orelse groups.items.len - 1];
            members.total += 1;
            if (members.places.items.len < group_limit) try members.places.append(arena, place);
        }
        const first = @min(offset, groups.items.len);
        const shown = groups.items[first..@min(offset +| limit, groups.items.len)];
        const out = try arena.alloc(query.Group, shown.len);
        for (shown, out) |members, *slot| {
            slot.* = .{ .first = places.items.len, .len = members.places.items.len, .total = members.total };
            try places.appendSlice(arena, members.places.items);
        }
        return .{ .places = places.items, .groups = out, .found_groups = groups.items.len };
    }

    /// Whether there is such a field of vectors, and this is one for it.
    fn checkVector(self: *const Collection, field: []const u8, values: []const f32) !void {
        for (self.schema.vectors) |spec| {
            if (!std.mem.eql(u8, spec.name, field)) continue;
            return if (spec.dims != values.len) error.DimensionMismatch;
        }
        return error.UnknownColumn;
    }

    fn collectViews(self: *Collection, arena: Allocator) !std.ArrayList(View) {
        var views: std.ArrayList(View) = .empty;
        var total_docs: u64 = 0;
        for (self.disks.items) |disk| {
            const seen_live = disk.segment.doc_count - disk.seen_count;
            total_docs += seen_live;
            if (seen_live == 0) continue;
            try views.append(arena, .{ .segment = &disk.segment, .deleted = .{ .bits = disk.seen, .count = disk.seen_count } });
        }
        const fresh = &self.fresh;
        for (fresh.parts.items) |*part| {
            if (part.docs > part.seen_deleted) {
                total_docs += part.docs - part.seen_deleted;
                try views.append(arena, .{ .segment = &part.segment, .deleted = .{ .bits = fresh.seen.items, .count = part.seen_deleted, .offset = @intCast(part.first) } });
            }
        }
        if (fresh.tail) |*tail| {
            if (fresh.tail_docs > fresh.seen_tail) {
                total_docs += fresh.tail_docs - fresh.seen_tail;
                try views.append(arena, .{ .segment = tail, .deleted = .{ .bits = fresh.seen.items, .count = fresh.seen_tail, .offset = @intCast(fresh.parts_docs) } });
            }
        }
        return views;
    }

    const RawVectorHit = struct {
        view: u32,
        doc: u32,
        distance: f32,

        fn lt(_: void, a: @This(), b: @This()) bool {
            if (a.distance != b.distance) return a.distance < b.distance;
            return if (a.view != b.view) a.view < b.view else a.doc < b.doc;
        }
    };

    /// How many to look for when a page ends at `end`. A search for more finds others, not
    /// only more, so pages that are read one after another are cut from the same list.
    fn depthFor(end: usize) usize {
        if (end <= 64) return 64;
        return std.math.ceilPowerOfTwo(usize, end) catch end;
    }

    /// Leaves in the views only the documents with these ids, and none of those.
    fn narrow(self: *Collection, arena: Allocator, views: *std.ArrayList(View), only: ?[]const []const u8, without: []const []const u8) !void {
        if (only) |ids| {
            var kept: std.ArrayList(View) = .empty;
            for (views.items) |view| {
                const bits = try arena.alloc(u64, (view.deleted.offset + view.segment.doc_count + 63) / 64);
                @memset(bits, std.math.maxInt(u64));
                var narrowed = View{ .segment = view.segment, .deleted = .{ .bits = bits, .count = view.segment.doc_count, .offset = view.deleted.offset } };
                for (ids) |id| {
                    const doc = try self.docIn(arena, view, id) orelse continue;
                    const at = doc + view.deleted.offset;
                    if (view.deleted.has(doc) or bits[at / 64] >> @intCast(at % 64) & 1 == 0) continue;
                    bits[at / 64] &= ~(@as(u64, 1) << @intCast(at % 64));
                    narrowed.deleted.count -= 1;
                }
                if (narrowed.deleted.count < view.segment.doc_count) try kept.append(arena, narrowed);
            }
            views.* = kept;
        }
        if (without.len > 0) {
            for (views.items) |*view| {
                var bits: ?[]u64 = null;
                for (without) |id| {
                    const doc = try self.docIn(arena, view.*, id) orelse continue;
                    if (view.deleted.has(doc)) continue;
                    const at = doc + view.deleted.offset;
                    if (bits == null) {
                        bits = try arena.alloc(u64, @max(view.deleted.bits.len, (view.deleted.offset + view.segment.doc_count + 63) / 64));
                        @memset(bits.?, 0);
                        @memcpy(bits.?[0..view.deleted.bits.len], view.deleted.bits);
                        view.deleted.bits = bits.?;
                    }
                    bits.?[at / 64] |= @as(u64, 1) << @intCast(at % 64);
                    view.deleted.count += 1;
                }
            }
        }
    }

    fn vectorFindRaw(
        arena: Allocator,
        views: []const View,
        field: []const u8,
        query_vec: []const f32,
        filter: ?filter_mod.Expr,
        want: usize,
        ef: usize,
        max_distance: ?f32,
        stop: ?*vector.Stop,
    ) ![]RawVectorHit {
        var all: std.ArrayList(RawVectorHit) = .empty;
        const Gate = struct {
            deleted: query.Deleted,
            compiled: ?filter_mod.Filter,
            docs: u32,

            /// All of a filter at once costs less than asking it about each document.
            fn whole(context: *const anyopaque, a: Allocator) Allocator.Error!?[]const u64 {
                const g: *const @This() = @ptrCast(@alignCast(context));
                const f = if (g.compiled) |*f| f else return null;
                const allow = f.allow();
                const bits: []u64 = if (try f.bits(a, g.docs, null)) |made| made.bits else if (allow.required_exact) bits: {
                    const made = try segment_mod.exactBits(a, g.docs, allow, null);
                    break :bits @constCast(made.bits);
                } else return null;
                if (g.deleted.count > 0) for (0..g.docs) |doc| {
                    if (g.deleted.has(@intCast(doc))) bits[doc / 64] &= ~(@as(u64, 1) << @intCast(doc % 64));
                };
                return bits;
            }

            fn passes(context: *const anyopaque, doc: u32) bool {
                const g: *const @This() = @ptrCast(@alignCast(context));
                if (g.deleted.has(doc)) return false;
                if (g.compiled) |*f| return f.passes(doc);
                return true;
            }
        };

        var found_field = false;
        for (views, 0..) |view, v_idx| {
            if (stop) |s| if (s.hit) break;
            const vidx = view.segment.vectorField(field) orelse continue;
            found_field = true;
            const compiled: ?filter_mod.Filter = if (filter) |expr|
                try filter_mod.Filter.init(arena, expr, view.segment)
            else
                null;
            const gate = Gate{ .deleted = view.deleted, .compiled = compiled, .docs = view.segment.doc_count };
            const need_gate = view.deleted.count > 0 or compiled != null;
            const hits = try vidx.search(arena, query_vec, want, .{
                .ef = ef,
                .allow = if (need_gate) .{ .context = &gate, .passes = Gate.passes, .whole = Gate.whole } else null,
                .max_distance = max_distance,
                .stop = stop,
            });
            try all.ensureUnusedCapacity(arena, hits.len);
            for (hits) |h| {
                all.appendAssumeCapacity(.{ .view = @intCast(v_idx), .doc = h.doc, .distance = h.distance });
            }
        }
        if (!found_field) return error.UnknownColumn;
        if (views.len > 1) {
            std.sort.pdq(RawVectorHit, all.items, {}, RawVectorHit.lt);
        }
        return all.items;
    }

    /// Searches a dense vector field across every live segment (disk + fresh), applying
    /// deleted bitmaps and optional column filters (`filter.Expr`).
    pub fn vectorFind(self: *Collection, arena: Allocator, field: []const u8, query_vec: []const f32, options: VectorSearchOptions) !VectorResult {
        self.lockRead();
        defer self.guard.unlockShared(self.io);

        try self.checkVector(field, query_vec);
        var views = try self.collectViews(arena);
        try self.narrow(arena, &views, options.only, options.without);
        if (views.items.len == 0 or options.k == 0) {
            const nothing = try self.findNothing(arena, "", .{ .filter = options.filter, .facets = options.facets, .group_by_fields = options.group_by_fields }, 0);
            return .{ .hits = &.{}, .found = 0, .facets = nothing.facets };
        }

        var vstop: vector.Stop = undefined;
        const stop_ptr: ?*vector.Stop = if (options.deadline) |d| blk: {
            vstop = .{ .context = d.context, .expired = d.expired };
            break :blk &vstop;
        } else null;

        const page_end = options.offset +| options.k;
        const want = if (options.most == std.math.maxInt(usize)) page_end else @max(page_end, options.most);
        const filter: ?filter_mod.Expr = if (options.filter) |expr| try self.placeIds(arena, views.items, expr) else null;
        // Of groups a page has more documents than it shows.
        const depth = depthFor(if (options.group_by_fields.len > 0) want *| 4 else want);
        const near = try vectorFindRaw(arena, views.items, field, query_vec, filter, depth, options.ef, options.max_distance, stop_ptr);
        const raw = near[0..@min(near.len, options.most)];
        const partial = if (stop_ptr) |s| s.hit else false;
        const pool = try arena.alloc(Pooled, raw.len);
        for (pool, raw) |*slot, one| slot.* = .{ .view = one.view, .doc = one.doc };
        const paged = try pageOf(arena, views.items, pool, options.group_by_fields, options.group_limit, options.group_missing_values, options.offset, options.k);

        // Decompress only the final returned page, with per-segment LZ4 block caching.
        const caches = try arena.alloc(Segment.DocCache, views.items.len);
        @memset(caches, .{});
        const out = try arena.alloc(VectorHit, paged.places.len);
        for (out, paged.places) |*slot, place| {
            const h = raw[place];
            const doc_bytes = try views.items[h.view].segment.documentOwned(arena, h.doc, &caches[h.view]);
            slot.* = .{ .document = doc_bytes, .distance = h.distance };
        }
        return .{
            .hits = out,
            .found = raw.len,
            .found_exact = !partial and raw.len < depth,
            .partial = partial,
            .groups = paged.groups,
            .found_groups = paged.found_groups,
            .facets = try facetsOf(arena, views.items, pool, options.facets),
        };
    }

    pub const HybridOptions = struct {
        query: query.Options = .{},
        ef: usize = 64,
        max_distance: ?f32 = null,
        /// Candidate pool fetched from each leg before Reciprocal Rank Fusion.
        candidates: usize = 64,
        fusion: vector.FusionOptions = .{},
    };

    pub const HybridResult = struct {
        hits: []const vector.FusedEntry,
        found: usize,
        found_exact: bool = true,
        partial: bool = false,
        /// As those of `Result`.
        groups: []const query.Group = &.{},
        found_groups: usize = 0,
        /// Of what the two searches found, each up to `candidates`.
        facets: []const query.Facet = &.{},
    };

    /// Hybrid search: combines lexical search and filtered kNN via Reciprocal Rank Fusion.
    /// Fuses directly on `(view_idx, doc_id)` before decompressing stored JSON documents,
    /// so only the final `limit` winners are LZ4-decompressed.
    pub fn hybridFind(self: *Collection, arena: Allocator, text: []const u8, field: []const u8, query_vec: []const f32, options: HybridOptions) !HybridResult {
        self.lockRead();
        defer self.guard.unlockShared(self.io);

        try self.checkVector(field, query_vec);
        var views = try self.collectViews(arena);
        try self.narrow(arena, &views, options.query.only, options.query.without);
        if (views.items.len == 0) return .{ .hits = &.{}, .found = 0, .facets = (try self.findNothing(arena, text, options.query, 0)).facets };
        var single_group: [1][]const u8 = undefined;
        const group_fields = query.groupFields(options.query, &single_group);

        const page_end = options.query.offset +| options.query.limit;
        var vstop: vector.Stop = undefined;
        const vstop_ptr: ?*vector.Stop = if (options.query.deadline) |d| blk: {
            vstop = .{ .context = d.context, .expired = d.expired };
            break :blk &vstop;
        } else null;
        const filter: ?filter_mod.Expr = if (options.query.filter) |expr| try self.placeIds(arena, views.items, expr) else null;
        var has_words = false;
        if (text.len > 0) {
            var tbuf: [analysis.max_token_len]u8 = undefined;
            var tok = analysis.Tokenizer.init(text, self.schema.text);
            has_words = tok.next(&tbuf) != null;
        }

        // As many of each search as are asked for, and while the page is not among them, twice
        // as many. What was there already keeps its place, though a longer list would give it
        // another: pages read one after another are cut from the same list.
        var entries: std.ArrayList(RawFused) = .empty;
        var placed: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var pool = @max(options.candidates, 1);
        var partial = false;
        var exact = false;
        var both: []Pooled = &.{};
        var paged: Paged = undefined;
        while (true) : (pool *|= 2) {
            const more = try fuse(arena, views.items, if (has_words) text else "", field, query_vec, filter, pool, options, vstop_ptr);
            for (more.entries) |one| {
                const known = try placed.getOrPut(arena, (@as(u64, one.view) << 32) | one.doc);
                if (!known.found_existing) try entries.append(arena, one);
            }
            partial = partial or more.partial;
            exact = !partial and more.exact;
            both = try arena.alloc(Pooled, entries.items.len);
            for (both, entries.items) |*slot, one| slot.* = .{ .view = one.view, .doc = one.doc };
            paged = try pageOf(arena, views.items, both, group_fields, options.query.group_limit, options.query.group_missing_values, options.query.offset, options.query.limit);
            const reached = if (group_fields.len > 0) paged.found_groups else entries.items.len;
            if (exact or partial or reached >= page_end) break;
        }

        // Only now LZ4-decompress the final `limit` winning documents!
        const caches = try arena.alloc(Segment.DocCache, views.items.len);
        @memset(caches, .{});
        const out = try arena.alloc(vector.FusedEntry, paged.places.len);
        for (out, paged.places) |*slot, place| {
            const w = entries.items[place];
            const doc_bytes = try views.items[w.view].segment.documentOwned(arena, w.doc, &caches[w.view]);
            const id = (try document.idOf(arena, self.schema, doc_bytes)) orelse "";
            slot.* = .{
                .id = id,
                .document = doc_bytes,
                .score = w.score,
                .vector_distance = w.vector_distance,
                .lexical_rank = w.lexical_rank,
                .vector_rank = w.vector_rank,
            };
        }
        return .{
            .hits = out,
            .found = entries.items.len,
            .found_exact = exact,
            .partial = partial,
            .groups = paged.groups,
            .found_groups = paged.found_groups,
            .facets = try facetsOf(arena, views.items, both, options.query.facets),
        };
    }

    const RawFused = struct {
        view: u32,
        doc: u32,
        score: f32,
        vector_distance: ?f32 = null,
        lexical_rank: ?usize = null,
        vector_rank: ?usize = null,
    };

    const Fused = struct {
        entries: []const RawFused,
        /// Whether both searches found less than was asked for, and so all there is.
        exact: bool,
        partial: bool,
    };

    /// The `pool` best of a search by vector and as many of one by words, as one list.
    fn fuse(arena: Allocator, views: []const View, text: []const u8, field: []const u8, query_vec: []const f32, filter: ?filter_mod.Expr, pool: usize, options: HybridOptions, vstop_ptr: ?*vector.Stop) !Fused {
        var partial = false;
        // 1. Vector leg (raw `(view, doc, distance)`, zero LZ4 decompression).
        const vec_raw = try vectorFindRaw(arena, views, field, query_vec, filter, pool, options.ef, options.max_distance, vstop_ptr);
        if (vstop_ptr) |s| if (s.hit) {
            partial = true;
        };
        const vec_slice = vec_raw[0..@min(pool, vec_raw.len)];

        // 2. Lexical leg (raw `(view, doc)`, zero LZ4 decompression).
        const LexDoc = struct { view: u32, doc: u32 };
        var lex_docs: std.ArrayList(LexDoc) = .empty;
        if (text.len > 0) {
            var lex_opts = options.query;
            lex_opts.filter = filter;
            lex_opts.offset = 0;
            lex_opts.limit = pool;
            lex_opts.count = false;
            lex_opts.facets = &.{};
            lex_opts.group_by = null;
            lex_opts.group_by_fields = &.{};
            var stop: segment_mod.Stop = undefined;
            if (options.query.deadline) |deadline| {
                stop = .{ .context = deadline.context, .expired = deadline.expired };
                lex_opts.search.stop = &stop;
            }
            if (views.len == 1) {
                lex_opts.deleted = views[0].deleted;
                const qr = try query.run(arena, views[0].segment, text, lex_opts);
                if (lex_opts.search.stop != null and stop.hit) partial = true;
                try lex_docs.ensureTotalCapacity(arena, qr.docs.len);
                for (qr.docs) |doc| lex_docs.appendAssumeCapacity(.{ .view = 0, .doc = doc });
            } else {
                var lex_partial = false;
                const results = try staged(arena, views, text, lex_opts, pool, &lex_partial);
                if (lex_partial or (lex_opts.search.stop != null and stop.hit)) partial = true;
                const cands = try gatherCandidates(arena, views, results, lex_opts);
                const take = @min(pool, cands.len);
                try lex_docs.ensureTotalCapacity(arena, take);
                for (cands[0..take]) |c| lex_docs.appendAssumeCapacity(.{ .view = c.view, .doc = c.doc });
            }
        }

        // 3. Score fusion (RRF, linear_minmax, or DBSF) keyed by unique live `(view, doc)` u64 pair.
        const alpha = std.math.clamp(options.fusion.alpha, 0.0, 1.0);
        const lex_w = 1.0 - alpha;
        const vec_w = alpha;
        const rrf_k = @max(1.0, options.fusion.rrf_k);

        var lex_norm: []f32 = &.{};
        var vec_norm: []f32 = &.{};
        if (options.fusion.method != .rrf) {
            const lex_raw = try arena.alloc(f32, lex_docs.items.len);
            for (lex_raw, 0..) |*slot, rank| {
                slot.* = 1.0 / @as(f32, @floatFromInt(rank + 1));
            }
            lex_norm = try vector.normalizeScores(arena, lex_raw, options.fusion.method);

            const vec_scores = try arena.alloc(f32, vec_slice.len);
            for (vec_slice, vec_scores) |d, *slot| slot.* = -d.distance;
            vec_norm = try vector.normalizeScores(arena, vec_scores, options.fusion.method);
        }

        const est_cap = lex_docs.items.len + vec_slice.len;
        var by_key: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        var entries: std.ArrayList(RawFused) = .empty;
        try by_key.ensureTotalCapacity(arena, @intCast(est_cap));
        try entries.ensureTotalCapacity(arena, est_cap);

        for (lex_docs.items, 0..) |d, rank| {
            const key: u64 = (@as(u64, d.view) << 32) | d.doc;
            const contrib = if (options.fusion.method == .rrf)
                lex_w / (rrf_k + @as(f32, @floatFromInt(rank + 1)))
            else
                lex_w * lex_norm[rank];
            const gop = by_key.getOrPutAssumeCapacity(key);
            if (gop.found_existing) {
                const idx = gop.value_ptr.*;
                entries.items[idx].score += contrib;
                if (entries.items[idx].lexical_rank == null) entries.items[idx].lexical_rank = rank;
            } else {
                gop.value_ptr.* = entries.items.len;
                entries.appendAssumeCapacity(.{
                    .view = d.view,
                    .doc = d.doc,
                    .score = contrib,
                    .lexical_rank = rank,
                });
            }
        }

        for (vec_slice, 0..) |d, rank| {
            const key: u64 = (@as(u64, d.view) << 32) | d.doc;
            const contrib = if (options.fusion.method == .rrf)
                vec_w / (rrf_k + @as(f32, @floatFromInt(rank + 1)))
            else
                vec_w * vec_norm[rank];
            const gop = by_key.getOrPutAssumeCapacity(key);
            if (gop.found_existing) {
                const idx = gop.value_ptr.*;
                entries.items[idx].score += contrib;
                entries.items[idx].vector_distance = d.distance;
                if (entries.items[idx].vector_rank == null) entries.items[idx].vector_rank = rank;
            } else {
                gop.value_ptr.* = entries.items.len;
                entries.appendAssumeCapacity(.{
                    .view = d.view,
                    .doc = d.doc,
                    .score = contrib,
                    .vector_distance = d.distance,
                    .vector_rank = rank,
                });
            }
        }

        std.sort.pdq(RawFused, entries.items, {}, struct {
            fn better(_: void, a: RawFused, b: RawFused) bool {
                if (a.score != b.score) return a.score > b.score;
                if (a.view != b.view) return a.view < b.view;
                return a.doc < b.doc;
            }
        }.better);

        return .{
            .entries = entries.items,
            .exact = !partial and vec_raw.len < pool and lex_docs.items.len < pool,
            .partial = partial,
        };
    }
};

fn anyFound(results: []const query.Result) bool {
    for (results) |result| {
        if (result.found > 0) return true;
    }
    return false;
}

/// Asks every segment for one step of the search.
fn runAll(arena: Allocator, views: []const View, text: []const u8, options: query.Options, stage: ?segment_mod.Stage, page_end: usize) ![]query.Result {
    var each = options;
    each.search.stage = stage;
    each.offset = 0;
    each.limit = page_end;
    if (query.hasGroup(options)) {
        // Every group of every segment: a group may be in several of them.
        each.limit = std.math.maxInt(usize);
    }
    // Every value of every segment, unsorted: `gather` merges them into a hash map and selects top-K.
    const facets = try arena.alloc(query.FacetRequest, options.facets.len);
    for (facets, options.facets) |*slot, request| slot.* = .{ .column = request.column, .limit = std.math.maxInt(usize), .sort_values = false };
    each.facets = facets;
    // Cross-segment global cutoff for single-column distance / float bucket sorts: once an earlier
    // segment finds `page_end` close docs, later segments prune worse buckets immediately.
    var cutoff_key: u64 = std.math.maxInt(u64);
    if (options.sort.len == 1 and options.facets.len == 0 and !query.hasGroup(options)) {
        each.cutoff_key = &cutoff_key;
    }
    // Cross-segment global score-key cutoff for relevance-only queries: ties on equal score key
    // break by `a.view < b.view`, so once earlier segments accumulate `page_end` hits whose worst
    // score key is `K`, later segments cannot contribute any doc with `score.keyBy(rules) >= K`.
    const by_relevance = options.sort.len == 0 or (options.sort.len == 1 and options.sort[0] == .relevance);
    const full_words_stage = if (stage) |st| st.part == .all else true;
    const track_score_cutoff = full_words_stage and by_relevance and options.facets.len == 0 and (!options.count or options.count_up_to < std.math.maxInt(usize)) and !query.hasGroup(options) and options.alternatives.len == 0 and page_end > 0 and page_end <= 4096 and views.len > 1;
    var score_heap_stack: [64]u64 = undefined;
    var score_heap: []u64 = if (track_score_cutoff)
        (if (page_end <= score_heap_stack.len) score_heap_stack[0..page_end] else try arena.alloc(u64, page_end))
    else
        &.{};
    var score_heap_len: usize = 0;
    const rules = options.search.rules;

    // Once as many are counted as the caller tells of, the segments that are left are only
    // searched for the page.
    const may_stop_counting = options.count and options.facets.len == 0 and !query.hasGroup(options) and options.alternatives.len == 0 and page_end > 0;
    var counted: usize = 0;

    const results = try arena.alloc(query.Result, views.len);
    for (0..views.len) |step| {
        const vi = if (options.newest_first) views.len - 1 - step else step;
        const view = views[vi];
        const slot = &results[vi];
        each.deleted = view.deleted;
        if (may_stop_counting) {
            each.count_up_to = options.count_up_to -| counted;
            each.count = each.count_up_to > 0;
        }
        if (track_score_cutoff and !each.count and score_heap_len == page_end) {
            each.search.max_score_key = score_heap[0];
        }
        slot.* = try query.run(arena, view.segment, text, each);
        counted +|= slot.found;
        if (track_score_cutoff) {
            for (slot.scores) |sc| {
                const k = sc.keyBy(rules);
                if (score_heap_len < page_end) {
                    score_heap[score_heap_len] = k;
                    var at = score_heap_len;
                    score_heap_len += 1;
                    while (at > 0) {
                        const parent = (at - 1) / 2;
                        if (score_heap[parent] >= score_heap[at]) break;
                        std.mem.swap(u64, &score_heap[parent], &score_heap[at]);
                        at = parent;
                    }
                } else if (k < score_heap[0]) {
                    score_heap[0] = k;
                    var at: usize = 0;
                    while (true) {
                        var worst = at;
                        const l = 2 * at + 1;
                        const r = 2 * at + 2;
                        if (l < score_heap_len and score_heap[l] > score_heap[worst]) worst = l;
                        if (r < score_heap_len and score_heap[r] > score_heap[worst]) worst = r;
                        if (worst == at) break;
                        std.mem.swap(u64, &score_heap[at], &score_heap[worst]);
                        at = worst;
                    }
                }
            }
        }
    }
    return results;
}

/// How the words of one step are to be looked for: as typed when enough match that way in all
/// segments together, and every way otherwise. Counts matches without scoring or sorting.
fn wayFor(arena: Allocator, views: []const View, text: []const u8, options: query.Options, part: @FieldType(segment_mod.Stage, "part"), may_have_typos: bool, enough: usize) !segment_mod.Way {
    if (enough == 0 or !(may_have_typos or options.search.split_join)) return .as_typed;
    var search_opts = options.search;
    search_opts.stage = .{ .part = part, .ways = &.{.as_typed} };
    var matched: usize = 0;
    const Gate = struct {
        deleted: ?query.Deleted,
        filter: ?filter_mod.Filter,
        fn passes(context: *const anyopaque, doc: u32) bool {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (self.deleted) |d| {
                if (d.has(doc)) return false;
            }
            if (self.filter) |*f| return f.passes(doc);
            return true;
        }
    };
    for (views) |view| {
        var compiled: ?filter_mod.Filter = if (options.filter) |expr|
            try filter_mod.Filter.initWith(arena, expr, view.segment, options.filter_lists)
        else
            null;
        const has_del = view.deleted.count > 0;
        const filter_allow: ?segment_mod.Allow = if (compiled) |*f| f.allow() else null;
        const gate = Gate{ .deleted = if (has_del) view.deleted else null, .filter = compiled };
        if (has_del) {
            if (filter_allow) |fa| {
                search_opts.allow = .{
                    .context = &gate,
                    .passes = Gate.passes,
                    .required = fa.required,
                    .required_exact = fa.required_exact,
                    .excluded = fa.excluded,
                    .fast_filter = fa.fast_filter,
                    .deleted_bits = view.deleted.bits,
                    .deleted_offset = view.deleted.offset,
                    .deleted_count = view.deleted.count,
                    .only_deleted = false,
                };
            } else {
                search_opts.allow = .{
                    .context = &gate,
                    .passes = Gate.passes,
                    .deleted_bits = view.deleted.bits,
                    .deleted_offset = view.deleted.offset,
                    .deleted_count = view.deleted.count,
                    .only_deleted = true,
                };
            }
        } else {
            search_opts.allow = filter_allow;
        }
        matched += try view.segment.countAsTypedUpTo(arena, text, search_opts, enough - matched);
        if (matched >= enough) return .as_typed;
    }
    return .every_way;
}

fn any(flags: []const bool) bool {
    for (flags) |flag| {
        if (flag) return true;
    }
    return false;
}

fn stagedAll(arena: Allocator, views: []const View, text: []const u8, options: query.Options, page_end: usize, any_typos: bool, enough: usize) ![]query.Result {
    const may_expand = enough > 0 and (any_typos or options.search.split_join);
    if (page_end >= enough or !may_expand) {
        // Optimistically run `.as_typed` once instead of probing with `wayFor()` + re-running `runAll()`.
        // When >= `enough` documents match as typed (the vast majority of queries), this eliminates
        // the entire redundant `wayFor()` search pass!
        const as_typed = [_]segment_mod.Way{.as_typed};
        const results = try runAll(arena, views, text, options, .{ .part = .all, .ways = &as_typed }, page_end);
        if (may_expand) {
            var total_matched: usize = 0;
            for (results) |r| {
                total_matched +|= r.found;
                if (total_matched >= enough) break;
            }
            if (total_matched < enough) {
                const every_way = [_]segment_mod.Way{.every_way};
                return runAll(arena, views, text, options, .{ .part = .all, .ways = &every_way }, page_end);
            }
        }
        return results;
    }
    const one = try arena.alloc(segment_mod.Way, 1);
    one[0] = try wayFor(arena, views, text, options, .all, any_typos, enough);
    return runAll(arena, views, text, options, .{ .part = .all, .ways = one }, page_end);
}

fn anySegmentMatches(arena: Allocator, views: []const View, text: []const u8, options: query.Options, way: segment_mod.Way) !bool {
    var ways = [_]segment_mod.Way{way};
    var probe = options;
    probe.limit = 1;
    probe.offset = 0;
    probe.count = false;
    probe.facets = &.{};
    probe.group_by = null;
    probe.group_by_fields = &.{};
    probe.sort = &.{};
    probe.alternatives = &.{};
    probe.alternative_plans = &.{};
    const res = try runAll(arena, views, text, probe, .{ .part = .all, .ways = &ways }, 1);
    return anyFound(res);
}

fn planAlternative(arena: Allocator, views: []const View, qtext: []const u8, options: query.Options) !query.AlternativePlan {
    const outline = try views[0].segment.outline(arena, qtext, options.search) orelse return .{ .way = .as_typed, .promote_infix = false };
    const any_typos = any(outline.typos);
    // Not a matter of the page: the next one is to be of the same list.
    const threshold = @max(options.search.typos_below, 1);
    const way = try wayFor(arena, views, qtext, options, .all, any_typos, threshold);
    if (!segment_mod.hasInfix(options.search, .fallback)) return .{ .way = way, .promote_infix = false };
    // Check whether any segment matches `qtext` without infix before promoting `.fallback -> .always`.
    const matched_without_infix = try anySegmentMatches(arena, views, qtext, options, way);
    if (matched_without_infix) return .{ .way = way, .promote_infix = false };
    var promoted = options;
    promoted.search = try segment_mod.promoteInfixFallback(arena, options.search);
    const pway = try wayFor(arena, views, qtext, promoted, .all, any_typos, threshold);
    return .{ .way = pway, .promote_infix = true };
}

/// The same search with how rare each word is counted over all of them, as one segment of all
/// the documents would count it: those that are removed are in its lists, and count until they
/// are gone.
fn acrossSegments(arena: Allocator, views: []const View, text: []const u8, options: segment_mod.SearchOptions) !segment_mod.SearchOptions {
    var out = options;
    const segments = try arena.alloc(*const Segment, views.len);
    var total: u64 = 0;
    for (views, segments) |view, *slot| {
        slot.* = view.segment;
        total += view.segment.doc_count;
    }
    out.corpus_dfs = try segment_mod.corpusDfs(arena, segments, text, options) orelse return options;
    out.corpus_docs = @max(total, 1);
    return out;
}

/// Does for all segments together what a search of one segment does for itself: the query as
/// typed if enough match, else every way; and if nothing has every word, without one of them,
/// and then with fewer and fewer from the start.
fn staged(arena: Allocator, views: []const View, text: []const u8, base_options: query.Options, page_end: usize, partial: *bool) ![]query.Result {
    var options = base_options;
    var corpus_dfs_buf: []const u64 = &.{};
    if (options.search.bm25 and options.alternatives.len == 0 and views.len > 1) {
        options.search = try acrossSegments(arena, views, text, options.search);
        corpus_dfs_buf = options.search.corpus_dfs;
    }
    if (options.alternatives.len > 0) {
        var no_drop = options;
        no_drop.search.drop_words = false;
        const plans = try arena.alloc(query.AlternativePlan, options.alternatives.len + 1);
        plans[0] = try planAlternative(arena, views, text, no_drop);
        for (options.alternatives, 0..) |alt, i| {
            plans[i + 1] = try planAlternative(arena, views, alt, no_drop);
        }
        no_drop.alternative_plans = plans;
        const results = try runAll(arena, views, text, no_drop, null, page_end);
        if (anyFound(results) or !options.search.drop_words or late(options, partial)) return results;
        var fallback = options;
        fallback.alternatives = &.{};
        fallback.alternative_plans = &.{};
        return staged(arena, views, text, fallback, page_end, partial);
    }
    const outline = try views[0].segment.outline(arena, text, options.search) orelse return runAll(arena, views, text, options, null, page_end);
    const typos = outline.typos;
    const n = typos.len;
    const enough = @max(options.search.typos_below, 1);

    var results = try stagedAll(arena, views, text, options, page_end, any(typos), enough);
    if (anyFound(results)) return results;
    if (segment_mod.hasInfix(options.search, .fallback) and !late(options, partial)) {
        var promoted = options;
        promoted.search = try segment_mod.promoteInfixFallback(arena, options.search);
        const infix_results = try stagedAll(arena, views, text, promoted, page_end, any(typos), enough);
        if (anyFound(infix_results)) return infix_results;
    }
    if (n == 1 or !options.search.drop_words or outline.has_phrases) return results;
    if (late(options, partial)) return results;

    if (options.search.drop_any) {
        const ways = try arena.alloc(segment_mod.Way, n);
        for (ways, 0..) |*slot, left_out| {
            var rest = false;
            for (typos, 0..) |flag, i| rest = rest or (flag and i != left_out);
            slot.* = try wayFor(arena, views, text, options, .{ .without = left_out }, rest, enough);
        }
        results = try runAll(arena, views, text, options, .{ .part = .one_out, .ways = ways }, page_end);
        if (anyFound(results)) return results;
    }

    var drop_order: ?[]usize = null;
    if (options.search.bm25 and n > 2 and corpus_dfs_buf.len == n) {
        const idx = try arena.alloc(usize, n);
        const rank_dfs = try arena.alloc(u64, n);
        for (0..n) |i| {
            idx[i] = i;
            rank_dfs[i] = if (corpus_dfs_buf[i] == 0) std.math.maxInt(u64) else corpus_dfs_buf[i];
        }
        std.sort.pdq(usize, idx, rank_dfs, struct {
            fn lt(d: []const u64, a: usize, b: usize) bool {
                if (d[a] != d[b]) return d[a] < d[b];
                return a < b;
            }
        }.lt);
        drop_order = idx;
    }

    var kept = if (options.search.drop_any) n - 1 else n;
    while (kept > 1) {
        if (late(options, partial)) return results;
        kept -= 1;
        const way = try arena.alloc(segment_mod.Way, 1);
        if (drop_order) |ord| {
            const keep_idx = try arena.dupe(usize, ord[0..kept]);
            std.sort.pdq(usize, keep_idx, {}, std.sort.asc(usize));
            var sub_typos = false;
            for (keep_idx) |orig| sub_typos = sub_typos or typos[orig];
            way[0] = try wayFor(arena, views, text, options, .{ .subset = keep_idx }, sub_typos, enough);
            results = try runAll(arena, views, text, options, .{ .part = .{ .subset = keep_idx }, .ways = way }, page_end);
        } else {
            way[0] = try wayFor(arena, views, text, options, .{ .first = kept }, any(typos[0..kept]), enough);
            results = try runAll(arena, views, text, options, .{ .part = .{ .first = kept }, .ways = way }, page_end);
        }
        if (!anyFound(results) and kept > 1) continue;
        return results;
    }
    return results;
}

/// Whether the search has run out of time, which it then says of its result.
fn late(options: query.Options, partial: *bool) bool {
    const stop = options.search.stop orelse return false;
    if (!stop.look()) return false;
    partial.* = true;
    return true;
}

const ResolvedSort = struct {
    by: query.SortBy,
    lat1_rad: f64 = 0,
    cos_lat1: f64 = 0,
    lng1_deg: f64 = 0,
};

fn keyOfResolved(rs: ResolvedSort, column: ?*const columns.Column, doc: u32, score: Score, rules: [5]segment_mod.Rule) Key {
    switch (rs.by) {
        .relevance => return .{ .number = score.keyBy(rules) },
        .relevance_by => |count| return .{ .number = score.keyByFirst(rules, count) },
        .column => |it| {
            const col = column.?;
            if (!col.has(doc)) return .{ .missing = true };
            switch (col.kind) {
                .int => {
                    const key: u64 = @as(u64, @bitCast(col.int(doc).?)) ^ (1 << 63);
                    return .{ .number = if (it.descending) ~key else key };
                },
                .float => {
                    const key = columns.floatKey(col.float(doc).?);
                    return .{ .number = if (it.descending) columns.invertSortKey(.float, key) else key };
                },
                .keyword => {
                    var numbers = col.numbers(doc);
                    const first = numbers.next() orelse return .{ .missing = true };
                    return .{ .text = col.text(first), .text_descending = it.descending };
                },
                .geo => unreachable,
            }
        },
        .distance => |it| {
            const point = column.?.geo(doc) orelse return .{ .missing = true };
            return .{ .number = it.key(columns.metresFrom(rs.lat1_rad, rs.cos_lat1, rs.lng1_deg, point)) };
        },
        .cases => |it| return .{ .number = it.key(doc) },
        .random => |it| return .{ .number = it.key(doc) },
    }
}

/// What makes two documents the same group, in any segment: empty for a document with none.
/// Writes into `key` (cleared first) to avoid per-candidate heap allocations.
fn groupKeyInto(arena: Allocator, key: *std.ArrayList(u8), column: *const columns.Column, doc: u32) ![]const u8 {
    key.clearRetainingCapacity();
    switch (column.kind) {
        .keyword => {
            var numbers = column.numbers(doc);
            while (numbers.next()) |number| {
                const text = column.text(number);
                try key.appendSlice(arena, std.mem.asBytes(&@as(u32, @intCast(text.len))));
                try key.appendSlice(arena, text);
            }
        },
        .int => if (column.int(doc)) |value| try key.appendSlice(arena, std.mem.asBytes(&value)),
        // -0.0 is 0.0, as a filter has it.
        .float => if (column.float(doc)) |value| try key.appendSlice(arena, std.mem.asBytes(&(value + 0.0))),
        .geo => unreachable,
    }
    return key.items;
}

fn gatherCandidates(arena: Allocator, views: []const View, results: []const query.Result, options: query.Options) ![]Candidate {
    const implied = [_]query.SortBy{.relevance};
    const sorts: []const query.SortBy = if (options.sort.len == 0) &implied else options.sort;

    const resolved = try arena.alloc(ResolvedSort, sorts.len);
    for (resolved, sorts) |*slot, by| {
        if (by == .distance) {
            const lat1 = by.distance.from[0] * std.math.rad_per_deg;
            slot.* = .{ .by = by, .lat1_rad = lat1, .cos_lat1 = @cos(lat1), .lng1_deg = by.distance.from[1] };
        } else {
            slot.* = .{ .by = by };
        }
    }

    var total_candidates: usize = 0;
    for (results) |result| total_candidates += result.docs.len;

    const all_keys = try arena.alloc(Key, total_candidates * sorts.len);
    const candidates = try arena.alloc(Candidate, total_candidates);
    const view_cols = try arena.alloc(?*const columns.Column, sorts.len);

    var cursor: usize = 0;
    for (results, views, 0..) |result, view, at| {
        if (result.docs.len == 0) continue;
        for (view_cols, sorts) |*cslot, by| {
            cslot.* = switch (by) {
                .relevance, .relevance_by, .cases, .random => null,
                .column => |it| view.segment.column(it.name),
                .distance => |it| view.segment.column(it.column),
            };
        }
        // The filters in an order are of one segment, and so is what is random.
        for (resolved, try query.SortBy.prepared(arena, sorts, view.segment, options.filter_lists)) |*slot, by| {
            if (by == .cases or by == .random) slot.by = by;
        }
        for (result.docs, result.scores) |doc, score| {
            const keys = all_keys[cursor * sorts.len ..][0..sorts.len];
            for (keys, resolved, view_cols) |*slot, rs, col| {
                slot.* = keyOfResolved(rs, col, doc, score, options.search.rules);
            }
            candidates[cursor] = .{ .view = @intCast(at), .doc = doc, .score = score, .keys = keys };
            cursor += 1;
        }
    }
    std.sort.pdq(Candidate, candidates, options.newest_first, Candidate.before);
    return candidates;
}

/// What a document is grouped by, in the first of `bufs`; empty when it has no value.
fn groupKeyOf(arena: Allocator, bufs: *[2]std.ArrayList(u8), cols: []const *const columns.Column, doc: u32) ![]const u8 {
    if (cols.len == 1) return groupKeyInto(arena, &bufs[0], cols[0], doc);
    bufs[0].clearRetainingCapacity();
    var any_present = false;
    for (cols) |col| {
        const part = try groupKeyInto(arena, &bufs[1], col, doc);
        if (part.len > 0) any_present = true;
        const plen: u32 = @intCast(part.len);
        try bufs[0].appendSlice(arena, std.mem.asBytes(&plen));
        try bufs[0].appendSlice(arena, part);
    }
    return if (any_present) bufs[0].items else &.{};
}

/// Puts the answers of the segments together into one.
fn gather(arena: Allocator, views: []const View, results: []const query.Result, options: query.Options, page_end: usize) !Result {
    var out = Result{ .hits = &.{}, .found = 0, .found_exact = true };
    for (results) |result| {
        out.found += result.found;
        out.found_exact = out.found_exact and result.found_exact;
    }

    const by_relevance = options.sort.len == 0 or (options.sort.len == 1 and options.sort[0] == .relevance);
    var caches_stack: [16]Segment.DocCache = undefined;
    const caches: []Segment.DocCache = if (views.len <= caches_stack.len) caches_stack[0..views.len] else try arena.alloc(Segment.DocCache, views.len);
    @memset(caches, .{});

    if (!query.hasGroup(options) and by_relevance) {
        // Relevance-only k-way merge fast path: each segment's results are already sorted by
        // `(score.keyBy(rules), doc)`, so we select `offset..page_end` directly without
        // allocating `ResolvedSort`, `Key`, `Candidate`, `view_cols`, or running `pdq`.
        var pos_stack: [64]usize = undefined;
        const pos: []usize = if (views.len <= pos_stack.len) pos_stack[0..views.len] else try arena.alloc(usize, views.len);
        @memset(pos, 0);
        var total_cands: usize = 0;
        for (results) |r| total_cands += r.docs.len;
        const first = @min(options.offset, total_cands);
        const end = @min(page_end, total_cands);
        const want_len = end - first;
        const hits = try arena.alloc(Hit, want_len);
        const rules = options.search.rules;
        var out_idx: usize = 0;
        var emitted: usize = 0;
        while (emitted < end) : (emitted += 1) {
            var best_view: usize = 0;
            var best_key: u64 = std.math.maxInt(u64);
            var best_doc: u32 = std.math.maxInt(u32);
            var best_score: Score = undefined;
            var found_any = false;
            for (results, 0..) |r, v| {
                const idx = pos[v];
                if (idx >= r.docs.len) continue;
                const sc = r.scores[idx];
                const k = sc.keyBy(rules);
                const better = !found_any or k < best_key or (options.newest_first and k == best_key);
                if (better) {
                    found_any = true;
                    best_view = v;
                    best_key = k;
                    best_doc = r.docs[idx];
                    best_score = sc;
                }
            }
            if (!found_any) break;
            pos[best_view] += 1;
            if (emitted >= first) {
                hits[out_idx] = .{
                    .document = try views[best_view].segment.documentOwned(arena, best_doc, &caches[best_view]),
                    .score = best_score,
                };
                out_idx += 1;
            }
        }
        out.hits = hits[0..out_idx];
    } else {
        const candidates = try gatherCandidates(arena, views, results, options);

        var page: std.ArrayList(Candidate) = .empty;
        var single_group: [1][]const u8 = undefined;
        const gfields = query.groupFields(options, &single_group);
        if (gfields.len > 0) {
            // `group_cols[view * gfields.len + fi]`
            const group_cols = try arena.alloc(*const columns.Column, views.len * gfields.len);
            for (views, 0..) |view, vi| {
                for (gfields, 0..) |name, fi| {
                    group_cols[vi * gfields.len + fi] = view.segment.column(name).?;
                }
            }
            // Extra hidden docs per segment group when `group_limit` truncated inside a segment:
            // attribute `group.total - group.len` to the first doc of each segment's group.
            var extra_by_doc: std.AutoHashMapUnmanaged(u64, usize) = .empty;
            for (results, 0..) |r, vi| {
                for (r.groups) |g| {
                    if (g.total > g.len and g.len > 0) {
                        const first_doc = r.docs[g.first];
                        const id_key: u64 = (@as(u64, vi) << 32) | first_doc;
                        try extra_by_doc.put(arena, id_key, g.total - g.len);
                    }
                }
            }
            const Members = struct { all: std.ArrayList(Candidate) = .empty, total: usize = 0 };
            var groups: std.ArrayList(Members) = .empty;
            var by_value: std.StringHashMapUnmanaged(u32) = .empty;
            var bufs: [2]std.ArrayList(u8) = @splat(.empty);
            for (candidates) |candidate| {
                const view_cols = group_cols[candidate.view * gfields.len ..][0..gfields.len];
                const key = try groupKeyOf(arena, &bufs, view_cols, candidate.doc);
                const doc_id_key: u64 = (@as(u64, candidate.view) << 32) | candidate.doc;
                const extra = extra_by_doc.get(doc_id_key) orelse 0;
                if (key.len == 0 and !options.group_missing_values) {
                    try groups.append(arena, .{ .total = 1 + extra });
                    try groups.items[groups.items.len - 1].all.append(arena, candidate);
                    continue;
                }
                const entry = try by_value.getOrPut(arena, key);
                if (!entry.found_existing) {
                    entry.key_ptr.* = try arena.dupe(u8, key);
                    entry.value_ptr.* = @intCast(groups.items.len);
                    try groups.append(arena, .{});
                }
                const members = &groups.items[entry.value_ptr.*];
                members.total += 1 + extra;
                if (members.all.items.len < options.group_limit) try members.all.append(arena, candidate);
            }
            out.found_groups = groups.items.len;
            var shown: std.ArrayList(query.Group) = .empty;
            const first = @min(options.offset, groups.items.len);
            const end = @min(page_end, groups.items.len);
            for (groups.items[first..end]) |members| {
                try shown.append(arena, .{ .first = page.items.len, .len = members.all.items.len, .total = members.total });
                try page.appendSlice(arena, members.all.items);
            }
            out.groups = shown.items;
        } else {
            const first = @min(options.offset, candidates.len);
            const end = @min(page_end, candidates.len);
            try page.appendSlice(arena, candidates[first..end]);
        }

        const hits = try arena.alloc(Hit, page.items.len);
        for (hits, page.items) |*hit, candidate| {
            hit.* = .{ .document = try views[candidate.view].segment.documentOwned(arena, candidate.doc, &caches[candidate.view]), .score = candidate.score };
        }
        out.hits = hits;
    }

    const facets = try arena.alloc(query.Facet, options.facets.len);
    for (facets, options.facets, 0..) |*slot, request, at| {
        var est: usize = 0;
        var sample_kind: ?std.meta.Tag(@FieldType(query.FacetValue, "value")) = null;
        for (results) |result| {
            const len = result.facets[at].values.len;
            if (len > est) est = len;
            if (sample_kind == null and len > 0) sample_kind = std.meta.activeTag(result.facets[at].values[0].value);
        }
        var values: std.ArrayList(query.FacetValue) = .empty;
        try values.ensureTotalCapacity(arena, est);
        var stats: ?query.Stats = null;
        if (sample_kind == .keyword or sample_kind == null) {
            var places: std.StringHashMapUnmanaged(u32) = .empty;
            if (est > 0) try places.ensureTotalCapacity(arena, @intCast(est));
            for (results) |result| {
                const part = result.facets[at];
                for (part.values) |value| {
                    // Keyword slices point into immutable mmap'd segment strings; no arena.dupe needed.
                    const entry = try places.getOrPut(arena, value.value.keyword);
                    if (entry.found_existing) {
                        values.items[entry.value_ptr.*].count += value.count;
                    } else {
                        entry.value_ptr.* = @intCast(values.items.len);
                        try values.append(arena, value);
                    }
                }
            }
        } else {
            var places: std.AutoHashMapUnmanaged(u64, u32) = .empty;
            if (est > 0) try places.ensureTotalCapacity(arena, @intCast(est));
            for (results) |result| {
                const part = result.facets[at];
                for (part.values) |value| {
                    const bits: u64 = switch (value.value) {
                        .int => |n| @bitCast(n),
                        .float => |f| @bitCast(if (f == 0) @as(f64, 0.0) else f),
                        .keyword => unreachable,
                    };
                    const entry = try places.getOrPut(arena, bits);
                    if (entry.found_existing) {
                        values.items[entry.value_ptr.*].count += value.count;
                    } else {
                        entry.value_ptr.* = @intCast(values.items.len);
                        try values.append(arena, value);
                    }
                }
            }
        }
        // A column of numbers has its numbers over everything found, and has them when nothing
        // is found too: no value in any part does not say what kind the column is.
        for (results) |result| {
            const more = result.facets[at].stats orelse continue;
            if (stats) |*all| {
                if (more.count > 0) {
                    all.min = if (all.count == 0) more.min else @min(all.min, more.min);
                    all.max = if (all.count == 0) more.max else @max(all.max, more.max);
                    all.sum += more.sum;
                    all.count += more.count;
                }
            } else stats = more;
        }
        const distinct = values.items.len;
        const top = try query.topFacetValues(arena, values.items, request.limit);
        slot.* = .{
            .column = request.column,
            .values = top,
            .distinct = distinct,
            .stats = stats,
        };
    }
    out.facets = facets;
    return out;
}

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(allocator, &bytes);
}

fn putText(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try putInt(allocator, out, u32, @intCast(text.len));
    try out.appendSlice(allocator, text);
}

fn takeInt(bytes: []const u8, pos: *usize, comptime T: type) !T {
    if (bytes.len - pos.* < @sizeOf(T)) return error.CorruptCollection;
    const value = std.mem.readInt(T, bytes[pos.*..][0..@sizeOf(T)], .little);
    pos.* += @sizeOf(T);
    return value;
}

fn takeText(bytes: []const u8, pos: *usize) ![]const u8 {
    const len = try takeInt(bytes, pos, u32);
    if (bytes.len - pos.* < len) return error.CorruptCollection;
    const text = bytes[pos.*..][0..len];
    pos.* += len;
    return text;
}

const test_schema = Schema{
    .fields = &.{"name"},
    .columns = &.{ .{ .name = "country", .kind = .keyword }, .{ .name = "rank", .kind = .int } },
};

fn expectIds(collection: *Collection, text: []const u8, options: query.Options, want: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try collection.search(arena, text, options);
    var got: std.ArrayList([]const u8) = .empty;
    for (result.hits) |hit| try got.append(arena, (try document.idOf(arena, collection.schema, hit.document)).?);
    errdefer std.debug.print("query '{s}': got {f}\n", .{ text, std.json.fmt(got.items, .{}) });
    try std.testing.expectEqual(want.len, got.items.len);
    for (want, got.items) |a, b| try std.testing.expectEqualStrings(a, b);
}

test "documents are put, replaced, removed and found, across a flush and a merge" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{ .merge_factor = 2, .auto_merge = false });
    defer collection.close();
    try std.testing.expectError(error.CollectionExists, Collection.create(allocator, io, tmp.dir, "c", test_schema, .{}));
    try std.testing.expectError(error.NoId, collection.put("{\"name\":\"nameless\"}"));
    try std.testing.expectError(error.NotAnObject, collection.put("nonsense"));

    try collection.put("{\"id\":\"a\",\"name\":\"Main Street\",\"country\":\"dk\",\"rank\":3}");
    try collection.put("{\"id\":\"b\",\"name\":\"Main Road\",\"country\":\"no\",\"rank\":9}");
    try collection.put("{\"id\":7,\"name\":\"Harbour Road\",\"country\":\"dk\",\"rank\":5}");
    try collection.commit();
    try expectIds(&collection, "main", .{}, &.{ "a", "b" });
    try expectIds(&collection, "road", .{ .sort = &.{.{ .column = .{ .name = "rank" } }} }, &.{ "7", "b" });

    try collection.flush();
    try std.testing.expectEqual(@as(usize, 1), collection.stats().segments);
    try expectIds(&collection, "main", .{}, &.{ "a", "b" });

    // A new version of one, and one gone, with the old ones in a segment on disk.
    try collection.put("{\"id\":\"a\",\"name\":\"Mill Lane\",\"country\":\"se\",\"rank\":1}");
    try std.testing.expect(try collection.delete("7"));
    try std.testing.expect(!try collection.delete("7"));
    try std.testing.expect(!try collection.delete("nobody"));
    try expectIds(&collection, "main", .{}, &.{"b"});
    try expectIds(&collection, "road", .{}, &.{"b"});
    try expectIds(&collection, "", .{ .sort = &.{.{ .column = .{ .name = "rank" } }} }, &.{ "a", "b" });
    try std.testing.expectEqual(@as(u64, 2), collection.stats().documents);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(std.mem.indexOf(u8, (try collection.get(arena, "a")).?, "Mill Lane") != null);
    try std.testing.expect(try collection.get(arena, "7") == null);
    try std.testing.expect(std.mem.indexOf(u8, (try collection.get(arena, "b")).?, "Main Road") != null);

    // Facets and groups are put together from both segments.
    try collection.put("{\"id\":\"c\",\"name\":\"Main Square\",\"country\":\"no\",\"rank\":9}");
    const counted = try collection.search(arena, "", .{ .facets = &.{.{ .column = "country" }}, .group_by = "country" });
    try std.testing.expectEqual(@as(usize, 3), counted.found);
    try std.testing.expectEqual(@as(usize, 2), counted.found_groups);
    try std.testing.expectEqualStrings("no", counted.facets[0].values[0].value.keyword);
    try std.testing.expectEqual(@as(u64, 2), counted.facets[0].values[0].count);
    // A column of numbers has its numbers over what is found, and has them when nothing is.
    const one = try collection.search(arena, "square", .{ .facets = &.{.{ .column = "rank" }} });
    try std.testing.expectEqual(@as(u64, 1), one.facets[0].stats.?.count);
    try std.testing.expectEqual(@as(f64, 9), one.facets[0].stats.?.max);
    const none = try collection.search(arena, "nowhere", .{ .facets = &.{ .{ .column = "rank" }, .{ .column = "country" } } });
    try std.testing.expectEqual(@as(usize, 0), none.found);
    try std.testing.expectEqual(@as(u64, 0), none.facets[0].stats.?.count);
    try std.testing.expect(none.facets[1].stats == null);

    try collection.flush();
    try std.testing.expectEqual(@as(usize, 2), collection.stats().segments);
    try collection.merge();
    try std.testing.expectEqual(@as(usize, 1), collection.stats().segments);
    try std.testing.expectEqual(@as(u64, 0), collection.stats().removed);
    try expectIds(&collection, "main", .{}, &.{ "b", "c" });
    try expectIds(&collection, "", .{ .sort = &.{.{ .column = .{ .name = "rank" } }} }, &.{ "a", "b", "c" });
}

test "documents are left out of a search, or are all of it, by id" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, std.testing.io, tmp.dir, "c", test_schema, .{ .auto_merge = false });
    defer collection.close();
    // Two files and what is in none yet; "b" is replaced, and "x" is removed.
    try collection.put("{\"id\":\"a\",\"name\":\"Main Street\"}");
    try collection.put("{\"id\":\"b\",\"name\":\"Main Road\"}");
    try collection.put("{\"id\":\"x\",\"name\":\"Main Bridge\"}");
    try collection.flush();
    try collection.put("{\"id\":\"c\",\"name\":\"Main Square\"}");
    try collection.put("{\"id\":\"b\",\"name\":\"Main Row\"}");
    try collection.flush();
    try collection.put("{\"id\":\"d\",\"name\":\"Main Lane\"}");
    try collection.put("{\"id\":\"e\",\"name\":\"Harbour Lane\"}");
    try std.testing.expect(try collection.delete("x"));
    try collection.commit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { without: []const []const u8 = &.{}, only: ?[]const []const u8 = null, want: []const u8 };
    for ([_]Case{
        .{ .want = "abcd" },
        .{ .without = &.{"a"}, .want = "bcd" },
        .{ .without = &.{ "b", "d", "x", "nobody", "e" }, .want = "ac" },
        .{ .without = &.{ "a", "b", "c", "d" }, .want = "" },
        .{ .only = &.{ "b", "d", "e", "x" }, .want = "bd" },
        .{ .only = &.{ "a", "c" }, .without = &.{"c"}, .want = "a" },
        .{ .only = &.{}, .want = "" },
    }) |case| {
        for ([_]usize{ 1, 10 }) |limit| {
            const result = try collection.search(arena, "main", .{ .without = case.without, .only = case.only, .limit = limit, .count = true });
            try std.testing.expectEqual(case.want.len, result.found);
            try std.testing.expectEqual(@min(limit, case.want.len), result.hits.len);
            for (result.hits) |hit| {
                const id = (try document.idOf(arena, collection.schema, hit.document)).?;
                try std.testing.expect(std.mem.indexOf(u8, case.want, id) != null);
                // The one that is there now, not the one it took the place of.
                if (std.mem.eql(u8, id, "b")) try std.testing.expect(std.mem.indexOf(u8, hit.document, "Main Row") != null);
            }
        }
    }
    // With no words as well.
    const all = try collection.search(arena, "", .{ .without = &.{ "e", "a" }, .limit = 10, .count = true });
    try std.testing.expectEqual(@as(usize, 3), all.found);
    // And when the filter is the list of its documents: what is removed is not in it.
    const filter = @import("filter.zig");
    const listed = try collection.search(arena, "", .{ .filter = try filter.parse(arena, "name HAS main", null), .limit = 10, .count = true });
    try std.testing.expectEqual(@as(usize, 4), listed.found);
    const fewer = try collection.search(arena, "", .{ .filter = try filter.parse(arena, "name HAS main", null), .without = &.{"c"}, .limit = 2 });
    try std.testing.expectEqual(@as(usize, 2), fewer.hits.len);
    for (fewer.hits) |hit| try std.testing.expect(std.mem.indexOf(u8, hit.document, "Main Bridge") == null and std.mem.indexOf(u8, hit.document, "Main Road") == null);
}

test "without and only respect published fresh docs replaced or deleted before refresh" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();
    try collection.put("{\"id\":\"a\",\"name\":\"Main Street\"}");
    try collection.put("{\"id\":\"b\",\"name\":\"Main Road\"}");
    try collection.put("{\"id\":\"c\",\"name\":\"Main Lane\"}");
    try collection.refresh();

    // Replace "b" and delete "c" without calling refresh() so searches still see the prior snapshot.
    try collection.put("{\"id\":\"b\",\"name\":\"Main Boulevard\"}");
    try std.testing.expect(try collection.delete("c"));

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // "b" (replaced, unpublished) and "c" (deleted, unpublished) must still be excluded by `without`.
    const without_bc = try collection.find(arena, "main", .{ .without = &.{ "b", "c" }, .limit = 10, .count = true });
    try std.testing.expectEqual(@as(usize, 1), without_bc.found);
    try std.testing.expectEqual(@as(usize, 1), without_bc.hits.len);
    try std.testing.expectEqualStrings("a", (try document.idOf(arena, collection.schema, without_bc.hits[0].document)).?);

    // `only` must likewise still find the published copies of "b" and "c" prior to refresh.
    const only_bc = try collection.find(arena, "main", .{ .only = &.{ "b", "c" }, .limit = 10, .count = true });
    try std.testing.expectEqual(@as(usize, 2), only_bc.found);
    try std.testing.expectEqual(@as(usize, 2), only_bc.hits.len);
}

test "a collection opened again is as it was at its last commit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, Collection.open(allocator, io, tmp.dir, "c", .{}));

    {
        var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
        defer collection.close();
        try collection.put("{\"id\":\"a\",\"name\":\"Main Street\"}");
        try collection.put("{\"id\":\"b\",\"name\":\"Main Road\"}");
        try collection.flush();
        try collection.put("{\"id\":\"c\",\"name\":\"Main Square\"}");
        try std.testing.expect(try collection.delete("a"));
        try collection.commit();
        // Never committed, so never done.
        try collection.put("{\"id\":\"d\",\"name\":\"Main Lane\"}");
        try std.testing.expect(try collection.delete("b"));
    }
    {
        var collection = try Collection.open(allocator, io, tmp.dir, "c", .{});
        defer collection.close();
        try std.testing.expectEqualStrings("name", collection.schema.fields[0]);
        try std.testing.expectEqual(columns.Kind.int, collection.schema.columns[1].kind);
        try expectIds(&collection, "main", .{}, &.{ "b", "c" });
        // The log is played back over a merge as well.
        try collection.optimize();
        try collection.put("{\"id\":\"e\",\"name\":\"Main Gate\"}");
        try collection.commit();
    }
    {
        // A stray file from a flush that never finished is cleared away.
        const stray = try tmp.dir.createFile(io, "c/99.zseg", .{});
        stray.close(io);
        var collection = try Collection.open(allocator, io, tmp.dir, "c", .{});
        defer collection.close();
        try expectIds(&collection, "main", .{}, &.{ "b", "c", "e" });
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "c/99.zseg", .{}));
    }
}

test "what is removed or replaced while a merge runs stays so in what the merge made" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{ .flush_docs = 2, .merge_factor = 2, .background = true });
    defer collection.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "a", "b", "c", "d" }) |id| {
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"name\":\"Main Street\"}}", .{id}));
        try collection.commit();
    }
    // The second flush set a merge of the two segments going, which nothing has taken up.
    try std.testing.expect(collection.running != null);
    try std.testing.expectEqual(@as(usize, 2), collection.stats().segments);
    try std.testing.expect(try collection.delete("b"));
    try collection.put("{\"id\":\"c\",\"name\":\"Main Road\"}");
    try expectIds(&collection, "main", .{}, &.{ "a", "d", "c" });
    try collection.settle();
    try std.testing.expect(collection.running == null);
    try std.testing.expectEqual(@as(usize, 1), collection.stats().segments);
    try std.testing.expectEqual(@as(u64, 3), collection.stats().documents);
    try expectIds(&collection, "main", .{}, &.{ "a", "d", "c" });
    try std.testing.expect(try collection.get(arena, "b") == null);
    try std.testing.expectEqualStrings("{\"id\":\"c\",\"name\":\"Main Road\"}", (try collection.get(arena, "c")).?);
}

fn alwaysLate(_: *const anyopaque) bool {
    return true;
}

test "a search out of time returns what it has and says so" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();
    try collection.put("{\"id\":\"a\",\"name\":\"Main Street\"}");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nothing: u8 = 0;
    const deadline = query.Deadline{ .context = &nothing, .expired = alwaysLate };

    // Found at the first step: the deadline is never asked.
    const whole = try collection.search(arena, "main street", .{ .deadline = deadline });
    try std.testing.expectEqual(@as(usize, 1), whole.found);
    try std.testing.expect(!whole.partial);
    // Found only with a word left out, which is a later step.
    const cut = try collection.search(arena, "main nowhere", .{ .deadline = deadline });
    try std.testing.expectEqual(@as(usize, 0), cut.found);
    try std.testing.expect(cut.partial);
    const full = try collection.search(arena, "main nowhere", .{});
    try std.testing.expectEqual(@as(usize, 1), full.found);
    try std.testing.expect(!full.partial);
}

const LateAfter = struct {
    asks_left: usize,

    fn expired(context: *const anyopaque) bool {
        const self: *LateAfter = @ptrCast(@alignCast(@constCast(context)));
        if (self.asks_left == 0) return true;
        self.asks_left -= 1;
        return false;
    }
};

test "a search out of time in the middle of a step returns what it had found" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();
    var buf: [96]u8 = undefined;
    for (0..3000) |i| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Main Street {d}\"}}", .{ i, i }));
    try collection.commit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = try collection.search(arena, "main", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 3000), all.found);
    try std.testing.expect(all.found_exact and !all.partial);

    // The clock is looked at every few hundred documents, and says no the third time: the
    // one step this search has is cut short, not waited for. (Two words force posting-list
    // intersection rather than single-term O(1) length lookup.)
    var clock = LateAfter{ .asks_left = 2 };
    const cut = try collection.search(arena, "main street", .{ .count = true, .deadline = .{ .context = &clock, .expired = LateAfter.expired } });
    try std.testing.expect(cut.partial);
    try std.testing.expect(!cut.found_exact);
    try std.testing.expect(cut.found > 0 and cut.found < 3000);
    try std.testing.expect(cut.hits.len > 0);
    for (cut.hits) |hit| try std.testing.expect(std.mem.indexOf(u8, hit.document, "Main Street") != null);

    // With a filter and no words, and in the order of a column, the same.
    clock = .{ .asks_left = 2 };
    const filtered = try collection.search(arena, "main street", .{ .count = true, .sort = &.{.{ .relevance = {} }}, .limit = 5, .deadline = .{ .context = &clock, .expired = LateAfter.expired } });
    try std.testing.expect(filtered.partial and filtered.found < 3000);

    // Time enough: nothing is cut.
    clock = .{ .asks_left = 1_000_000 };
    const whole = try collection.search(arena, "main street", .{ .count = true, .deadline = .{ .context = &clock, .expired = LateAfter.expired } });
    try std.testing.expectEqual(@as(usize, 3000), whole.found);
    try std.testing.expect(whole.found_exact and !whole.partial);
}

test "every document is read a page at a time, over segments and what is not in one yet" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();
    var buf: [96]u8 = undefined;
    for (0..50) |i| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Street {d}\"}}", .{ i, i }));
    try collection.commit();
    try collection.flush();
    for (50..90) |i| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Street {d}\"}}", .{ i, i }));
    try collection.commit();
    try collection.flush();
    for (90..120) |i| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Street {d}\"}}", .{ i, i }));
    // One in each segment is removed, one is replaced, and one of the fresh is removed.
    _ = try collection.delete("7");
    _ = try collection.delete("77");
    _ = try collection.delete("100");
    try collection.put("{\"id\":\"8\",\"name\":\"Street 8 again\"}");
    try collection.commit();
    try collection.refresh();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seen = std.StringHashMapUnmanaged(void).empty;
    var pages: usize = 0;
    var cursor: ?Cursor = null;
    while (true) {
        // The cursor goes through text, as it does over HTTP.
        const from = if (cursor) |it| Cursor.parse(try std.fmt.allocPrint(arena, "{f}", .{it})).? else null;
        const page = try collection.page(arena, from, 7, 1 << 20);
        pages += 1;
        try std.testing.expect(page.documents.len <= 7);
        for (page.documents) |one| {
            const got = try seen.getOrPut(arena, one);
            try std.testing.expect(!got.found_existing);
        }
        cursor = page.next orelse break;
    }
    try std.testing.expectEqual(@as(usize, 117), seen.count());
    try std.testing.expect(pages >= 17);
    try std.testing.expect(seen.contains("{\"id\":\"8\",\"name\":\"Street 8 again\"}"));
    try std.testing.expect(!seen.contains("{\"id\":\"8\",\"name\":\"Street 8\"}"));
    try std.testing.expect(!seen.contains("{\"id\":\"77\",\"name\":\"Street 77\"}"));
    try std.testing.expect(!seen.contains("{\"id\":\"100\",\"name\":\"Street 100\"}"));

    // A page of few bytes still has a document.
    const small = try collection.page(arena, null, 100, 1);
    try std.testing.expectEqual(@as(usize, 1), small.documents.len);

    // Half way, the segments change (optimize merges everything): anchored cursors resume
    // seamlessly across the merge, returning every remaining document once; unanchored stale
    // cursors still report `error.Moved`.
    const half = (try collection.page(arena, null, 60, 1 << 20)).next.?;
    const in_fresh = (try collection.page(arena, null, 100, 1 << 20)).next.?;
    try std.testing.expect(in_fresh == .fresh);
    try collection.optimize();
    var rest_half: usize = 0;
    var cur_half: ?Cursor = half;
    while (cur_half) |c| {
        const p = try collection.page(arena, c, 7, 1 << 20);
        rest_half += p.documents.len;
        cur_half = p.next;
    }
    try std.testing.expectEqual(@as(usize, 57), rest_half);
    var rest_fresh: usize = 0;
    var cur_fresh: ?Cursor = in_fresh;
    while (cur_fresh) |c| {
        const p = try collection.page(arena, c, 7, 1 << 20);
        rest_fresh += p.documents.len;
        cur_fresh = p.next;
    }
    try std.testing.expectEqual(@as(usize, 17), rest_fresh);
    try std.testing.expectError(error.Moved, collection.page(arena, Cursor.parse("s999.0").?, 7, 1 << 20));
    const again = try collection.page(arena, null, 1000, 1 << 20);
    try std.testing.expectEqual(@as(usize, 117), again.documents.len);
    try std.testing.expect(again.next == null);
}

const Onlooker = struct {
    collection: *Collection,
    stop: std.atomic.Value(bool) = .init(false),
    searches: usize = 0,
    wrong: usize = 0,
    failed: bool = false,

    fn look(self: *Onlooker) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena_state.deinit();
        while (!self.stop.load(.acquire)) {
            _ = arena_state.reset(.retain_capacity);
            const result = self.collection.find(arena_state.allocator(), "main", .{ .limit = 100 }) catch {
                self.failed = true;
                return;
            };
            self.searches += 1;
            if (result.found != 40 or result.hits.len != 40) self.wrong += 1;
        }
    }
};

test "a search beside writes sees every document once, as it was or as it is" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{ .flush_docs = 16, .merge_factor = 2, .background = true, .sync = false });
    defer collection.close();
    var buf: [96]u8 = undefined;
    for (0..40) |id| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Main Street\"}}", .{id}));
    try collection.commit();
    try collection.refresh();

    var onlookers: [3]Onlooker = undefined;
    var threads: [3]std.Thread = undefined;
    for (&onlookers, &threads) |*onlooker, *thread| {
        onlooker.* = .{ .collection = &collection };
        thread.* = try std.Thread.spawn(.{}, Onlooker.look, .{onlooker});
    }
    var failure: ?anyerror = null;
    for (0..1500) |round| {
        // Each is put again, which removes it and adds it: neither is seen without the other.
        const id = round * 7 % 40;
        collection.put(std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Main Road {d}\"}}", .{ id, round }) catch unreachable) catch |err| {
            failure = err;
            break;
        };
        if (round % 3 != 0) continue;
        collection.commit() catch |err| {
            failure = err;
            break;
        };
        collection.refresh() catch |err| {
            failure = err;
            break;
        };
    }
    for (&onlookers, &threads) |*onlooker, *thread| {
        onlooker.stop.store(true, .release);
        thread.join();
    }
    if (failure) |err| return err;
    for (&onlookers) |*onlooker| {
        try std.testing.expect(!onlooker.failed);
        try std.testing.expect(onlooker.searches > 0);
        try std.testing.expectEqual(@as(usize, 0), onlooker.wrong);
    }
    try collection.settle();
    try expectIds(&collection, "road 1499", .{}, &.{"13"});
}

test "a collection is whole where files cannot be mapped" {
    const allocator = std.testing.allocator;
    // What the standard library does then is read a file into memory, and write it back when told.
    var unmapped = Io.Threaded.init(allocator, .{ .disable_memory_mapping = true });
    defer unmapped.deinit();
    const io = unmapped.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [96]u8 = undefined;
    for ([_][]const u8{ "synced", "not" }, [_]bool{ true, false }) |name, sync| {
        const options = Options{ .flush_docs = 16, .merge_factor = 2, .sync = sync };
        {
            var collection = try Collection.create(allocator, io, tmp.dir, name, test_schema, options);
            defer collection.close();
            for (0..100) |id| {
                try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Main Street\"}}", .{id}));
                try collection.commit();
            }
            try collection.flush();
        }
        var collection = try Collection.open(allocator, io, tmp.dir, name, options);
        defer collection.close();
        for (0..100) |id| {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            try std.testing.expect(try collection.get(arena.allocator(), try std.fmt.bufPrint(&buf, "{d}", .{id})) != null);
        }
    }
}

test "how text is split is kept with the collection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var schema = test_schema;
    schema.text = .{ .split = .whitespace, .separators = "/", .index_symbols = "+" };
    {
        var collection = try Collection.create(allocator, io, tmp.dir, "c", schema, .{});
        defer collection.close();
        try collection.put("{\"id\":\"a\",\"name\":\"c++ o'brien/road\"}");
        try collection.flush();
        try collection.put("{\"id\":\"b\",\"name\":\"c o brien\"}");
        try collection.commit();
    }
    var collection = try Collection.open(allocator, io, tmp.dir, "c", .{});
    defer collection.close();
    try std.testing.expectEqual(search_split: {
        break :search_split @as(@TypeOf(schema.text.split), .whitespace);
    }, collection.schema.text.split);
    try std.testing.expectEqualStrings("/", collection.schema.text.separators);
    try std.testing.expectEqualStrings("+", collection.schema.text.index_symbols);
    // The apostrophe is no break and the plus signs are kept, in the segment on disk and in
    // the fresh documents alike.
    try expectIds(&collection, "obrien", .{}, &.{"a"});
    try expectIds(&collection, "c++", .{}, &.{"a"});
    try expectIds(&collection, "road", .{}, &.{"a"});
    try expectIds(&collection, "brien", .{}, &.{"b"});
    try collection.optimize();
    // A last word is also the start of a longer one.
    try expectIds(&collection, "c", .{}, &.{ "b", "a" });
}

test "documents put after a search are found by the next, and counted once" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |id| {
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"name\":\"Main Street\"}}", .{id}));
    }
    try expectIds(&collection, "main", .{}, &.{ "a", "b", "c", "d", "e" });
    // The first five have a segment now; these come after it.
    try collection.put("{\"id\":\"f\",\"name\":\"Main Road\"}");
    try collection.put("{\"id\":\"g\",\"name\":\"Main Road\"}");
    try std.testing.expect(try collection.delete("g"));
    try std.testing.expect(try collection.delete("b"));
    try expectIds(&collection, "main", .{}, &.{ "a", "c", "d", "e", "f" });
    try std.testing.expect(collection.fresh.tail != null);
    for ([_]usize{ 1, 4, 5 }) |limit| {
        const few = try collection.search(arena, "", .{ .limit = limit });
        try std.testing.expectEqual(limit, few.hits.len);
        try std.testing.expectEqual(@as(usize, 5), few.found);
        try std.testing.expect(few.found_exact);
    }
    // Replacing one of the first five moves it behind the others.
    try collection.put("{\"id\":\"a\",\"name\":\"Main Gate\"}");
    try expectIds(&collection, "main", .{}, &.{ "c", "d", "e", "f", "a" });
}

test "stemming persists in manifest and segments and matches inflections across reopen" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var schema = test_schema;
    schema.text = .{ .stem = .english };
    {
        var collection = try Collection.create(allocator, io, tmp.dir, "stemmed", schema, .{});
        defer collection.close();
        try collection.put("{\"id\":\"1\",\"name\":\"Running shoes for trails\"}");
        try collection.flush();
        try collection.put("{\"id\":\"2\",\"name\":\"Connected devices studying networks\"}");
        try collection.commit();
    }
    var collection = try Collection.open(allocator, io, tmp.dir, "stemmed", .{});
    defer collection.close();
    try std.testing.expectEqual(@as(@FieldType(@FieldType(Schema, "text"), "stem"), .english), collection.schema.text.stem);
    try expectIds(&collection, "run shoe", .{}, &.{"1"});
    try expectIds(&collection, "connection study", .{}, &.{"2"});
    // Merging segments via optimize() must preserve stem language in the merged segment footer.
    try collection.flush();
    try collection.optimize();
    try std.testing.expectEqual(@as(usize, 1), collection.disks.items.len);
    try std.testing.expectEqual(@as(@FieldType(@FieldType(Schema, "text"), "stem"), .english), collection.disks.items[0].segment.config.stem);
    try expectIds(&collection, "run shoe", .{}, &.{"1"});
    try expectIds(&collection, "connection study", .{}, &.{"2"});
}

test "a deadline stops dictionary typo and infix scans mid-stream" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(allocator, io, tmp.dir, "c", test_schema, .{});
    defer collection.close();

    // 600 distinct terms within 2 typos of "aaaaaaa" (24*25 = 600).
    var buf: [96]u8 = undefined;
    var id: usize = 0;
    for (0..24) |a| {
        for (0..25) |b| {
            const c1: u8 = @intCast('b' + a);
            const c2: u8 = @intCast('b' + b);
            try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"aaaaa{c}{c}\"}}", .{ id, c1, c2 }));
            id += 1;
        }
    }
    try collection.commit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Typo scan hits the deadline after the first 256 dictionary entries.
    var clock = LateAfter{ .asks_left = 0 };
    const cut = try collection.search(arena, "aaaaaaa", .{
        .limit = 500,
        .count = true,
        .search = .{ .prefix = false, .typos = 2, .typos_below = 600 },
        .deadline = .{ .context = &clock, .expired = LateAfter.expired },
    });
    try std.testing.expect(cut.partial);
    try std.testing.expect(!cut.found_exact);
    try std.testing.expect(cut.found < 600);

    // Without deadline, all 600 typo matches are returned.
    const full = try collection.search(arena, "aaaaaaa", .{
        .limit = 10,
        .count = true,
        .search = .{ .prefix = false, .typos = 2, .typos_below = 600 },
    });
    try std.testing.expect(!full.partial);
    try std.testing.expectEqual(@as(usize, 600), full.found);
}

test "multi-segment multi-field group_by and infix search" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const multi_schema = Schema{
        .fields = &.{"title"},
        .columns = &.{
            .{ .name = "brand", .kind = .keyword },
            .{ .name = "cat", .kind = .keyword },
            .{ .name = "price", .kind = .int },
        },
    };
    var collection = try Collection.create(allocator, io, tmp.dir, "m", multi_schema, .{});
    defer collection.close();
    // Flushed segment 1
    try collection.put("{\"id\":\"1\",\"title\":\"Airport Runner\",\"brand\":\"Nike\",\"cat\":\"shoes\",\"price\":150}");
    try collection.put("{\"id\":\"2\",\"title\":\"Passport Jacket\",\"brand\":\"Nike\",\"cat\":\"coat\",\"price\":120}");
    try collection.flush();
    // Fresh segment 2
    try collection.put("{\"id\":\"3\",\"title\":\"Portable Trainer\",\"brand\":\"Nike\",\"cat\":\"shoes\",\"price\":180}");
    try collection.put("{\"id\":\"4\",\"title\":\"Seaport Boot\",\"brand\":\"Adidas\",\"cat\":\"shoes\",\"price\":140}");
    try collection.commit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Multi-field group_by across flushed + fresh segments with exact Group.total.
    const grouped = try collection.search(arena, "", .{
        .group_by_fields = &.{ "brand", "cat" },
        .group_limit = 1,
        .sort = &.{.{ .column = .{ .name = "price", .descending = true } }},
    });
    try std.testing.expectEqual(@as(usize, 3), grouped.groups.len);
    try std.testing.expectEqual(@as(usize, 4), grouped.found);
    // Top group is (Nike, shoes) with doc 3 (price 180) and exact total = 2 across the two segments.
    try std.testing.expectEqual(@as(usize, 2), grouped.groups[0].total);
    try std.testing.expectEqual(@as(usize, 1), grouped.groups[0].len);
    const top_doc = grouped.hits[grouped.groups[0].first].document;
    try std.testing.expect(std.mem.indexOf(u8, top_doc, "\"id\":\"3\"") != null);
    // Second group is (Adidas, shoes) with doc 4 (price 140), total = 1.
    try std.testing.expectEqual(@as(usize, 1), grouped.groups[1].total);
    try std.testing.expect(std.mem.indexOf(u8, grouped.hits[grouped.groups[1].first].document, "\"id\":\"4\"") != null);
    // Third group is (Nike, coat) with doc 2 (price 120), total = 1.
    try std.testing.expectEqual(@as(usize, 1), grouped.groups[2].total);
    try std.testing.expect(std.mem.indexOf(u8, grouped.hits[grouped.groups[2].first].document, "\"id\":\"2\"") != null);

    // Multi-segment infix .always finds Airport, Passport, Portable, Seaport (all 4 docs).
    const inf = try collection.search(arena, "port", .{ .search = .{ .typos = 0, .infix = .always } });
    try std.testing.expectEqual(@as(usize, 4), inf.found);
    // Multi-segment infix .fallback finds only prefix match ("Portable") when prefix hits exist.
    const fb_pref = try collection.search(arena, "port", .{ .search = .{ .typos = 0, .infix = .fallback } });
    try std.testing.expectEqual(@as(usize, 1), fb_pref.found);
    // Multi-segment infix .fallback falls back to substring when no prefix/exact hit exists.
    const fb_sub = try collection.search(arena, "rport", .{ .search = .{ .typos = 0, .infix = .fallback } });
    try std.testing.expectEqual(@as(usize, 1), fb_sub.found);
}

test "a deadline stops faceting, sorting, and grouping over matched documents" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const schema = Schema{
        .fields = &.{"title"},
        .columns = &.{
            .{ .name = "cat", .kind = .keyword },
            .{ .name = "price", .kind = .int },
        },
    };
    var collection = try Collection.create(allocator, io, tmp.dir, "c", schema, .{});
    defer collection.close();
    var buf: [128]u8 = undefined;
    for (0..3000) |i| {
        try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"title\":\"item {d}\",\"cat\":\"c{d}\",\"price\":{d}}}", .{ i, i, i % 10, i }));
    }
    try collection.commit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Numeric facet over 3,000 matches stops mid-loop when deadline expires.
    var clock = LateAfter{ .asks_left = 1 };
    const faceted = try collection.search(arena, "item", .{
        .facets = &.{.{ .column = "price", .limit = 5 }},
        .deadline = .{ .context = &clock, .expired = LateAfter.expired },
    });
    try std.testing.expect(faceted.partial);
    try std.testing.expect(!faceted.found_exact);

    // Multi-column sort over 3,000 matches stops mid-loop when deadline expires.
    clock = .{ .asks_left = 1 };
    const sorted = try collection.search(arena, "item", .{
        .sort = &.{ .{ .column = .{ .name = "price", .descending = true } }, .{ .column = .{ .name = "cat" } } },
        .limit = 5,
        .deadline = .{ .context = &clock, .expired = LateAfter.expired },
    });
    try std.testing.expect(sorted.partial);
    try std.testing.expect(!sorted.found_exact);

    // Grouping over 3,000 matches stops mid-loop when deadline expires.
    clock = .{ .asks_left = 1 };
    const grouped = try collection.search(arena, "item", .{
        .group_by = "cat",
        .group_limit = 2,
        .deadline = .{ .context = &clock, .expired = LateAfter.expired },
    });
    try std.testing.expect(grouped.partial);
    try std.testing.expect(!grouped.found_exact);

    // Generous deadline completes all three with exact counts.
    clock = .{ .asks_left = 1_000_000 };
    const full = try collection.search(arena, "item", .{
        .facets = &.{.{ .column = "price", .limit = 5 }},
        .group_by = "cat",
        .group_limit = 2,
        .deadline = .{ .context = &clock, .expired = LateAfter.expired },
    });
    try std.testing.expect(!full.partial);
    try std.testing.expect(full.found_exact);
    try std.testing.expectEqual(@as(usize, 3000), full.found);
    try std.testing.expectEqual(@as(usize, 10), full.found_groups);
}

test "vector collection merges segments directly in merge.zig and background threads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const schema = Schema{
        .id = "id",
        .fields = &.{"title"},
        .columns = &.{.{ .name = "cat", .kind = .keyword }},
        .vectors = &.{.{ .name = "emb", .dims = 4, .metric = .cosine, .quantization = .int8, .m = 8, .ef_construction = 32 }},
    };
    {
        var c = try Collection.create(std.testing.allocator, std.testing.io, tmp.dir, "vecmerge", schema, .{
            .sync = false,
            .flush_docs = 8,
            .merge_factor = 2,
            .auto_merge = true,
            .background = true,
        });
        defer c.close();

        // Insert 24 docs across 3 flushed segments so background merge triggers.
        for (0..24) |i| {
            var buf: [160]u8 = undefined;
            const angle = @as(f32, @floatFromInt(i)) * 0.1;
            const doc = try std.fmt.bufPrint(&buf, "{{\"id\":\"d{d}\",\"title\":\"item {d}\",\"cat\":\"{s}\",\"emb\":[{d:.4},{d:.4},0.1,0.2]}}", .{
                i, i, if (i % 2 == 0) "even" else "odd", @cos(angle), @sin(angle),
            });
            try c.put(doc);
        }
        try c.commit();
        try c.flush();
        try c.settle();

        // Delete several docs and optimize to exercise deletion remapping in merge.zig vector path.
        for (0..6) |i| {
            var id_buf: [16]u8 = undefined;
            const id = try std.fmt.bufPrint(&id_buf, "d{d}", .{i});
            _ = try c.delete(id);
        }
        try c.commit();
        try c.optimize();
        try c.refresh();

        try std.testing.expectEqual(@as(usize, 1), c.stats().segments);
        try std.testing.expectEqual(@as(u64, 18), c.stats().documents);
    }

    // Reopen merged segment from disk and verify vector search & deleted exclusion.
    var reopened = try Collection.open(std.testing.allocator, std.testing.io, tmp.dir, "vecmerge", .{ .sync = false });
    defer reopened.close();
    try reopened.refresh();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Query near d10 (angle = 1.0 rad).
    const q = [_]f32{ @cos(@as(f32, 1.0)), @sin(@as(f32, 1.0)), 0.1, 0.2 };
    const res = try reopened.vectorFind(arena, "emb", &q, .{ .k = 5, .ef = 32 });
    try std.testing.expectEqual(@as(usize, 5), res.hits.len);
    try std.testing.expect(std.mem.indexOf(u8, res.hits[0].document, "\"id\":\"d10\"") != null);
    // Deleted doc d0 must not appear.
    const q0 = [_]f32{ 1.0, 0.0, 0.1, 0.2 };
    const res0 = try reopened.vectorFind(arena, "emb", &q0, .{ .k = 18, .ef = 32 });
    for (res0.hits) |h| {
        try std.testing.expect(std.mem.indexOf(u8, h.document, "\"id\":\"d0\"") == null);
    }
}

test "wave 5.1: cjk_bigrams persists across reopen, multi-segment phrases & BM25, NaN descending sort, owned docs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. cjk_bigrams persists across MANIFEST write & Collection.open.
    {
        var c = try Collection.create(std.testing.allocator, std.testing.io, tmp.dir, "cjk_persist", .{
            .id = "id",
            .fields = &.{"title"},
            .text = .{ .cjk_bigrams = true, .stem = .english },
        }, .{ .sync = false });
        defer c.close();
        try c.put("{\"id\":\"1\",\"title\":\"東京タワー\"}");
        try c.commit();
        try c.flush();
    }
    {
        var c = try Collection.open(std.testing.allocator, std.testing.io, tmp.dir, "cjk_persist", .{ .sync = false });
        defer c.close();
        try std.testing.expect(c.schema.text.cjk_bigrams);
        try std.testing.expectEqual(@import("stemmer.zig").Language.english, c.schema.text.stem);
        try c.put("{\"id\":\"2\",\"title\":\"東京駅\"}");
        try c.commit();
        try c.refresh();

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const res = try c.find(arena_state.allocator(), "東京", .{});
        try std.testing.expectEqual(@as(usize, 2), res.found);
    }

    // 2. Multi-segment counted quoted phrases, descending float NaN ordering, facet NaN stats,
    //    corpus-wide BM25 IDF, and documentOwned survival across optimize().
    {
        var c = try Collection.create(std.testing.allocator, std.testing.io, tmp.dir, "w51_multi", .{
            .id = "id",
            .fields = &.{"title"},
            .columns = &.{
                .{ .name = "cat", .kind = .keyword },
                .{ .name = "score", .kind = .float },
            },
        }, .{ .sync = false, .flush_docs = 2, .auto_merge = false });
        defer c.close();

        // Segment 1
        try c.put("{\"id\":\"a\",\"title\":\"new york city raretoken\",\"cat\":\"alpha\",\"score\":1.5}");
        try c.put("{\"id\":\"b\",\"title\":\"york new city\",\"cat\":\"beta\",\"score\":9.5}");
        try c.commit();
        try c.flush();
        // Segment 2
        try c.put("{\"id\":\"c\",\"title\":\"new york subway\",\"cat\":\"alpha\",\"score\":5.0}");
        try c.put("{\"id\":\"d\",\"title\":\"common common city\",\"cat\":\"gamma\"}");
        try c.commit();
        try c.flush();

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Counted multi-segment quoted phrase must match "new york" in both segments (a and c), NOT b ("york new").
        const phrase_res = try c.find(arena, "\"new york\"", .{ .count = true });
        try std.testing.expectEqual(@as(usize, 2), phrase_res.found);
        try std.testing.expectEqual(@as(usize, 2), phrase_res.hits.len);

        // Uncompressed stored documents & keyword facet slices must survive optimize() unmapping old segments!
        const owned_res = try c.find(arena, "city", .{
            .facets = &.{.{ .column = "cat", .limit = 10 }},
            .sort = &.{.{ .column = .{ .name = "score", .descending = true } }},
        });
        const got_a = (try c.get(arena, "a")).?;
        try c.optimize();
        try c.refresh();

        // Access previously returned slices AFTER old segments were unmapped by optimize().
        try std.testing.expect(std.mem.indexOf(u8, got_a, "\"id\":\"a\"") != null);
        try std.testing.expectEqual(@as(usize, 3), owned_res.hits.len);
        // Descending float sort: 9.5 (b), 1.5 (a), missing (d) last!
        try std.testing.expect(std.mem.indexOf(u8, owned_res.hits[0].document, "\"id\":\"b\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, owned_res.hits[1].document, "\"id\":\"a\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, owned_res.hits[2].document, "\"id\":\"d\"") != null);
        try std.testing.expectEqual(@as(usize, 3), owned_res.facets[0].values.len);
        for (owned_res.facets[0].values) |fv| {
            try std.testing.expect(fv.value.keyword.len > 0);
        }

        // BM25 multi-segment IDF-ordered drop_words: "raretoken city nomatchword" drops "nomatchword" & "city" before "raretoken".
        const bm25_res = try c.find(arena, "city raretoken zzznomatch", .{
            .search = .{ .bm25 = true, .drop_words = true },
        });
        try std.testing.expect(bm25_res.hits.len >= 1);
        try std.testing.expect(std.mem.indexOf(u8, bm25_res.hits[0].document, "\"id\":\"a\"") != null);
    }

    // 3. Whitespace-only text in hybridFind does not fabricate lexical ranks.
    {
        var c = try Collection.create(std.testing.allocator, std.testing.io, tmp.dir, "w51_hybrid", .{
            .id = "id",
            .fields = &.{"title"},
            .vectors = &.{.{ .name = "v", .dims = 2, .metric = .cosine }},
        }, .{ .sync = false });
        defer c.close();
        try c.put("{\"id\":\"1\",\"title\":\"hello\",\"v\":[1.0,0.0]}");
        try c.put("{\"id\":\"2\",\"title\":\"world\",\"v\":[0.0,1.0]}");
        try c.commit();
        try c.refresh();

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const hres = try c.hybridFind(arena_state.allocator(), "   !!!  ", "v", &.{ 1.0, 0.0 }, .{});
        try std.testing.expectEqual(@as(usize, 2), hres.hits.len);
        for (hres.hits) |h| {
            try std.testing.expect(h.lexical_rank == null);
            try std.testing.expect(h.vector_rank != null);
        }
    }
}

test "wave 8.1: boolean OR/-negation/field:term, wildcards, phrase slop, BM25F weights, explain, DBSF/minmax fusion, deleteByFilter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var c = try Collection.create(allocator, io, tmp.dir, "w81", .{
        .id = "id",
        .fields = &.{ "title", "body" },
        .columns = &.{.{ .name = "cat", .kind = .keyword }},
        .vectors = &.{.{ .name = "v", .dims = 2, .metric = .cosine }},
    }, .{ .sync = false });
    defer c.close();

    try c.put("{\"id\":\"1\",\"title\":\"New York Times\",\"body\":\"apple pie recipe\",\"cat\":\"news\",\"v\":[1.0,0.0]}");
    try c.put("{\"id\":\"2\",\"title\":\"New big York\",\"body\":\"apple cider drink\",\"cat\":\"food\",\"v\":[0.9,0.1]}");
    try c.put("{\"id\":\"3\",\"title\":\"Zig Language\",\"body\":\"systems programming database\",\"cat\":\"tech\",\"v\":[0.0,1.0]}");
    try c.put("{\"id\":\"4\",\"title\":\"Rust Book\",\"body\":\"new york guide systems\",\"cat\":\"tech\",\"v\":[0.1,0.9]}");
    try c.commit();
    try c.refresh();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // 1. Boolean -negation: `apple -pie` excludes doc 1 and matches doc 2.
    const neg = try c.find(a, "apple -pie", .{});
    try std.testing.expectEqual(@as(usize, 1), neg.hits.len);
    try std.testing.expect(std.mem.indexOf(u8, neg.hits[0].document, "\"id\":\"2\"") != null);

    // 2. Boolean OR: `zig OR rust` matches both doc 3 and doc 4.
    const or_res = try c.find(a, "zig OR rust", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 2), or_res.found);

    // 3. field:term scoping: `title:systems` matches 0, `body:systems` matches 2 (docs 3 and 4).
    const f_none = try c.find(a, "title:systems", .{});
    try std.testing.expectEqual(@as(usize, 0), f_none.hits.len);
    const f_body = try c.find(a, "body:systems", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 2), f_body.found);

    // 4. Wildcard query: `da*se` matches doc 3 ("database").
    const wc_res = try c.find(a, "da*se", .{});
    try std.testing.expectEqual(@as(usize, 1), wc_res.hits.len);
    try std.testing.expect(std.mem.indexOf(u8, wc_res.hits[0].document, "\"id\":\"3\"") != null);

    // 5. Phrase slop: `"new york"` matches docs 1 & 4; `"new york"~1` also matches doc 2 ("New big York")!
    const p0 = try c.find(a, "\"new york\"", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 2), p0.found);
    const p1 = try c.find(a, "\"new york\"~1", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 3), p1.found);

    // 6. BM25F field weights + explain diagnostics.
    const exp = (try c.explain(a, "systems", "3", .{ .bm25 = true, .field_weights = &.{ 5.0, 2.0 } })).?;
    try std.testing.expectEqual(@as(usize, 1), exp.words.len);
    try std.testing.expectEqualStrings("body", exp.words[0].field);
    try std.testing.expect(exp.bm25_total > 0);
    try std.testing.expectEqual(@as(usize, 1), exp.words[0].tf);

    // 7. Score-normalized hybrid fusion (linear_minmax & dbsf).
    const hm = try c.hybridFind(a, "systems", "v", &.{ 0.0, 1.0 }, .{ .fusion = .{ .alpha = 0.5, .method = .linear_minmax } });
    try std.testing.expect(hm.hits.len >= 2);
    try std.testing.expectEqualStrings("3", hm.hits[0].id);
    const hd = try c.hybridFind(a, "systems", "v", &.{ 0.0, 1.0 }, .{ .fusion = .{ .alpha = 0.5, .method = .dbsf } });
    try std.testing.expect(hd.hits.len >= 2);
    try std.testing.expectEqualStrings("3", hd.hits[0].id);

    // 8. deleteByFilter removes all tech docs atomically.
    const removed = try c.deleteByFilter(a, try filter_mod.parse(a, "cat = tech", null));
    try std.testing.expectEqual(@as(usize, 2), removed);
    const rem = try c.search(a, "", .{ .count = true });
    try std.testing.expectEqual(@as(usize, 2), rem.found);
}

test "a collection is written by one at a time, and one that is only read is left as it is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var live = try Collection.create(std.testing.allocator, io, tmp.dir, "live", .{ .fields = &.{"title"} }, .{ .sync = false });
    try live.put("{\"id\":\"1\",\"title\":\"one\"}");
    try live.flush();
    try live.put("{\"id\":\"2\",\"title\":\"two\"}");
    try live.commit();
    {
        defer live.close();
        // What a flush in the middle of its work looks like: a segment that no manifest names
        // yet, and a record that is not wholly in the log.
        var dir = try tmp.dir.openDir(io, "live", .{});
        defer dir.close(io);
        const coming = try dir.createFile(io, "99.zseg", .{});
        coming.close(io);
        var name_buf: [40]u8 = undefined;
        const log_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{live.wal_id});
        const log = try dir.openFile(io, log_name, .{ .mode = .read_write });
        defer log.close(io);
        const good = try log.length(io);
        try log.writePositionalAll(io, "half", good);

        try std.testing.expectError(error.CollectionInUse, Collection.open(std.testing.allocator, io, tmp.dir, "live", .{}));

        var seen = try Collection.openReadOnly(std.testing.allocator, io, tmp.dir, "live", .{});
        defer seen.close();
        try std.testing.expectEqual(@as(u64, 2), seen.stats().documents);
        try std.testing.expect((try seen.get(arena, "2")) != null);
        try std.testing.expectEqual(@as(usize, 1), (try seen.search(arena, "two", .{})).hits.len);
        try std.testing.expectError(error.ReadOnly, seen.put("{\"id\":\"3\",\"title\":\"three\"}"));
        try std.testing.expectError(error.ReadOnly, seen.delete("1"));
        try std.testing.expectError(error.ReadOnly, seen.commit());
        try std.testing.expectError(error.ReadOnly, seen.optimize());

        try dir.access(io, "99.zseg", .{});
        try std.testing.expectEqual(good + 4, try log.length(io));
        // One that has lost a file is said to have, and not waited for.
        try dir.rename("1.ids", dir, "gone", io);
        try std.testing.expectError(error.FileNotFound, Collection.openReadOnly(std.testing.allocator, io, tmp.dir, "live", .{}));
        try dir.rename("gone", dir, "1.ids", io);
    }

    // Once it is closed another may have it, and that one does clear away what is left over.
    var again = try Collection.open(std.testing.allocator, io, tmp.dir, "live", .{ .sync = false });
    defer again.close();
    try std.testing.expectEqual(@as(u64, 2), again.stats().documents);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "live/99.zseg", .{}));
}

const plain = Schema{ .id = "id", .fields = &.{"name"} };

fn putNumbered(collection: *Collection, from: usize, to: usize) !void {
    var buf: [80]u8 = undefined;
    for (from..to) |n| try collection.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"Street {d}\"}}", .{ n, n }));
    try collection.commit();
    try collection.refresh();
}

test "changes after a damaged place in the log are kept, and the log as it was" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false });
        defer collection.close();
        try putNumbered(&collection, 0, 10);
    }
    // One bit of the third document, and a last one that was not written to its end.
    const before = try tmp.dir.readFileAlloc(io, "c/wal-1.log", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(before);
    const hurt = std.mem.indexOf(u8, before, "Street 2").?;
    before[hurt] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "c/wal-1.log", .data = before[0 .. before.len - 3] });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        // One that only reads says so too, and changes nothing.
        var collection = try Collection.openReadOnly(std.testing.allocator, io, tmp.dir, "c", .{});
        defer collection.close();
        try std.testing.expect(collection.log_damage > 0);
        try std.testing.expectEqual(@as(usize, 8), collection.stats().documents);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "c/wal-1.log.damaged", .{}));
    }
    {
        var collection = try Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .sync = false });
        defer collection.close();
        try std.testing.expect(collection.log_damage > 0);
        try std.testing.expect(try collection.get(arena, "2") == null);
        try std.testing.expect(try collection.get(arena, "3") != null);
        try std.testing.expect(try collection.get(arena, "8") != null);
        try putNumbered(&collection, 20, 22);
    }
    const kept = try tmp.dir.readFileAlloc(io, "c/wal-1.log.damaged", arena, .unlimited);
    try std.testing.expectEqualSlices(u8, before[0 .. before.len - 3], kept);
    // From here on it is whole.
    var collection = try Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .sync = false });
    defer collection.close();
    try std.testing.expectEqual(@as(u64, 0), collection.log_damage);
    try std.testing.expectEqual(@as(usize, 10), collection.stats().documents);
}

test "a log cut in its first bytes is an empty one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false });
        collection.close();
    }
    for ([_][]const u8{ "", "ZWAL" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "c/wal-1.log", .data = text });
        var collection = try Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .sync = false });
        try std.testing.expectEqual(@as(usize, 0), collection.stats().documents);
        try putNumbered(&collection, 0, 1);
        collection.close();
        collection = try Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .sync = false });
        defer collection.close();
        try std.testing.expectEqual(@as(usize, 1), collection.stats().documents);
    }
}

test "a segment that is not what was written is told, by `check` and as it is opened" {
    const io = std.testing.io;
    for ([_][]const u8{ "zseg", "ids" }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false });
            defer collection.close();
            try putNumbered(&collection, 0, 300);
            try collection.flush();
            try putNumbered(&collection, 300, 600);
            try collection.optimize();
            try std.testing.expectEqual(@as(usize, 0), try collection.check());
        }
        var name_buf: [64]u8 = undefined;
        const id = id: {
            var collection = try Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .check = true });
            defer collection.close();
            break :id collection.disks.items[0].id;
        };
        const name = try std.fmt.bufPrint(&name_buf, "c/{d}.{s}", .{ id, kind });
        const bytes = try tmp.dir.readFileAlloc(io, name, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(bytes);
        bytes[bytes.len / 3] ^= 4;
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
        try std.testing.expectError(error.CorruptCollection, Collection.open(std.testing.allocator, io, tmp.dir, "c", .{ .check = true }));
    }
}

test "a reader between two pages misses nothing when what it read last is written again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |on_disk| {
        const name = if (on_disk) "disk" else "fresh";
        var collection = try Collection.create(std.testing.allocator, io, tmp.dir, name, plain, .{ .sync = false });
        defer collection.close();
        try putNumbered(&collection, 0, 100);
        if (on_disk) try collection.flush();
        const first = try collection.page(arena, null, 10, 1 << 20);
        // The last one read, one before it and one to come, and segments made and merged twice.
        try putNumbered(&collection, 9, 10);
        try putNumbered(&collection, 4, 5);
        _ = try collection.delete("30");
        try collection.commit();
        try collection.optimize();
        try putNumbered(&collection, 50, 51);
        try collection.optimize();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var cursor = first.next;
        while (cursor) |at| {
            const next = try collection.page(arena, at, 7, 1 << 20);
            for (next.documents) |one| try seen.put(arena, (try document.idOf(arena, collection.schema, one)).?, {});
            cursor = next.next;
        }
        for (10..100) |n| {
            const id = try std.fmt.allocPrint(arena, "{d}", .{n});
            try std.testing.expectEqual(n != 30, seen.contains(id));
        }
    }
}

test "segments of one size are merged as far as they fit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false, .flush_docs = 10, .merge_factor = 4, .max_merged_docs = 25, .background = false });
    defer collection.close();
    for (0..12) |n| {
        try putNumbered(&collection, n * 10, n * 10 + 10);
        try collection.flush();
    }
    // Four of ten do not fit in one of 25, but two do.
    try std.testing.expect(collection.stats().segments <= 8);
    try std.testing.expectEqual(@as(usize, 120), collection.stats().documents);
}

test "a batch with no room left takes only what replaces" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false });
    defer collection.close();
    var batch = collection.beginBatch();
    batch.room = 2;
    try batch.put("{\"id\":\"1\",\"name\":\"a\"}");
    try batch.put("{\"id\":\"1\",\"name\":\"b\"}");
    try batch.put("{\"id\":\"2\",\"name\":\"c\"}");
    try std.testing.expectError(error.QuotaExceeded, batch.put("{\"id\":\"3\",\"name\":\"d\"}"));
    try std.testing.expectError(error.QuotaExceeded, batch.putIfAbsent("3", "{\"id\":\"3\",\"name\":\"d\"}"));
    try batch.put("{\"id\":\"2\",\"name\":\"e\"}");
    // What is counted does not wait for the batch.
    _ = collection.stats();
    batch.end();
    try collection.commit();
    try std.testing.expectEqual(@as(usize, 2), collection.stats().documents);
}

test "a query is of so many alternatives and no more" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", plain, .{ .sync = false });
    defer collection.close();
    try putNumbered(&collection, 0, 3);
    try std.testing.expectEqual(@as(usize, 3), (try collection.find(arena, "1 OR street", .{})).found);
    var many: []const u8 = "b";
    for (0..100) |_| many = try std.mem.concat(arena, u8, &.{ many, " OR a" });
    try std.testing.expectError(error.TooComplex, collection.find(arena, many, .{}));
    try std.testing.expectError(error.TooComplex, collection.find(arena, &@as([max_query_bytes + 1]u8, @splat('a')), .{}));
}

test "vector pages are cut from one list, and hold to `only` and `without`" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Far from zero, where what tells them apart is small beside what they are.
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{ .id = "id", .fields = &.{"name"}, .vectors = &.{.{ .name = "e", .dims = 8, .metric = .l2, .quantization = .int8 }} }, .{ .sync = false });
    defer collection.close();
    var random = std.Random.DefaultPrng.init(7);
    var vectors: [900][8]f32 = undefined;
    for (&vectors, 0..) |*one, n| {
        for (one) |*x| x.* = 100 + random.random().floatNorm(f32) * 4;
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"x\",\"e\":{f}}}", .{ n, std.json.fmt(one.*, .{}) }));
        if (n == 450) try collection.flush();
    }
    try collection.commit();
    try collection.refresh();
    var found_self: usize = 0;
    for (0..40) |n| {
        const nearest = try collection.vectorFind(arena, "e", &vectors[n * 20], .{ .k = 10 });
        const want = try std.fmt.allocPrint(arena, "{d}", .{n * 20});
        for (nearest.hits) |hit| {
            if (std.mem.eql(u8, want, (try document.idOf(arena, collection.schema, hit.document)).?)) found_self += 1;
        }
    }
    try std.testing.expect(found_self >= 36);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (0..6) |page| {
        const one = try collection.vectorFind(arena, "e", &vectors[3], .{ .k = 10, .offset = page * 10 });
        for (one.hits) |hit| try std.testing.expect(!(try seen.getOrPut(arena, (try document.idOf(arena, collection.schema, hit.document)).?)).found_existing);
    }
    try std.testing.expectEqual(@as(u32, 60), seen.count());

    const only = try collection.vectorFind(arena, "e", &vectors[3], .{ .only = &.{ "5", "700", "none" } });
    try std.testing.expectEqual(@as(usize, 2), only.hits.len);
    const without = try collection.vectorFind(arena, "e", &vectors[3], .{ .without = &.{"3"} });
    for (without.hits) |hit| try std.testing.expect(!std.mem.eql(u8, "3", (try document.idOf(arena, collection.schema, hit.document)).?));
}

test "a file read in parts has the sum it had when read at once, and is all there after" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lengths = [_]usize{ 1, 47, 4096, let_go_bytes - 1, let_go_bytes, let_go_bytes + 1, 2 * let_go_bytes + 12_345 };
    const bytes = try std.testing.allocator.alloc(u8, lengths[lengths.len - 1]);
    defer std.testing.allocator.free(bytes);
    var random = std.Random.DefaultPrng.init(7);
    random.random().bytes(bytes);
    for (lengths) |len| {
        try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = bytes[0..len] });
        const file = try tmp.dir.openFile(io, "one", .{});
        defer file.close(io);
        var map = try file.createMemoryMap(io, .{ .len = len, .protection = .{ .read = true }, .populate = false });
        defer map.destroy(io);
        const whole = std.hash.Wyhash.hash(3, bytes[0..len]);
        for (0..2) |_| try std.testing.expectEqual(whole, hashMapped(3, &map));
        try std.testing.expect(std.mem.eql(u8, bytes[0..len], map.memory));
    }
}

test "a query finds the same in one segment and in several" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = Schema{ .id = "id", .fields = &.{ "title", "body" }, .columns = &.{ .{ .name = "sizes", .kind = .keyword }, .{ .name = "at", .kind = .geo }, .{ .name = "n", .kind = .int } } };
    const documents = [_][]const u8{
        "{\"id\":\"1\",\"title\":\"red shoes\",\"body\":\"new york city\",\"sizes\":[7,10],\"n\":1,\"at\":[55,-170]}",
        "{\"id\":\"2\",\"title\":\"blue shoes\",\"body\":\"york new\",\"sizes\":[9.5],\"n\":2,\"at\":[55,20]}",
        "{\"id\":\"3\",\"title\":\"red \u{2764}\u{FE0F} hat\",\"body\":\"street\",\"sizes\":[12],\"n\":3,\"at\":[-20,175]}",
        "{\"id\":\"4\",\"title\":\"streat map\",\"body\":\"pizza \u{1F355}\u{FE0F}\",\"n\":4,\"at\":[-20,-175]}",
        "{\"id\":\"5\",\"title\":\"\u{0645}\u{062D}\u{0640}\u{0640}\u{0645}\u{062F}\",\"body\":\"none\",\"sizes\":[],\"n\":5}",
    };
    const Case = struct { q: []const u8 = "", filter: []const u8 = "", want: []const []const u8 };
    const cases = [_]Case{
        .{ .q = "shoes -\"new york\"", .want = &.{"2"} },
        .{ .q = "red -hat", .want = &.{"1"} },
        .{ .filter = "number(sizes) >= 10", .want = &.{ "1", "3" } },
        .{ .filter = "number(sizes, 9, 11)", .want = &.{ "1", "2" } },
        .{ .filter = "NOT number(sizes) < 8", .want = &.{ "2", "3", "4", "5" } },
        .{ .filter = "id IN [\"1\", \"4\", \"no\"] AND n > 1", .want = &.{"4"} },
        .{ .filter = "id != \"1\"", .want = &.{ "2", "3", "4", "5" } },
        // The same place, by either name for its longitude.
        .{ .filter = "geo_radius(at, 55, -170, 1000)", .want = &.{"1"} },
        .{ .filter = "geo_radius(at, 55, 190, 1000)", .want = &.{"1"} },
        .{ .filter = "geo_radius(at, 55, 380, 1000)", .want = &.{"2"} },
        .{ .filter = "geo_polygon(at, -30, 170, 0, 170, 0, 190, -30, 190)", .want = &.{ "3", "4" } },
        .{ .filter = "geo_polygon(at, -30, -190, 0, -190, 0, -170, -30, -170)", .want = &.{ "3", "4" } },
        // How a sign is drawn is no word that others have too.
        .{ .q = "\u{2764}\u{FE0F} hat", .want = &.{"3"} },
        .{ .q = "\u{0645}\u{062D}\u{0645}\u{062F}", .want = &.{"5"} },
    };
    for ([_][]const u8{ "one", "each", "none" }) |how| {
        var collection = try Collection.create(std.testing.allocator, io, tmp.dir, how, schema, .{ .sync = false, .auto_merge = false });
        defer collection.close();
        for (documents) |one| {
            try collection.put(one);
            if (how[0] == 'e') try collection.flush();
        }
        try collection.commit();
        if (how[0] == 'o') try collection.optimize();
        try collection.refresh();
        for (cases) |case| {
            var trouble: usize = 0;
            const result = try collection.find(arena, case.q, .{
                .filter = if (case.filter.len > 0) try filter_mod.parse(arena, case.filter, &trouble) else null,
                .search = .{ .drop_words = false },
                .limit = 10,
            });
            var got: std.ArrayList([]const u8) = .empty;
            for (result.hits) |hit| try got.append(arena, (try document.idOf(arena, schema, hit.document)).?);
            std.sort.pdq([]const u8, got.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            errdefer std.debug.print("{s}: {s} | {s}: {d} found\n", .{ how, case.q, case.filter, got.items.len });
            try std.testing.expectEqual(case.want.len, got.items.len);
            for (case.want, got.items) |want, id| try std.testing.expectEqualStrings(want, id);
            try std.testing.expectEqual(case.want.len, result.found);
        }
        var trouble: usize = 0;
        try std.testing.expectError(error.InvalidFilter, filter_mod.parse(arena, "geo_radius(at, 95, 0, 10)", &trouble));
    }
}

test "a page and a count that may stop are the same in one segment and in several" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(31);
    const random = prng.random();
    const schema = Schema{ .id = "id", .fields = &.{ "name", "town" }, .columns = &.{ .{ .name = "n", .kind = .int }, .{ .name = "at", .kind = .geo } } };
    var several = try Collection.create(std.testing.allocator, io, tmp.dir, "several", schema, .{ .sync = false, .auto_merge = false });
    defer several.close();
    var one = try Collection.create(std.testing.allocator, io, tmp.dir, "one", schema, .{ .sync = false, .auto_merge = false });
    defer one.close();
    const words = [_][]const u8{ "rue", "ruelle", "main", "road", "street" };
    for (0..420) |i| {
        // Some are put again later, and are gone where they were.
        const id = if (i % 7 == 6) random.uintLessThan(usize, i) else i;
        const line = try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"{s} {s}\",\"town\":\"{s}\",\"n\":{d},\"at\":[{d},{d}]}}", .{ id, words[random.uintLessThan(usize, 5)], words[random.uintLessThan(usize, 5)], words[random.uintLessThan(usize, 5)], random.uintLessThan(u8, 20), random.uintLessThan(u8, 80), random.uintLessThan(u8, 170) });
        try several.put(line);
        try one.put(line);
        if (i % 70 == 69) try several.flush();
    }
    for ([_]*Collection{ &several, &one }) |collection| {
        try collection.commit();
        if (collection == &one) try collection.optimize();
        try collection.refresh();
    }
    const by_n = query.SortBy{ .column = .{ .name = "n", .descending = true } };
    const near = query.SortBy{ .distance = .{ .column = "at", .from = .{ 40, 80 } } };
    const orders = [_][]const query.SortBy{ &.{}, &.{ .{ .relevance_by = 3 }, by_n, .relevance }, &.{ .{ .relevance_by = 1 }, near, by_n, .relevance }, &.{ .relevance, by_n }, &.{by_n}, &.{near} };
    for (orders) |sort| for ([_][]const u8{ "rue", "ru", "rue main", "stret", "road mian", "" }) |text| for ([_]usize{ 0, 4 }) |offset| {
        const options = query.Options{ .sort = sort, .offset = offset, .limit = 9, .count = true };
        const want = try one.find(arena, text, options);
        for ([_]usize{ std.math.maxInt(usize), 200, 25, 1 }) |most| {
            var with = options;
            with.count_up_to = most;
            const got = try several.find(arena, text, with);
            errdefer std.debug.print("'{s}' by {d} sorts from {d} up to {d}\n", .{ text, sort.len, offset, most });
            try std.testing.expectEqual(@min(want.found, most), @min(got.found, most));
            try std.testing.expect(got.found <= want.found);
            try std.testing.expectEqual(want.hits.len, got.hits.len);
            for (want.hits, got.hits) |x, y| try std.testing.expectEqualStrings((try document.idOf(arena, schema, x.document)).?, (try document.idOf(arena, schema, y.document)).?);
        }
    };
}

test "the second page is of the same list as the first, whatever the typo threshold" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{ .id = "id", .fields = &.{"name"}, .columns = &.{.{ .name = "n", .kind = .int }} }, .{ .sync = false, .auto_merge = false });
    defer collection.close();
    // First in two segments, then in one.
    for (0..10) |n| {
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"{s}\",\"n\":{d}}}", .{ n, if (n % 2 == 0) "street" else "streat", n }));
        if (n == 6) try collection.flush();
    }
    try collection.commit();
    try collection.refresh();
    for (0..8) |at| {
        if (at == 4) try collection.optimize();
        const page = at % 4;
        const result = try collection.find(arena, "street", .{ .search = .{ .typos_below = 8 }, .sort = &.{.{ .column = .{ .name = "n" } }}, .count = true, .offset = page * 3, .limit = 3 });
        try std.testing.expectEqual(@as(usize, 10), result.found);
        for (result.hits, page * 3..) |hit, n| try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{n}), (try document.idOf(arena, collection.schema, hit.document)).?);
    }
}

test "a sort by distance is from a place there is, by either name for its longitude" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{ .id = "id", .fields = &.{"name"}, .columns = &.{.{ .name = "at", .kind = .geo }} }, .{ .sync = false });
    defer collection.close();
    var random = std.Random.DefaultPrng.init(3);
    for (0..1500) |n| try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"x\",\"at\":[{d},{d}]}}", .{ n, random.random().float(f64) * 180 - 90, random.random().float(f64) * 360 - 180 }));
    try collection.commit();
    for (0..2) |round| {
        if (round == 1) try collection.optimize();
        try collection.refresh();
        for ([_][2]f64{ .{ 55, 12 }, .{ -89.9, 179.9 }, .{ 90, -180 } }) |from| {
            var first: ?[]const u8 = null;
            for ([_]f64{ 0, 360, -720, 3.6e12 }) |turn| {
                for ([_]bool{ false, true }) |facets| {
                    const result = try collection.find(arena, "", .{ .sort = &.{.{ .distance = .{ .column = "at", .from = .{ from[0], from[1] + turn } } }}, .limit = 5, .count = facets });
                    if (first) |want| try std.testing.expectEqualStrings(want, result.hits[0].document) else first = result.hits[0].document;
                }
            }
        }
        for ([_][2]f64{ .{ 1e300, 5 }, .{ 55, 1e999 }, .{ std.math.nan(f64), 5 }, .{ 200, 5 }, .{ 5, std.math.nan(f64) } }) |from| {
            try std.testing.expectError(error.InvalidSort, collection.find(arena, "", .{ .sort = &.{.{ .distance = .{ .column = "at", .from = from } }} }));
        }
        // So far off that the place is nowhere in particular, and still an answer.
        _ = try collection.find(arena, "", .{ .sort = &.{.{ .distance = .{ .column = "at", .from = .{ 55, 1e300 } } }} });
    }
}

test "whoever reads is let in while a batch goes on" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{ .id = "id", .fields = &.{"name"} }, .{ .sync = false });
    defer collection.close();
    try collection.put("{\"id\":\"first\",\"name\":\"main street\"}");
    try collection.commit();
    try collection.refresh();

    const Reader = struct {
        collection: *Collection,
        asked: std.atomic.Value(bool) = .init(false),
        found: std.atomic.Value(u32) = .init(0),

        fn read(self: *@This()) void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            self.asked.store(true, .release);
            const result = self.collection.find(arena_state.allocator(), "street", .{}) catch return;
            self.found.store(@intCast(1 + result.hits.len), .release);
        }
    };
    var reader = Reader{ .collection = &collection };
    var batch = collection.beginBatch();
    defer batch.end();
    try batch.put("{\"id\":\"0\",\"name\":\"other street\"}");
    try std.testing.expect(batch.locked);
    const thread = try std.Thread.spawn(.{}, Reader.read, .{&reader});
    defer thread.join();
    // The batch never ends by itself: without room made for it the search would not be done.
    var buf: [64]u8 = undefined;
    var n: usize = 1;
    while (reader.found.load(.acquire) == 0) : (n += 1) {
        try std.testing.expect(n < 20_000_000);
        try batch.put(try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\",\"name\":\"other street\"}}", .{n % 1000}));
    }
    // It saw what was shown last, and nothing of the batch.
    try std.testing.expectEqual(@as(u32, 2), reader.found.load(.acquire));
}

test "vector and hybrid searches count values and group what they find" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{
        .id = "id",
        .fields = &.{"name"},
        .columns = &.{ .{ .name = "kind", .kind = .keyword }, .{ .name = "n", .kind = .int }, .{ .name = "at", .kind = .geo } },
        .vectors = &.{.{ .name = "e", .dims = 2, .metric = .l2, .quantization = .f32 }},
    }, .{ .sync = false, .auto_merge = false });
    defer collection.close();
    // In no document yet: what makes no sense is refused all the same.
    try std.testing.expectError(error.UnknownColumn, collection.find(arena, "", .{ .facets = &.{.{ .column = "none" }} }));
    try std.testing.expectError(error.UnknownColumn, collection.find(arena, "", .{ .group_by = "none" }));
    try std.testing.expectError(error.UnknownColumn, collection.find(arena, "", .{ .sort = &.{.{ .column = .{ .name = "none" } }} }));
    try std.testing.expectError(error.UnknownColumn, collection.vectorFind(arena, "none", &.{ 1, 1 }, .{}));
    try std.testing.expectError(error.DimensionMismatch, collection.vectorFind(arena, "e", &.{ 1, 1, 1 }, .{}));
    try std.testing.expectError(error.DimensionMismatch, collection.hybridFind(arena, "a", "e", &.{1}, .{}));
    try std.testing.expectEqual(@as(usize, 1), (try collection.find(arena, "", .{ .facets = &.{.{ .column = "kind" }} })).facets.len);

    for (0..40) |n| {
        if (n == 15 or n == 30) try collection.flush();
        // Two of three kinds in turn, and every fifth of none.
        const kind = if (n % 5 == 4) "" else if (n % 2 == 0) ",\"kind\":\"even\"" else ",\"kind\":\"odd\"";
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"street {d}\"{s},\"n\":{d},\"e\":[{d},0]}}", .{ n, n, kind, n % 3, n }));
    }
    try collection.commit();
    try collection.refresh();

    // The nearest to 0 are 0, 1, 2 and so on, whatever segment they are in.
    const near = try collection.vectorFind(arena, "e", &.{ 0, 0 }, .{ .k = 3, .max_distance = 81.5, .facets = &.{.{ .column = "kind" }}, .group_by_fields = &.{"kind"}, .group_limit = 2 });
    try std.testing.expectEqual(@as(usize, 10), near.found);
    try std.testing.expectEqual(@as(usize, 2), near.facets[0].values.len);
    for (near.facets[0].values) |value| try std.testing.expectEqual(@as(u64, 4), value.count);
    // Even, odd, and 4 and 9 each by itself.
    try std.testing.expectEqual(@as(usize, 4), near.found_groups);
    try std.testing.expectEqual(@as(usize, 3), near.groups.len);
    try std.testing.expectEqual(@as(usize, 4), near.groups[0].total);
    for ([_][]const u8{ "0", "2", "1", "3", "4" }, near.hits) |want, hit| try std.testing.expectEqualStrings(want, (try document.idOf(arena, collection.schema, hit.document)).?);
    const next = try collection.vectorFind(arena, "e", &.{ 0, 0 }, .{ .k = 3, .offset = 3, .max_distance = 81.5, .group_by_fields = &.{"kind"}, .group_limit = 2 });
    try std.testing.expectEqual(@as(usize, 1), next.groups.len);
    try std.testing.expectEqualStrings("9", (try document.idOf(arena, collection.schema, next.hits[0].document)).?);
    const two = try collection.vectorFind(arena, "e", &.{ 0, 0 }, .{ .k = 50, .group_by_fields = &.{ "kind", "n" }, .group_limit = 1 });
    try std.testing.expect(two.found_groups > 6);
    try std.testing.expectError(error.WrongType, collection.vectorFind(arena, "e", &.{ 0, 0 }, .{ .group_by_fields = &.{"at"} }));
    try std.testing.expectError(error.UnknownColumn, collection.vectorFind(arena, "e", &.{ 0, 0 }, .{ .facets = &.{.{ .column = "none" }} }));

    const both = try collection.hybridFind(arena, "street", "e", &.{ 0, 0 }, .{ .query = .{ .limit = 2, .facets = &.{ .{ .column = "kind" }, .{ .column = "n" } }, .group_by = "kind", .group_limit = 3 } });
    try std.testing.expectEqual(@as(usize, 40), both.found);
    try std.testing.expectEqual(@as(usize, 2), both.groups.len);
    try std.testing.expectEqual(@as(usize, 6), both.hits.len);
    var counted: u64 = 0;
    for (both.facets[0].values) |value| counted += value.count;
    try std.testing.expectEqual(@as(u64, 32), counted);
    try std.testing.expectEqual(@as(usize, 3), both.facets[1].values.len);
}

test "pages of a hybrid search hold every document once, and rarity does not depend on segments" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = document.Schema{
        .id = "id",
        .fields = &.{ "name", "body" },
        .vectors = &.{.{ .name = "e", .dims = 2, .metric = .l2, .quantization = .f32 }},
    };
    var apart = try Collection.create(std.testing.allocator, io, tmp.dir, "apart", schema, .{ .sync = false, .auto_merge = false });
    defer apart.close();
    var whole = try Collection.create(std.testing.allocator, io, tmp.dir, "whole", schema, .{ .sync = false, .auto_merge = false });
    defer whole.close();
    const count = 400;
    for (0..count) |n| {
        if (n % 90 == 89) try apart.flush();
        // Near by vector is far by words: how the two are weighed changes with every depth.
        const json = try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"red {s}\",\"body\":\"{s} {s}\",\"e\":[{d},0]}}", .{
            n, if (n % 7 == 0) "street" else "road", if (n % 11 == 0) "lamp" else "tree", if (n < 90) "street" else "house", (n * 37) % count,
        });
        try apart.put(json);
        try whole.put(json);
    }
    inline for (.{ &apart, &whole }) |one| {
        try one.commit();
        try one.refresh();
    }
    try whole.flush();

    for ([_]vector.FusionMethod{ .rrf, .linear_minmax, .dbsf }) |method| {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var offset: usize = 0;
        while (offset < count) : (offset += 30) {
            const got = try apart.hybridFind(arena, "red", "e", &.{ 0, 0 }, .{ .candidates = 40, .fusion = .{ .method = method }, .query = .{ .limit = 30, .offset = offset } });
            try std.testing.expectEqual(@min(30, count - offset), got.hits.len);
            for (got.hits) |hit| try std.testing.expect(!(try seen.getOrPut(arena, hit.id)).found_existing);
        }
        try std.testing.expectEqual(@as(usize, count), seen.count());
    }

    for ([_][]const u8{ "red street lamp", "street", "tre", "lamp road" }) |text| {
        for ([_][]const u8{ "0", "77", "154", "300" }) |id| {
            const a = try apart.explain(arena, text, id, .{ .bm25 = true });
            const b = try whole.explain(arena, text, id, .{ .bm25 = true });
            try std.testing.expectEqual(b == null, a == null);
            if (a) |one| try std.testing.expectApproxEqAbs(b.?.bm25_total, one.bm25_total, 0.0001);
        }
        const a = try apart.find(arena, text, .{ .limit = 50, .search = .{ .bm25 = true } });
        const b = try whole.find(arena, text, .{ .limit = 50, .search = .{ .bm25 = true } });
        for (a.hits, b.hits) |x, y| try std.testing.expectEqualStrings(y.document, x.document);
    }
}

test "an order by which filter a document passes, and the ones without a value first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collection = try Collection.create(std.testing.allocator, io, tmp.dir, "c", .{
        .id = "id",
        .fields = &.{"name"},
        .columns = &.{ .{ .name = "kind", .kind = .keyword }, .{ .name = "n", .kind = .int } },
    }, .{ .sync = false, .auto_merge = false });
    defer collection.close();
    for (0..12) |n| {
        if (n == 5 or n == 9) try collection.flush();
        const number = if (n % 4 == 3) "" else try std.fmt.allocPrint(arena, ",\"n\":{d}", .{20 - n});
        try collection.put(try std.fmt.allocPrint(arena, "{{\"id\":\"{d}\",\"name\":\"lamp\",\"kind\":\"{s}\"{s}}}", .{ n, ([_][]const u8{ "a", "b", "c" })[n % 3], number }));
    }
    try collection.commit();
    try collection.refresh();
    const by_kind = query.SortBy{ .cases = .{ .descending = true, .list = &.{
        .{ .when = try filter_mod.parse(arena, "kind = b", null), .number = 5 },
        .{ .when = try filter_mod.parse(arena, "kind = c OR kind = b", null), .number = 2 },
    } } };
    const by_n = query.SortBy{ .column = .{ .name = "n" } };
    const first = try query.SortBy.missingFirst(arena, "n");
    for ([_][]const u8{ "", "lamp" }) |text| {
        for ([_]struct { []const query.SortBy, []const []const u8 }{
            .{ &.{by_kind}, &.{ "1", "4", "7", "10", "2", "5", "8", "11", "0", "3", "6", "9" } },
            .{ &.{ by_kind, by_n }, &.{ "10", "4", "1", "7", "8", "5", "2", "11", "9", "6", "0", "3" } },
            .{ &.{ first, by_n }, &.{ "3", "7", "11", "10", "9", "8", "6", "5", "4", "2", "1", "0" } },
        }) |case| {
            for (1..13) |limit| {
                const got = try collection.find(arena, text, .{ .sort = case[0], .limit = limit });
                try std.testing.expectEqual(limit, got.hits.len);
                for (got.hits, case[1][0..limit]) |hit, want| try std.testing.expectEqualStrings(want, (try document.idOf(arena, collection.schema, hit.document)).?);
            }
        }
        try std.testing.expectError(error.UnknownColumn, collection.find(arena, text, .{ .sort = &.{try query.SortBy.missingFirst(arena, "none")} }));
    }
}
