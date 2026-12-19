//! What a disk is left holding when the power goes.
//!
//! A process that is killed loses nothing it has handed to the operating system. A power cut
//! loses more: bytes of a file written since the file was last synced, and names made, changed
//! or removed in a directory since the directory was. A `Tracker` is told of each such step by
//! the code that takes it, before the step or in place of a sync, and can be set to cut the
//! power at one of them: it then writes into another directory what a disk could hold at that moment, and
//! every step from then on fails with `error.PowerCut`.
//!
//! What a disk could hold is this. The directory is as it was when last synced, with the
//! first few of the changes made to it since, in their order: any number of them. A file holds
//! what it held when it was last synced, and after that some part of what was written since, or
//! rubbish of that length.
//!
//! This is a model, and a test of the order in which a collection writes and syncs. It does not
//! test the disk, or that the operating system does what a sync asks of it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Tracker = struct {
    allocator: Allocator,
    io: Io,
    /// The directory that is tracked.
    dir: Io.Dir,
    arena: std.heap.ArenaAllocator,
    files: std.ArrayList(File) = .empty,
    /// The names in the directory now.
    live: std.StringHashMapUnmanaged(u32) = .empty,
    /// The names in the directory when it was last synced.
    disk: std.StringHashMapUnmanaged(u32) = .empty,
    /// What has been done to the directory since.
    ops: std.ArrayList(Op) = .empty,
    /// The power goes at the step this many from now.
    countdown: ?u64 = null,
    /// Where what the disk holds is then written, and with what luck.
    into: ?Io.Dir = null,
    random: ?std.Random = null,
    cut: bool = false,
    /// Steps taken, for choosing where to cut.
    steps: u64 = 0,

    const File = struct {
        /// How much of it is on disk for certain.
        synced: u64 = 0,
        /// What it held when it was removed from the directory.
        saved: ?[]const u8 = null,
    };

    const Op = union(enum) {
        create: struct { name: []const u8, file: u32 },
        rename: struct { from: []const u8, to: []const u8 },
        remove: []const u8,
    };

    /// Tracks `dir`, taking the files in it as wholly on disk.
    pub fn init(allocator: Allocator, io: Io, dir: Io.Dir) !Tracker {
        var self = Tracker{ .allocator = allocator, .io = io, .dir = dir, .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer self.deinit();
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const name = try self.arena.allocator().dupe(u8, entry.name);
            const id: u32 = @intCast(self.files.items.len);
            try self.files.append(allocator, .{ .synced = try self.lengthOf(name) });
            try self.live.put(allocator, name, id);
            try self.disk.put(allocator, name, id);
        }
        return self;
    }

    pub fn deinit(self: *Tracker) void {
        self.files.deinit(self.allocator);
        self.live.deinit(self.allocator);
        self.disk.deinit(self.allocator);
        self.ops.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Cuts the power at the step `steps` from now, and writes what the disk holds into `into`.
    pub fn arm(self: *Tracker, steps: u64, into: Io.Dir, random: std.Random) void {
        self.countdown = steps;
        self.into = into;
        self.random = random;
    }

    fn lengthOf(self: *Tracker, name: []const u8) !u64 {
        const file = try self.dir.openFile(self.io, name, .{});
        defer file.close(self.io);
        return file.length(self.io);
    }

    fn step(self: *Tracker) !void {
        if (self.cut) return error.PowerCut;
        self.steps += 1;
        const left = self.countdown orelse return;
        if (left > 0) {
            self.countdown = left - 1;
            return;
        }
        self.cut = true;
        try self.writeDisk();
        return error.PowerCut;
    }

    /// Keeps what the file under `name` holds, which is about to be lost from the directory.
    fn save(self: *Tracker, name: []const u8) !void {
        const id = self.live.get(name) orelse return;
        self.files.items[id].saved = try self.dir.readFileAlloc(self.io, name, self.arena.allocator(), .unlimited);
        _ = self.live.remove(name);
    }

    /// A file is about to be made, or made empty, under `name`.
    pub fn creating(self: *Tracker, name: []const u8) !void {
        try self.step();
        try self.save(name);
        const kept = try self.arena.allocator().dupe(u8, name);
        const id: u32 = @intCast(self.files.items.len);
        try self.files.append(self.allocator, .{});
        try self.live.put(self.allocator, kept, id);
        try self.ops.append(self.allocator, .{ .create = .{ .name = kept, .file = id } });
    }

    /// The file `name` was synced: all it holds now is on disk.
    pub fn synced(self: *Tracker, name: []const u8) !void {
        try self.step();
        const id = self.live.get(name) orelse return error.NotTracked;
        self.files.items[id].synced = try self.lengthOf(name);
    }

    /// The file `from` is about to be given the name `to`, in place of any file that has it.
    pub fn renaming(self: *Tracker, from: []const u8, to: []const u8) !void {
        try self.step();
        const a = self.arena.allocator();
        try self.save(to);
        const id = (self.live.fetchRemove(from) orelse return error.NotTracked).value;
        const kept = try a.dupe(u8, to);
        try self.live.put(self.allocator, kept, id);
        try self.ops.append(self.allocator, .{ .rename = .{ .from = try a.dupe(u8, from), .to = kept } });
    }

    /// The file `name` is about to be removed. A name that is not there is no step at all.
    pub fn removing(self: *Tracker, name: []const u8) !void {
        if (self.cut) return error.PowerCut;
        const id = self.live.get(name) orelse return;
        _ = id;
        try self.step();
        try self.save(name);
        try self.ops.append(self.allocator, .{ .remove = try self.arena.allocator().dupe(u8, name) });
    }

    /// The directory was synced: its names are on disk as they are now.
    pub fn dirSynced(self: *Tracker) !void {
        try self.step();
        self.disk.clearRetainingCapacity();
        var names = self.live.iterator();
        while (names.next()) |entry| try self.disk.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
        self.ops.clearRetainingCapacity();
    }

    fn writeDisk(self: *Tracker) !void {
        const into = self.into.?;
        const random = self.random.?;
        const allocator = self.allocator;
        var names: std.StringHashMapUnmanaged(u32) = .empty;
        defer names.deinit(allocator);
        var on_disk = self.disk.iterator();
        while (on_disk.next()) |entry| try names.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        // Some of what was done to the directory since it was synced, from the first on.
        const done = switch (random.uintLessThan(u8, 4)) {
            0 => 0,
            1 => self.ops.items.len,
            else => random.uintAtMost(usize, self.ops.items.len),
        };
        for (self.ops.items[0..done]) |op| switch (op) {
            .create => |made| try names.put(allocator, made.name, made.file),
            .rename => |moved| {
                const id = (names.fetchRemove(moved.from) orelse continue).value;
                try names.put(allocator, moved.to, id);
            },
            .remove => |name| _ = names.remove(name),
        };

        var held = names.iterator();
        while (held.next()) |entry| {
            const file = self.files.items[entry.value_ptr.*];
            const bytes = file.saved orelse bytes: {
                // It is still in the directory, under some name.
                var live = self.live.iterator();
                while (live.next()) |named| {
                    if (named.value_ptr.* != entry.value_ptr.*) continue;
                    break :bytes try self.dir.readFileAlloc(self.io, named.key_ptr.*, self.arena.allocator(), .unlimited);
                }
                return error.NotTracked;
            };
            const sure: usize = @intCast(@min(file.synced, bytes.len));
            const len = switch (random.uintLessThan(u8, 4)) {
                0 => sure,
                1 => bytes.len,
                else => sure + random.uintAtMost(usize, bytes.len - sure),
            };
            const out = try allocator.dupe(u8, bytes[0..len]);
            defer allocator.free(out);
            if (random.uintLessThan(u8, 3) == 0) random.bytes(out[sure..]);
            try into.writeFile(self.io, .{ .sub_path = entry.key_ptr.*, .data = out });
        }
    }
};

