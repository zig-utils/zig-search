//! Point-in-time snapshots (via hard links) and segment-shipping replication.
//!
//! Because segments in a collection are immutable once flushed, taking a snapshot is
//! near-instantaneous: flush fresh docs, hard-link every live `seg-*.zseg` / `seg-*.zids`
//! file into the snapshot directory, and copy `MANIFEST` plus the empty `wal-*.log`.
//!
//! Read replicas stay up to date by shipping only the immutable segment files they do not
//! yet hold, followed by an atomic `MANIFEST` swap.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const collection_mod = @import("collection.zig");
const power = @import("power.zig");
const Collection = collection_mod.Collection;
const Sha256 = std.crypto.hash.sha2.Sha256;

fn syncDir(io: Io, dir: Io.Dir) void {
    const file = dir.openFile(io, ".", .{}) catch return;
    defer file.close(io);
    power.syncFile(io, file) catch {};
}

pub const FileEntry = struct {
    name: []const u8,
    size: u64,
    sha256: [32]u8,
};

pub const Info = struct {
    wal_id: u64,
    next_segment: u64,
    files: []const FileEntry,
};

pub fn copyFile(io: Io, src_dir: Io.Dir, src_name: []const u8, dst_dir: Io.Dir, dst_name: []const u8, sync: bool) !u64 {
    const src = try src_dir.openFile(io, src_name, .{});
    defer src.close(io);
    const dst = try dst_dir.createFile(io, dst_name, .{});
    defer dst.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try src.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        try dst.writePositionalAll(io, buf[0..n], offset);
        offset += n;
    }
    if (sync) try power.syncFile(io, dst);
    return offset;
}

pub fn linkOrCopy(io: Io, src_dir: Io.Dir, src_name: []const u8, dst_dir: Io.Dir, dst_name: []const u8, sync: bool) !void {
    src_dir.hardLink(src_name, dst_dir, dst_name, io, .{}) catch |err| switch (err) {
        error.CrossDevice, error.OperationUnsupported => {
            _ = try copyFile(io, src_dir, src_name, dst_dir, dst_name, sync);
        },
        else => return err,
    };
}

pub const FileHash = struct { size: u64, sha256: [32]u8 };

fn hashOpenFile(io: Io, file: Io.File) !FileHash {
    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return .{ .size = offset, .sha256 = out };
}

pub fn hashFile(io: Io, dir: Io.Dir, name: []const u8) !FileHash {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    return hashOpenFile(io, file);
}

/// Creates a crash-consistent point-in-time snapshot of `col` in `dest_path` under `dest_parent`.
/// Immutable segments are hard-linked (falling back to copy across filesystems); `MANIFEST`
/// and the active WAL are copied so later mutations never affect the snapshot.
pub fn create(arena: Allocator, io: Io, col: *Collection, dest_parent: Io.Dir, dest_path: []const u8) !Info {
    const names = try capture(arena, io, col, dest_parent, dest_path);
    var dst = try dest_parent.openDir(io, dest_path, .{});
    defer dst.close(io);
    const files = try arena.alloc(FileEntry, names.len);
    for (files, names) |*file, name| {
        const hash = try hashFile(io, dst, name);
        file.* = .{ .name = name, .size = hash.size, .sha256 = hash.sha256 };
    }
    return .{
        .wal_id = col.wal_id,
        .next_segment = col.next_segment,
        .files = files,
    };
}

