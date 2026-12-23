//! Builds one segment from any number of documents in a bounded amount of memory.
//!
//! A `segment.Builder` holds every posting until the last document is in, so what it needs
//! grows with the index. Here it is kept within `Options.memory`. When it gets there it is written out as a part, a segment file of its own beside the one asked for, and
//! begun again; at the end the parts are merged. A merge that packs stored documents again
//! writes byte for byte what one builder given all the documents would (see `merge`), so the
//! limit changes how a segment is made and never what is in it.
//!
//! What is not bounded: the merge keeps one column, and one word's posting list, in memory at
//! a time. And vectors, one field at a time: their graph can only be built with all of them in
//! memory. Building one for each part would be work thrown away, so a part has only the vectors
//! and the merge makes the graph.
//!
//! The segment appears under its name only once it is whole. Until then there are only parts,
//! which are removed when done or on an error.
const std = @import("std");
const segment = @import("segment.zig");
const merge = @import("merge.zig");
const document = @import("document.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// Bytes to stay within, or thereabouts. A part is written out when it has taken half of
    /// them: writing it takes about as much again.
    memory: usize = 512 * 1024 * 1024,
    /// As the fields of the same names in `segment.Builder`.
    pair_min_docs: u32 = (merge.Options{}).pair_min_docs,
    store_block: u32 = (merge.Options{}).store_block,
};

pub const Bulk = struct {
    allocator: Allocator,
    io: Io,
    dir: Io.Dir,
    /// The segment's file, in `dir`. Borrowed, as is `schema`.
    name: []const u8,
    schema: document.Schema,
    options: Options,
    /// The memory of the part being built, or of the merge.
    pages: Pages = .{},
    open: ?Part = null,
    /// Parts written and closed.
    parts: u32 = 0,
    docs: u64 = 0,

    const Part = struct {
        file: Io.File,
        buffer: []u8,
        writer: Io.File.Writer,
        builder: segment.Builder,
    };

    /// `self` must stay where it is until `deinit`.
    pub fn init(self: *Bulk, allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, schema: document.Schema, options: Options) !void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .name = name,
            .schema = schema,
            .options = options,
        };
        // Parts of a run that was killed.
        var left: u32 = 0;
        while (true) : (left += 1) {
            var buf: NameBuf = undefined;
            dir.deleteFile(io, try self.partName(&buf, left)) catch break;
        }
        try self.begin();
    }

    pub fn deinit(self: *Bulk) void {
        const unfinished = self.open != null;
        self.close();
        for (0..self.parts + @intFromBool(unfinished)) |part| self.removePart(@intCast(part));
        self.* = undefined;
    }

    /// Adds a document, as `segment.Builder.addFull`.
    pub fn add(self: *Bulk, stored: []const u8, read: document.Read) !void {
        const part = &self.open.?;
        if (self.pages.taken >= self.options.memory / 2 and part.builder.count() > 0) {
            try self.finishPart();
            try self.begin();
        }
        _ = try self.open.?.builder.addFull(stored, read.values, read.column_values, read.vector_values);
        self.docs += 1;
    }

    /// Writes the segment under its name and returns its size in bytes.
    pub fn finish(self: *Bulk) !u64 {
        // The only part is the segment itself.
        if (self.parts == 0) try self.open.?.builder.connectVectors();
        try self.finishPart();
        var buf: NameBuf = undefined;
        if (self.parts == 1) {
            const only = try self.partName(&buf, 0);
            const size = (try self.dir.statFile(self.io, only, .{})).size;
            try self.dir.rename(only, self.dir, self.name, self.io);
            self.parts = 0;
            return size;
        }
        // The next part's name, so that it is removed like one if this fails.
        const whole = self.parts;
        self.parts += 1;
        const size = try self.mergeInto(try self.partName(&buf, whole), whole);
        try self.dir.rename(try self.partName(&buf, whole), self.dir, self.name, self.io);
        return size;
    }

    fn mergeInto(self: *Bulk, into: []const u8, count: u32) !u64 {
        defer self.pages.release();
        const allocator = self.pages.allocator();
        const io = self.io;
        const mapped = try allocator.alloc(Mapped, count);
        defer allocator.free(mapped);
        var opened: usize = 0;
        defer for (mapped[0..opened]) |*one| one.deinit(allocator, io);
        const sources = try allocator.alloc(merge.Source, count);
        defer allocator.free(sources);
        for (mapped, sources, 0..) |*one, *source, part| {
            var buf: NameBuf = undefined;
            one.* = try Mapped.init(allocator, io, self.dir, try self.partName(&buf, @intCast(part)));
            opened += 1;
            source.* = .{ .segment = &one.segment };
        }
        const maps = try merge.remaps(allocator, sources);
        defer merge.freeRemaps(allocator, maps, maps);

        const file = try self.dir.createFile(io, into, .{});
        defer file.close(io);
        const buffer = try allocator.alloc(u8, buffer_len);
        defer allocator.free(buffer);
        var writer = file.writer(io, buffer);
        const size = try merge.merge(allocator, sources, maps, &writer.interface, .{
            .pair_min_docs = self.options.pair_min_docs,
            .store_block = self.options.store_block,
        });
        try writer.interface.flush();
        return size;
    }

    fn begin(self: *Bulk) !void {
        var buf: NameBuf = undefined;
        const name = try self.partName(&buf, self.parts);
        const file = try self.dir.createFile(self.io, name, .{});
        errdefer {
            file.close(self.io);
            self.dir.deleteFile(self.io, name) catch {};
        }
        errdefer self.pages.release();
        const buffer = try self.allocator.alloc(u8, buffer_len);
        errdefer self.allocator.free(buffer);
        // The builder keeps a pointer to the writer, so both are made where they will stay.
        self.open = .{ .file = file, .buffer = buffer, .writer = file.writer(self.io, buffer), .builder = undefined };
        errdefer self.open = null;
        const part = &self.open.?;
        part.builder = try segment.Builder.initTo(self.pages.allocator(), self.schema.fields, self.schema.text, &part.writer.interface);
        errdefer part.builder.deinit();
        part.builder.pair_min_docs = self.options.pair_min_docs;
        part.builder.store_block = self.options.store_block;
        part.builder.pair_memory = self.options.memory / 8;
        try part.builder.setColumns(self.schema.columns);
        try part.builder.setVectors(self.schema.vectors);
        part.builder.deferVectors();
    }

    fn finishPart(self: *Bulk) !void {
        const part = &self.open.?;
        _ = try part.builder.finishTo();
        try part.writer.interface.flush();
        self.close();
        self.parts += 1;
    }

    fn close(self: *Bulk) void {
        const part = if (self.open) |*it| it else return;
        part.builder.deinit();
        self.pages.release();
        part.file.close(self.io);
        self.allocator.free(part.buffer);
        self.open = null;
    }

    const buffer_len = 256 * 1024;
    const NameBuf = [Io.Dir.max_path_bytes + 16]u8;

    fn partName(self: *const Bulk, buf: *NameBuf, part: u32) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}.part-{d}", .{ self.name, part }) catch error.NameTooLong;
    }

    fn removePart(self: *Bulk, part: u32) void {
        var buf: NameBuf = undefined;
        self.dir.deleteFile(self.io, self.partName(&buf, part) catch return) catch {};
    }
};