/// Syncs a file, or with a tracker tells it so instead.
pub fn sync(tracker: ?*Tracker, io: Io, file: Io.File, name: []const u8) !void {
    if (tracker) |t| return t.synced(name);
    try syncFile(io, file);
}

/// When this returns, what the file holds is on the disk itself. On macOS a plain sync hands
/// it to the drive and no further, and the drive may keep it in memory: there the drive is
/// asked to write it out as well, where the file system can ask.
pub fn syncFile(io: Io, file: Io.File) !void {
    if (comptime builtin.os.tag.isDarwin()) {
        if (std.c.fcntl(file.handle, std.c.F.FULLFSYNC, @as(c_int, 0)) == 0) return;
    }
    try file.sync(io);
}

pub fn syncDir(io: Io, dir: Io.Dir) void {
    const file = dir.openFile(io, ".", .{}) catch return;
    defer file.close(io);
    syncFile(io, file) catch {};
}

pub fn creating(tracker: ?*Tracker, name: []const u8) !void {
    if (tracker) |t| try t.creating(name);
}

/// Removes a file if it is there.
pub fn remove(tracker: ?*Tracker, io: Io, dir: Io.Dir, name: []const u8) void {
    if (tracker) |t| t.removing(name) catch return;
    dir.deleteFile(io, name) catch {};
}