/// Puts the files of a snapshot in place without reading them through, so that the one that
/// writes is not held up for longer than it has to be. Returns their names.
pub fn capture(arena: Allocator, io: Io, col: *Collection, dest_parent: Io.Dir, dest_path: []const u8) ![]const []const u8 {
    // One that is there is not written into: it may be of another collection.
    {
        var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const manifest = try std.fmt.bufPrint(&name_buf, "{s}/MANIFEST", .{dest_path});
        if (dest_parent.access(io, manifest, .{})) |_| return error.DestinationNotEmpty else |_| {}
    }
    try col.flush();
    try col.takeUp(true);

    var dst = try dest_parent.createDirPathOpen(io, dest_path, .{ .open_options = .{ .iterate = true } });
    defer dst.close(io);

    var names: std.ArrayList([]const u8) = .empty;

    // 1. Hard-link all live immutable segments (.zseg and .ids).
    const sync = col.options.sync;
    for (col.disks.items) |disk| {
        const seg_name = try std.fmt.allocPrint(arena, "{d}.zseg", .{disk.id});
        try linkOrCopy(io, col.dir, seg_name, dst, seg_name, sync);
        try names.append(arena, seg_name);

        const ids_name = try std.fmt.allocPrint(arena, "{d}.ids", .{disk.id});
        try linkOrCopy(io, col.dir, ids_name, dst, ids_name, sync);
        try names.append(arena, ids_name);
    }

    // 2. Copy the empty WAL for the manifest's wal_id.
    const wal_name = try std.fmt.allocPrint(arena, "wal-{d}.log", .{col.wal_id});
    _ = try copyFile(io, col.dir, wal_name, dst, wal_name, sync);
    try names.append(arena, wal_name);

    // 3. Copy optional API sidecars if present.
    for ([_][]const u8{ "typesense.json", "meilisearch.json" }) |sidecar| {
        if (col.dir.access(io, sidecar, .{})) |_| {
            _ = try copyFile(io, col.dir, sidecar, dst, sidecar, sync);
            try names.append(arena, sidecar);
        } else |_| {}
    }

    // 4. Write MANIFEST atomically last so the directory is valid only once complete.
    _ = try copyFile(io, col.dir, "MANIFEST", dst, "MANIFEST.tmp", sync);
    try dst.rename("MANIFEST.tmp", dst, "MANIFEST", io);
    if (sync) syncDir(io, dst);
    try names.append(arena, "MANIFEST");
    return names.items;
}

/// Lists the live files (segments, WAL, MANIFEST) of a flushed collection for S3 upload
/// or read-replica segment shipping. Acquires `col.guard` shared while opening handles so
/// concurrent merges cannot invalidate `col.disks.items` or unlink files mid-hash.
pub fn listFiles(arena: Allocator, io: Io, col: *Collection) !Info {
    const OpenItem = struct { name: []const u8, file: Io.File };
    var opened: std.ArrayList(OpenItem) = .empty;
    defer for (opened.items) |it| it.file.close(io);

    var wal_id: u64 = 0;
    var next_segment: u64 = 0;
    {
        col.lockRead();
        defer col.guard.unlockShared(io);
        wal_id = col.wal_id;
        next_segment = col.next_segment;
        var name_buf: [64]u8 = undefined;
        for (col.disks.items) |disk| {
            const seg_name = try arena.dupe(u8, try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{disk.id}));
            try opened.append(arena, .{ .name = seg_name, .file = try col.dir.openFile(io, seg_name, .{}) });
            const ids_name = try arena.dupe(u8, try std.fmt.bufPrint(&name_buf, "{d}.ids", .{disk.id}));
            try opened.append(arena, .{ .name = ids_name, .file = try col.dir.openFile(io, ids_name, .{}) });
        }
        const wal_name = try arena.dupe(u8, try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{wal_id}));
        try opened.append(arena, .{ .name = wal_name, .file = try col.dir.openFile(io, wal_name, .{}) });
        try opened.append(arena, .{ .name = "MANIFEST", .file = try col.dir.openFile(io, "MANIFEST", .{}) });
    }

    var files: std.ArrayList(FileEntry) = .empty;
    try files.ensureTotalCapacity(arena, opened.items.len);
    for (opened.items) |it| {
        const h = try hashOpenFile(io, it.file);
        files.appendAssumeCapacity(.{ .name = it.name, .size = h.size, .sha256 = h.sha256 });
    }

    return .{
        .wal_id = wal_id,
        .next_segment = next_segment,
        .files = files.items,
    };
}

pub const SyncStats = struct {
    segments_shipped: usize = 0,
    segments_reused: usize = 0,
    bytes_transferred: u64 = 0,
};

