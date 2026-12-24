//! The write-ahead log: every change to a collection is written here before it is anything
//! else, so that a process that dies loses nothing it said was done.
//!
//! A log is a file of records after an eight-byte header. A record is the length of its
//! payload (four bytes, little-endian), a 32-bit hash of the kind and the payload, one byte for the
//! kind, and the payload. Records are gathered in memory and written by `commit`, which is
//! when they count as done.
//!
//! A process can die part-way through a write, which leaves a record cut short or half old
//! bytes at the end of the file. Reading stops at the first record that is not whole and
//! right, and the file is cut there before anything is added. When whole records follow a bad
//! one the log was damaged, not cut short: `Reader.resumeAfter` finds them. See
//! `Collection.open`, which reads those too and keeps the log as it was found.
const std = @import("std");
const power = @import("power.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const magic = "ZWAL0002";

/// What tells a whole record from one cut short or damaged. It guards against accidents and
/// not against anyone, so it is a hash that is quick to take.
fn check(kind: u8, payload: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0x5ea5_c4ec ^ @as(u64, kind), payload));
}

pub const Kind = enum(u8) {
    /// The payload is a document, which replaces any other with its id.
    put = 1,
    /// The payload is the id of a document to remove.
    delete = 2,
};

pub const Record = struct {
    kind: Kind,
    payload: []const u8,
};

const head_len = 9;
/// No record is longer, so a wrong length is not mistaken for a huge record.
pub const max_payload = 64 * 1024 * 1024;

/// Reads the records of a log's bytes, in order, up to the first that is not whole and right.
pub const Reader = struct {
    bytes: []const u8,
    /// How much of `bytes` has been read as good records (and the header).
    good: usize,

    pub fn init(bytes: []const u8) error{CorruptLog}!Reader {
        if (bytes.len < magic.len or !std.mem.eql(u8, bytes[0..magic.len], magic)) return error.CorruptLog;
        return .{ .bytes = bytes, .good = magic.len };
    }

    pub fn next(self: *Reader) ?Record {
        const rest = self.bytes[self.good..];
        if (rest.len < head_len) return null;
        const len = std.mem.readInt(u32, rest[0..4], .little);
        if (len > max_payload or rest.len - head_len < len) return null;
        const want = std.mem.readInt(u32, rest[4..8], .little);
        if (check(rest[8], rest[head_len .. head_len + len]) != want) return null;
        const kind = std.enums.fromInt(Kind, rest[8]) orelse return null;
        self.good += head_len + len;
        return .{ .kind = kind, .payload = rest[head_len .. head_len + len] };
    }

    /// Goes on at the next whole record after the bad one that `next` stopped at. False when
    /// none follows, as after a write that was cut short: then nothing has moved.
    pub fn resumeAfter(self: *Reader) bool {
        var at = self.good + 1;
        while (at + head_len <= self.bytes.len) : (at += 1) {
            const head = self.bytes[at..];
            const kind = std.enums.fromInt(Kind, head[8]) orelse continue;
            const len = std.mem.readInt(u32, head[0..4], .little);
            if (len > max_payload or head.len - head_len < len) continue;
            const payload = head[head_len..][0..len];
            // Told by sight first, so that few places are worth a hash.
            const likely = switch (kind) {
                .put => len >= 2 and payload[0] == '{' and payload[len - 1] == '}',
                .delete => len > 0 and len <= 4096,
            };
            if (!likely or check(head[8], payload) != std.mem.readInt(u32, head[4..8], .little)) continue;
            self.good = at;
            return true;
        }
        return false;
    }
};