test "a cut leaves what was synced, and at most what was written" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var live = try tmp.dir.createDirPathOpen(io, "live", .{ .open_options = .{ .iterate = true } });
    defer live.close(io);
    var prng = std.Random.DefaultPrng.init(7);

    for (0..200) |round| {
        try tmp.dir.deleteTree(io, "after");
        var after = try tmp.dir.createDirPathOpen(io, "after", .{ .open_options = .{ .iterate = true } });
        defer after.close(io);
        live.deleteFile(io, "a") catch {};
        live.deleteFile(io, "b") catch {};
        live.deleteFile(io, "c") catch {};
        try live.writeFile(io, .{ .sub_path = "a", .data = "old" });

        var tracker = try Tracker.init(allocator, io, live);
        defer tracker.deinit();
        tracker.arm(round % 8, after, prng.random());
        const outcome = steps: {
            // "b" is written and synced, and takes the place of "a"; "c" is never synced.
            tracker.creating("b") catch |err| break :steps err;
            try live.writeFile(io, .{ .sub_path = "b", .data = "new" });
            tracker.synced("b") catch |err| break :steps err;
            tracker.creating("c") catch |err| break :steps err;
            try live.writeFile(io, .{ .sub_path = "c", .data = "loose" });
            tracker.renaming("b", "a") catch |err| break :steps err;
            try live.rename("b", live, "a", io);
            tracker.dirSynced() catch |err| break :steps err;
            tracker.removing("c") catch |err| break :steps err;
            try live.deleteFile(io, "c");
            tracker.removing("a") catch |err| break :steps err;
            try live.deleteFile(io, "a");
            break :steps {};
        };
        if (round % 8 == 7) {
            try outcome;
            continue;
        }
        try std.testing.expectError(error.PowerCut, outcome);
        // "a" is always there, whole: the old one until the directory was synced, the new one
        // after, and either in between.
        const a = try after.readFileAlloc(io, "a", allocator, .unlimited);
        defer allocator.free(a);
        const new = std.mem.eql(u8, a, "new");
        try std.testing.expect(new or std.mem.eql(u8, a, "old"));
        // Cut at step 0 to 3 the name is not yet changed; at step 5, after the directory was
        // synced, it is.
        if (round % 8 >= 5) try std.testing.expect(new);
        if (round % 8 <= 3) try std.testing.expect(!new);
        // Before its sync "b" may hold anything up to its length, and after it all of it.
        if (after.readFileAlloc(io, "b", allocator, .unlimited)) |b| {
            defer allocator.free(b);
            try std.testing.expect(b.len <= 3);
            if (round % 8 >= 2) try std.testing.expectEqualStrings("new", b);
            try std.testing.expect(round % 8 >= 1 and round % 8 <= 4);
        } else |_| {}
        if (after.readFileAlloc(io, "c", allocator, .unlimited)) |c| {
            defer allocator.free(c);
            try std.testing.expect(c.len <= 5);
        } else |_| {}
    }
}