/// Replicates a primary collection's immutable segments into a replica directory,
/// skipping any segment files the replica already holds, then atomically swapping `MANIFEST`.
pub fn replicateLocal(io: Io, primary: *Collection, replica_parent: Io.Dir, replica_path: []const u8) !SyncStats {
    try primary.flush();
    try primary.takeUp(true);

    var dst = try replica_parent.createDirPathOpen(io, replica_path, .{ .open_options = .{ .iterate = true } });
    defer dst.close(io);

    var stats = SyncStats{};
    var name_buf: [64]u8 = undefined;

    const sync = primary.options.sync;
    for (primary.disks.items) |disk| {
        const seg_name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{disk.id});
        var ids_buf: [64]u8 = undefined;
        const ids_name = try std.fmt.bufPrint(&ids_buf, "{d}.ids", .{disk.id});
        const has_seg = if (dst.access(io, seg_name, .{})) |_| true else |_| false;
        const has_ids = if (dst.access(io, ids_name, .{})) |_| true else |_| false;
        if (has_seg and has_ids) {
            stats.segments_reused += 1;
        } else {
            if (!has_seg) stats.bytes_transferred += try copyFile(io, primary.dir, seg_name, dst, seg_name, sync);
            if (!has_ids) stats.bytes_transferred += try copyFile(io, primary.dir, ids_name, dst, ids_name, sync);
            stats.segments_shipped += 1;
        }
    }

    for ([_][]const u8{ "typesense.json", "meilisearch.json" }) |sidecar| {
        if (primary.dir.access(io, sidecar, .{})) |_| {
            stats.bytes_transferred += try copyFile(io, primary.dir, sidecar, dst, sidecar, sync);
        } else |_| {}
    }

    const wal_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{primary.wal_id});
    stats.bytes_transferred += try copyFile(io, primary.dir, wal_name, dst, wal_name, sync);
    stats.bytes_transferred += try copyFile(io, primary.dir, "MANIFEST", dst, "MANIFEST.tmp", sync);
    try dst.rename("MANIFEST.tmp", dst, "MANIFEST", io);
    if (sync) syncDir(io, dst);

    return stats;
}

/// Whether a file of this name is one a collection keeps in its directory.
fn isCollectionFile(name: []const u8) bool {
    for ([_][]const u8{ "MANIFEST", "MANIFEST.tmp", collection_mod.lock_name, "typesense.json", "meilisearch.json" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    if (std.mem.startsWith(u8, name, "wal-") and std.mem.endsWith(u8, name, ".log")) return true;
    return std.mem.endsWith(u8, name, ".zseg") or std.mem.endsWith(u8, name, ".ids");
}

/// Whether everything in a directory belongs to a collection, so that it may be replaced
/// whole and nothing of anyone else's goes with it.
fn holdsOnlyCollection(io: Io, dir: Io.Dir) !bool {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !isCollectionFile(entry.name)) return false;
    }
    return true;
}