pub const Log = struct {
    allocator: Allocator,
    io: Io,
    file: Io.File,
    /// Bytes of the file that are whole records.
    written: u64,
    /// Records added since the last `commit`.
    pending: std.ArrayList(u8) = .empty,
    /// Told of each sync in place of it: see `power.zig`.
    tracker: ?*power.Tracker = null,
    name_buf: [40]u8 = undefined,
    name_len: usize = 0,

    /// A new, empty log. Synced to disk when `sync` is true or `tracker` is non-null.
    pub fn create(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, tracker: ?*power.Tracker) !Log {
        return createWithSync(allocator, io, dir, name, tracker, true);
    }

    pub fn createWithSync(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, tracker: ?*power.Tracker, sync: bool) !Log {
        try power.creating(tracker, name);
        const file = try dir.createFile(io, name, .{ .read = true });
        errdefer file.close(io);
        try file.writePositionalAll(io, magic, 0);
        if (sync or tracker != null) try power.sync(tracker, io, file, name);
        var self = Log{ .allocator = allocator, .io = io, .file = file, .written = magic.len, .tracker = tracker };
        self.setName(name);
        return self;
    }

    fn setName(self: *Log, name: []const u8) void {
        std.debug.assert(name.len <= self.name_buf.len);
        @memcpy(self.name_buf[0..name.len], name);
        self.name_len = name.len;
    }

    /// Opens a log to add to, after its good records have been read: `good` is how far they
    /// go (`Reader.good`). Whatever follows is cut off.
    pub fn openAt(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, good: u64, tracker: ?*power.Tracker) !Log {
        const file = try dir.openFile(io, name, .{ .mode = .read_write });
        errdefer file.close(io);
        if (try file.length(io) != good) {
            try file.setLength(io, good);
            try power.sync(tracker, io, file, name);
        }
        var self = Log{ .allocator = allocator, .io = io, .file = file, .written = good, .tracker = tracker };
        self.setName(name);
        return self;
    }

    /// Opens a log whose good records have been read, to add nothing to it: the file is left
    /// as it is, whatever follows them. For a collection that is only read.
    pub fn openRead(allocator: Allocator, io: Io, dir: Io.Dir, name: []const u8, good: u64) !Log {
        const file = try dir.openFile(io, name, .{});
        var self = Log{ .allocator = allocator, .io = io, .file = file, .written = good };
        self.setName(name);
        return self;
    }

    pub fn close(self: *Log) void {
        self.pending.deinit(self.allocator);
        self.file.close(self.io);
        self.* = undefined;
    }

    /// Adds a record. It is not done until `commit`.
    pub fn append(self: *Log, kind: Kind, payload: []const u8) !void {
        if (payload.len > max_payload) return error.RecordTooLong;
        var head: [head_len]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], @intCast(payload.len), .little);
        head[8] = @backingInt(kind);
        std.mem.writeInt(u32, head[4..8], check(head[8], payload), .little);
        try self.pending.ensureUnusedCapacity(self.allocator, head_len + payload.len);
        self.pending.appendSliceAssumeCapacity(&head);
        self.pending.appendSliceAssumeCapacity(payload);
    }

    /// Whether there are records that `commit` has not written.
    pub fn dirty(self: *const Log) bool {
        return self.pending.items.len > 0;
    }

    /// Writes the records added since the last commit. With `sync`, they are on disk when
    /// this returns; without, they are with the operating system, which is enough to outlive
    /// this process but not a power cut.
    pub fn commit(self: *Log, sync: bool) !void {
        if (self.pending.items.len == 0) return;
        try self.file.writePositionalAll(self.io, self.pending.items, self.written);
        if (sync) try power.sync(self.tracker, self.io, self.file, self.name_buf[0..self.name_len]);
        self.written += self.pending.items.len;
        self.pending.clearRetainingCapacity();
    }
};

test "records come back, and a cut or damaged end is left out" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var log = try Log.create(allocator, io, tmp.dir, "wal", null);
    try log.append(.put, "{\"id\":1}");
    try log.append(.delete, "1");
    try log.commit(true);
    try log.append(.put, "");
    try log.commit(false);
    try log.append(.put, "never committed");
    log.close();

    const bytes = try tmp.dir.readFileAlloc(io, "wal", allocator, .unlimited);
    defer allocator.free(bytes);
    var reader = try Reader.init(bytes);
    try std.testing.expectEqualStrings("{\"id\":1}", reader.next().?.payload);
    const second = reader.next().?;
    try std.testing.expectEqual(Kind.delete, second.kind);
    try std.testing.expectEqualStrings("1", second.payload);
    try std.testing.expectEqualStrings("", reader.next().?.payload);
    try std.testing.expect(reader.next() == null);
    try std.testing.expectEqual(bytes.len, reader.good);

    // Cut anywhere, the records that are whole are still read, and no other.
    const ends = [_]usize{ magic.len, magic.len + 9 + 8, magic.len + 9 + 8 + 9 + 1, bytes.len };
    for (magic.len..bytes.len + 1) |cut| {
        var whole: usize = 0;
        for (ends[1..]) |end| whole += @intFromBool(end <= cut);
        var cut_reader = try Reader.init(bytes[0..cut]);
        var read: usize = 0;
        while (cut_reader.next()) |_| read += 1;
        try std.testing.expectEqual(whole, read);
        try std.testing.expectEqual(ends[whole], cut_reader.good);
    }
    // One wrong bit in a record stops the reading before it.
    const damaged = try allocator.dupe(u8, bytes);
    defer allocator.free(damaged);
    damaged[ends[1] + 9] ^= 1;
    var damaged_reader = try Reader.init(damaged);
    _ = damaged_reader.next().?;
    try std.testing.expect(damaged_reader.next() == null);
    // What follows is an empty payload, which is no document.
    try std.testing.expect(!damaged_reader.resumeAfter());
    try std.testing.expectEqual(ends[1], damaged_reader.good);
    try std.testing.expectError(error.CorruptLog, Reader.init("ZWAL"));

    // Opened again after the first record, the rest is gone and new records follow it.
    var again = try Log.openAt(allocator, io, tmp.dir, "wal", ends[1], null);
    try again.append(.delete, "2");
    try again.commit(true);
    again.close();
    const after = try tmp.dir.readFileAlloc(io, "wal", allocator, .unlimited);
    defer allocator.free(after);
    var after_reader = try Reader.init(after);
    _ = after_reader.next().?;
    try std.testing.expectEqualStrings("2", after_reader.next().?.payload);
    try std.testing.expect(after_reader.next() == null);
}