const Mapped = struct {
    file: Io.File,
    map: Io.File.MemoryMap,
    segment: segment.Segment,

    fn init(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8) !Mapped {
        const file = try dir.openFile(io, name, .{});
        errdefer file.close(io);
        var map = try file.createMemoryMap(io, .{ .len = @intCast(try file.length(io)), .protection = .{ .read = true }, .populate = false });
        errdefer map.destroy(io);
        return .{ .file = file, .map = map, .segment = try segment.Segment.init(allocator, map.memory) };
    }

    fn deinit(self: *Mapped, allocator: Allocator, io: Io) void {
        self.segment.deinit(allocator);
        self.map.destroy(io);
        self.file.close(io);
    }
};

/// The memory of one part. It comes from the system in pages and goes back as pages when the
/// part is done: a general allocator would keep much of what was freed, a little more with
/// every part. And so what is counted is what is really taken, not what was asked for.
///
/// Small allocations are cut from slabs by powers of two, and one freed waits in the list of
/// its size to be used again. Large ones have pages of their own. For one thread.
const Pages = struct {
    slabs: std.ArrayList([]align(slab_align) u8) = .empty,
    /// What is left of the newest slab.
    rest: []u8 = &.{},
    freed: [classes]?*Free = @splat(null),
    /// Bytes taken from the system.
    taken: usize = 0,
    /// Large allocations not yet given back.
    large: usize = 0,

    const Free = struct { next: ?*Free };
    const system = std.heap.page_allocator;
    const slab_len = 256 * 1024;
    const slab_align = std.heap.page_size_min;
    const least = 16;
    const most_small = 32 * 1024;
    const classes = std.math.log2(most_small) - std.math.log2(least) + 1;

    fn allocator(self: *Pages) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Gives everything back. Nothing allocated here may be used again.
    fn release(self: *Pages) void {
        std.debug.assert(self.large == 0);
        for (self.slabs.items) |slab| system.free(slab);
        self.slabs.deinit(system);
        self.* = .{};
    }

    /// The size a small allocation gets, or null for a large one.
    fn sizeOf(len: usize, alignment: std.mem.Alignment) ?usize {
        const wanted = @max(len, alignment.toByteUnits(), least);
        return if (wanted > most_small) null else std.math.ceilPowerOfTwoAssert(usize, wanted);
    }

    fn classOf(size: usize) usize {
        return std.math.log2(size) - std.math.log2(least);
    }

    fn whole(len: usize) usize {
        return std.mem.alignForward(usize, len, std.heap.pageSize());
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, from: usize) ?[*]u8 {
        const self: *Pages = @ptrCast(@alignCast(context));
        const size = sizeOf(len, alignment) orelse {
            const made = system.rawAlloc(len, alignment, from) orelse return null;
            self.taken += whole(len);
            self.large += 1;
            return made;
        };
        const first = &self.freed[classOf(size)];
        if (first.*) |slot| {
            first.* = slot.next;
            return @ptrCast(slot);
        }
        // Slots of a size are at multiples of it, which is what aligns them.
        var skip = std.mem.alignPointerOffset(self.rest.ptr, size) orelse return null;
        if (self.rest.len < skip + size) {
            self.slabs.ensureUnusedCapacity(system, 1) catch return null;
            const slab = system.alignedAlloc(u8, .fromByteUnits(slab_align), slab_len) catch return null;
            self.slabs.appendAssumeCapacity(slab);
            self.taken += slab_len;
            self.rest = slab;
            skip = std.mem.alignPointerOffset(self.rest.ptr, size) orelse return null;
        }
        const slot = self.rest[skip..][0..size];
        self.rest = self.rest[skip + size ..];
        return slot.ptr;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, from: usize) bool {
        const self: *Pages = @ptrCast(@alignCast(context));
        const old = sizeOf(memory.len, alignment);
        const new = sizeOf(len, alignment);
        if (old != null or new != null) return old == new;
        if (!system.rawResize(memory, alignment, len, from)) return false;
        self.taken = self.taken - whole(memory.len) + whole(len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, from: usize) ?[*]u8 {
        const self: *Pages = @ptrCast(@alignCast(context));
        const old = sizeOf(memory.len, alignment);
        const new = sizeOf(len, alignment);
        if (old != null or new != null) return if (old == new) memory.ptr else null;
        const moved = system.rawRemap(memory, alignment, len, from) orelse return null;
        self.taken = self.taken - whole(memory.len) + whole(len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, from: usize) void {
        const self: *Pages = @ptrCast(@alignCast(context));
        const size = sizeOf(memory.len, alignment) orelse {
            system.rawFree(memory, alignment, from);
            self.taken -= whole(memory.len);
            self.large -= 1;
            return;
        };
        const slot: *Free = @ptrCast(@alignCast(memory.ptr));
        const first = &self.freed[classOf(size)];
        slot.* = .{ .next = first.* };
        first.* = slot;
    }
};

// ---- Tests ----

const testing = std.testing;

fn buildTest(dir: Io.Dir, name: []const u8, schema: document.Schema, docs: u32, memory: usize) !u32 {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var bulk: Bulk = undefined;
    try bulk.init(allocator, testing.io, dir, name, schema, .{ .memory = memory, .pair_min_docs = 20, .store_block = 512 });
    defer bulk.deinit();
    var most: u32 = 0;
    for (0..docs) |i| {
        _ = arena.reset(.retain_capacity);
        const line = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":\"{d}\",\"name\":\"Street {d} north\",\"kind\":\"k{d}\",\"rank\":{d},\"near\":[{d},{d},1,{d}]}}", .{ i, i % 1997, i % 5, i * 7 % 1000, i * 31 % 101, i * 17 % 53, i % 7 });
        try bulk.add(line, try document.read(arena.allocator(), schema, line));
        most = @max(most, bulk.parts + 1);
    }
    try testing.expectEqual(@as(u64, docs), bulk.docs);
    const size = try bulk.finish();
    try testing.expectEqual(size, (try dir.statFile(testing.io, name, .{})).size);
    try testing.expectEqual(@as(usize, 0), bulk.pages.taken);
    return most;
}

fn expectOnly(dir: Io.Dir, names: []const []const u8) !void {
    var it = dir.iterate();
    var found: usize = 0;
    while (try it.next(testing.io)) |entry| : (found += 1) {
        for (names) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.debug.print("left behind: {s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(names.len, found);
}

test "a segment built in parts is the one built in one go" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const schema = try document.Schema.parse(arena.allocator(), "id", "name", "kind:keyword,rank:int");

    var with_vectors = schema;
    with_vectors.vectors = &.{ .{ .name = "near", .dims = 4 }, .{ .name = "bits", .dims = 8, .quantization = .binary } };

    // Left by a run that was killed: not this one's, and gone afterwards.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "parts.part-0", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "parts.part-1", .data = "x" });

    try testing.expectEqual(@as(u32, 1), try buildTest(tmp.dir, "one", schema, 6000, std.math.maxInt(usize)));
    try testing.expect(try buildTest(tmp.dir, "parts", schema, 6000, 1024 * 1024) > 2);
    const one = try tmp.dir.readFileAlloc(testing.io, "one", allocator, .unlimited);
    defer allocator.free(one);
    const parts = try tmp.dir.readFileAlloc(testing.io, "parts", allocator, .unlimited);
    defer allocator.free(parts);
    try testing.expectEqualSlices(u8, one, parts);

    // With vectors too, and it is what a plain builder makes.
    try testing.expectEqual(@as(u32, 1), try buildTest(tmp.dir, "one-near", with_vectors, 3000, std.math.maxInt(usize)));
    try testing.expect(try buildTest(tmp.dir, "parts-near", with_vectors, 3000, 1024 * 1024) > 2);
    const one_near = try tmp.dir.readFileAlloc(testing.io, "one-near", allocator, .unlimited);
    defer allocator.free(one_near);
    const parts_near = try tmp.dir.readFileAlloc(testing.io, "parts-near", allocator, .unlimited);
    defer allocator.free(parts_near);
    try testing.expectEqualSlices(u8, one_near, parts_near);
    var index = try segment.Segment.init(allocator, parts_near);
    defer index.deinit(allocator);
    try testing.expectEqual(@as(u32, 3000), index.vectorField("near").?.count);
    try testing.expectEqual(@as(u32, 0), index.vectorField("bits").?.count);
    const nearest = try index.vectorField("near").?.search(arena.allocator(), &.{ 31, 17, 1, 1 }, 1, .{});
    try testing.expectEqual(@as(u32, 1), nearest[0].doc);

    // No documents, and a limit that every document is over.
    _ = try buildTest(tmp.dir, "none", schema, 0, 0);
    try testing.expectEqual(@as(u32, 5), try buildTest(tmp.dir, "each", schema, 5, 0));
    try expectOnly(tmp.dir, &.{ "one", "parts", "one-near", "parts-near", "none", "each" });
}

test "a build given up leaves what was there" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const schema = try document.Schema.parse(arena.allocator(), "id", "name", "");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s", .data = "before" });
    {
        var bulk: Bulk = undefined;
        try bulk.init(allocator, testing.io, tmp.dir, "s", schema, .{ .memory = 0 });
        defer bulk.deinit();
        for (0..3) |_| {
            const line = "{\"id\":\"a\",\"name\":\"b\"}";
            try bulk.add(line, try document.read(arena.allocator(), schema, line));
        }
        try testing.expectEqual(@as(u32, 2), bulk.parts);
    }
    const kept = try tmp.dir.readFileAlloc(testing.io, "s", allocator, .unlimited);
    defer allocator.free(kept);
    try testing.expectEqualStrings("before", kept);
    try expectOnly(tmp.dir, &.{"s"});
}

test "pages are counted, used again and given back" {
    var pages = Pages{};
    const a = pages.allocator();
    const first = try a.alloc(u8, 100);
    try testing.expectEqual(@as(usize, Pages.slab_len), pages.taken);
    a.free(first);
    const again = try a.alloc(u8, 70);
    try testing.expectEqual(first.ptr, again.ptr);
    a.free(again);

    // Each size aligned, and nothing given twice.
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var held: std.ArrayList([]u8) = .empty;
    defer held.deinit(testing.allocator);
    for (0..4000) |i| {
        if (held.items.len > 0 and random.uintLessThan(u8, 3) == 0) {
            const at = random.uintLessThan(usize, held.items.len);
            const one = held.swapRemove(at);
            for (one) |byte| try testing.expectEqual(one[0], byte);
            a.free(one);
            continue;
        }
        const len = 1 + random.uintLessThan(usize, @as(usize, 1) << random.uintLessThan(u5, 17));
        var one = try a.alloc(u8, len);
        @memset(one, @truncate(i));
        const longer = 1 + random.uintLessThan(usize, len * 2);
        if (random.boolean()) {
            one = try a.realloc(one, longer);
            for (one[0..@min(len, longer)]) |byte| try testing.expectEqual(@as(u8, @truncate(i)), byte);
            @memset(one, @truncate(i));
        }
        try held.append(testing.allocator, one);
    }
    const words = try a.alignedAlloc(u8, .fromByteUnits(4096), 10);
    try testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), 4096));
    a.free(words);
    for (held.items) |one| a.free(one);
    try testing.expectEqual(pages.slabs.items.len * Pages.slab_len, pages.taken);
    pages.release();
    try testing.expectEqual(@as(usize, 0), pages.taken);
}