/// Opens `path` to look through it, or null when there is no such directory.
fn openIfThere(io: Io, parent: Io.Dir, path: []const u8) !?Io.Dir {
    return parent.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// Removes what an earlier restore left beside its destination, if that is all it is.
fn clearLeftover(io: Io, parent: Io.Dir, path: []const u8) !void {
    {
        var dir = try openIfThere(io, parent, path) orelse return;
        defer dir.close(io);
        if (!try holdsOnlyCollection(io, dir)) return error.DestinationNotEmpty;
    }
    try parent.deleteTree(io, path);
}

/// Restores a snapshot directory into `dest_path` under `dest_parent`, in place of the
/// collection that is there, if any. That one must not be open.
///
/// The files are copied to `<dest_path>.restoring`, opened to see that they are a whole
/// collection, and only then exchanged with what was there. They are never written over a
/// file of the destination: a snapshot shares its segments with the collection it was made
/// from (they are hard links), so that would destroy both. When a restore is cut short
/// between the two renames, what was there is in `<dest_path>.replaced`, and the next
/// restore to the same place puts it back before it begins.
///
/// Fails with `error.DestinationNotEmpty` when the destination holds anything that is not a
/// collection's, and leaves it alone.
pub fn restore(io: Io, src_parent: Io.Dir, src_path: []const u8, dest_parent: Io.Dir, dest_path: []const u8) !void {
    var src = try src_parent.openDir(io, src_path, .{ .iterate = true });
    defer src.close(io);
    src.access(io, "MANIFEST", .{}) catch |err| switch (err) {
        error.FileNotFound => return error.NoCollection,
        else => return err,
    };

    var dest = dest_path;
    while (dest.len > 1 and std.fs.path.isSep(dest[dest.len - 1])) dest.len -= 1;
    const base = std.fs.path.basename(dest);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.InvalidArgument;
    var made_buf: [std.fs.max_path_bytes]u8 = undefined;
    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const made = std.fmt.bufPrint(&made_buf, "{s}.restoring", .{dest}) catch return error.NameTooLong;
    const old = std.fmt.bufPrint(&old_buf, "{s}.replaced", .{dest}) catch return error.NameTooLong;
    if (std.fs.path.dirname(dest)) |above| try dest_parent.createDirPath(io, above);

    var there = try openIfThere(io, dest_parent, dest);
    if (there == null) {
        if (dest_parent.rename(old, dest_parent, dest, io)) |_| {
            there = try openIfThere(io, dest_parent, dest);
        } else |err| if (err != error.FileNotFound) return err;
    }
    var lock: ?Io.File = null;
    defer {
        if (lock) |file| file.close(io);
        if (there) |*dir| dir.close(io);
    }
    if (there) |dir| {
        if (!try holdsOnlyCollection(io, dir)) return error.DestinationNotEmpty;
        lock = try Collection.lockDir(io, dir);
    }

    try clearLeftover(io, dest_parent, made);
    errdefer dest_parent.deleteTree(io, made) catch {};
    {
        var dst = try dest_parent.createDirPathOpen(io, made, .{ .open_options = .{ .iterate = true } });
        defer dst.close(io);
        var it = src.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or std.mem.eql(u8, entry.name, collection_mod.lock_name)) continue;
            _ = try copyFile(io, src, entry.name, dst, entry.name, true);
        }
        syncDir(io, dst);
    }
    // A snapshot that cannot be opened takes the place of nothing.
    {
        var whole = try Collection.openReadOnly(std.heap.page_allocator, io, dest_parent, made, .{ .check = true });
        whole.close();
    }

    if (there != null) {
        try clearLeftover(io, dest_parent, old);
        // Windows does not rename a directory that something is open in.
        if (@import("builtin").os.tag == .windows) {
            if (lock) |file| file.close(io);
            lock = null;
            there.?.close(io);
            there = null;
        }
        try dest_parent.rename(dest, dest_parent, old, io);
        dest_parent.rename(made, dest_parent, dest, io) catch |err| {
            dest_parent.rename(old, dest_parent, dest, io) catch {};
            return err;
        };
    } else try dest_parent.rename(made, dest_parent, dest, io);
    if (std.fs.path.dirname(dest)) |above| {
        var dir = try dest_parent.openDir(io, above, .{});
        defer dir.close(io);
        syncDir(io, dir);
    } else syncDir(io, dest_parent);
    // The restored collection is in place whatever comes of clearing away the one before.
    clearLeftover(io, dest_parent, old) catch {};
}

// ---- Unit Tests ----

const testing = std.testing;

test "hard-link snapshot is isolated from later writes and restores cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const schema = collection_mod.Schema{ .fields = &.{"title"} };
    var primary = try Collection.create(testing.allocator, testing.io, tmp.dir, "primary", schema, .{ .sync = false });
    defer primary.close();

    try primary.put("{\"id\":\"1\",\"title\":\"Alpha\"}");
    try primary.put("{\"id\":\"2\",\"title\":\"Beta\"}");
    try primary.commit();

    // Take point-in-time snapshot.
    const info = try create(arena, testing.io, &primary, tmp.dir, "snap-1");
    try testing.expect(info.files.len >= 4); // zseg, zids, wal, MANIFEST

    // Mutate primary AFTER snapshot: delete 1, add 3.
    _ = try primary.delete("1");
    try primary.put("{\"id\":\"3\",\"title\":\"Gamma\"}");
    try primary.commit();

    // Restore snapshot into a new directory and verify it holds exactly {1, 2}.
    try restore(testing.io, tmp.dir, "snap-1", tmp.dir, "restored");
    var restored = try Collection.open(testing.allocator, testing.io, tmp.dir, "restored", .{ .sync = false });
    defer restored.close();
    try testing.expectEqual(@as(u64, 2), restored.stats().documents);
    try testing.expect((try restored.get(arena, "1")) != null);
    try testing.expect((try restored.get(arena, "2")) != null);
    try testing.expect((try restored.get(arena, "3")) == null);
}

test "differential replica sync ships only new immutable segments" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const schema = collection_mod.Schema{ .fields = &.{"title"} };
    var primary = try Collection.create(testing.allocator, testing.io, tmp.dir, "primary", schema, .{ .sync = false, .auto_merge = false });
    defer primary.close();

    try primary.put("{\"id\":\"1\",\"title\":\"First\"}");
    try primary.commit();

    const s1 = try replicateLocal(testing.io, &primary, tmp.dir, "replica");
    try testing.expectEqual(@as(usize, 1), s1.segments_shipped);
    try testing.expectEqual(@as(usize, 0), s1.segments_reused);

    // Add a second batch and replicate again: segment 1 must be reused, only segment 2 shipped!
    try primary.put("{\"id\":\"2\",\"title\":\"Second\"}");
    try primary.commit();

    const s2 = try replicateLocal(testing.io, &primary, tmp.dir, "replica");
    try testing.expectEqual(@as(usize, 1), s2.segments_shipped);
    try testing.expectEqual(@as(usize, 1), s2.segments_reused);

    var replica = try Collection.open(testing.allocator, testing.io, tmp.dir, "replica", .{ .sync = false });
    defer replica.close();
    try testing.expectEqual(@as(u64, 2), replica.stats().documents);
    const res = try replica.search(arena, "second", .{});
    try testing.expectEqual(@as(usize, 1), res.hits.len);
}

test "a snapshot restored over the collection it was made from" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const schema = collection_mod.Schema{ .fields = &.{"title"} };
    {
        var live = try Collection.create(testing.allocator, io, tmp.dir, "live", schema, .{ .sync = false });
        defer live.close();
        try live.put("{\"id\":\"1\",\"title\":\"Alpha\"}");
        try live.commit();
        _ = try create(arena, io, &live, tmp.dir, "snap");
        _ = try live.delete("1");
        try live.put("{\"id\":\"2\",\"title\":\"Beta\"}");
        try live.commit();
        // Not while it is open.
        try testing.expectError(error.CollectionInUse, restore(io, tmp.dir, "snap", tmp.dir, "live"));
        try testing.expect((try live.get(arena, "2")) != null);
    }

    // Twice: the snapshot is as good after a restore as before it.
    for (0..2) |_| {
        try restore(io, tmp.dir, "snap", tmp.dir, "live/");
        for ([_][]const u8{ "live", "snap" }) |name| {
            var again = try Collection.open(testing.allocator, io, tmp.dir, name, .{ .sync = false });
            defer again.close();
            try testing.expectEqual(@as(u64, 1), again.stats().documents);
            try testing.expect((try again.get(arena, "1")) != null);
            try testing.expect((try again.get(arena, "2")) == null);
        }
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "live.replaced", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "live.restoring", .{}));

    // Cut short between the two renames: what was there is still to be had, and is replaced.
    try tmp.dir.rename("live", tmp.dir, "live.replaced", io);
    try restore(io, tmp.dir, "snap", tmp.dir, "live");
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "live.replaced", .{}));

    // A snapshot that is not whole replaces nothing, and is told apart from none at all.
    {
        var snap = try tmp.dir.openDir(io, "snap", .{});
        defer snap.close(io);
        const file = try snap.createFile(io, "1.zseg", .{});
        file.close(io);
    }
    try testing.expectError(error.CorruptCollection, restore(io, tmp.dir, "snap", tmp.dir, "live"));
    try tmp.dir.createDirPath(io, "empty");
    try testing.expectError(error.NoCollection, restore(io, tmp.dir, "empty", tmp.dir, "live"));
    // A directory with something else in it is left alone.
    try tmp.dir.createDirPath(io, "home/photos");
    try testing.expectError(error.DestinationNotEmpty, restore(io, tmp.dir, "live", tmp.dir, "home"));
    try tmp.dir.access(io, "home/photos", .{});
    var kept = try Collection.open(testing.allocator, io, tmp.dir, "live", .{ .sync = false });
    defer kept.close();
    try testing.expect((try kept.get(arena, "1")) != null);
}
