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
const Collection = collection_mod.Collection;
const Sha256 = std.crypto.hash.sha2.Sha256;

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

fn copyFile(io: Io, src_dir: Io.Dir, src_name: []const u8, dst_dir: Io.Dir, dst_name: []const u8) !u64 {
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
    return offset;
}

fn linkOrCopy(io: Io, src_dir: Io.Dir, src_name: []const u8, dst_dir: Io.Dir, dst_name: []const u8) !void {
    src_dir.hardLink(src_name, dst_dir, dst_name, io, .{}) catch |err| switch (err) {
        error.CrossDevice, error.OperationUnsupported => {
            _ = try copyFile(io, src_dir, src_name, dst_dir, dst_name);
        },
        else => return err,
    };
}

fn hashFile(io: Io, dir: Io.Dir, name: []const u8) !struct { size: u64, sha256: [32]u8 } {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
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

/// Creates a crash-consistent point-in-time snapshot of `col` in `dest_path` under `dest_parent`.
/// Immutable segments are hard-linked (falling back to copy across filesystems); `MANIFEST`
/// and the active WAL are copied so later mutations never affect the snapshot.
pub fn create(arena: Allocator, io: Io, col: *Collection, dest_parent: Io.Dir, dest_path: []const u8) !Info {
    try col.flush();
    try col.takeUp(true);

    var dst = try dest_parent.createDirPathOpen(io, dest_path, .{ .open_options = .{ .iterate = true } });
    defer dst.close(io);

    var files: std.ArrayList(FileEntry) = .empty;
    var name_buf: [64]u8 = undefined;

    // 1. Hard-link all live immutable segments (.zseg and .ids).
    for (col.disks.items) |disk| {
        const seg_name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{disk.id});
        try linkOrCopy(io, col.dir, seg_name, dst, seg_name);
        const seg_h = try hashFile(io, dst, seg_name);
        try files.append(arena, .{ .name = try arena.dupe(u8, seg_name), .size = seg_h.size, .sha256 = seg_h.sha256 });

        const ids_name = try std.fmt.bufPrint(&name_buf, "{d}.ids", .{disk.id});
        try linkOrCopy(io, col.dir, ids_name, dst, ids_name);
        const ids_h = try hashFile(io, dst, ids_name);
        try files.append(arena, .{ .name = try arena.dupe(u8, ids_name), .size = ids_h.size, .sha256 = ids_h.sha256 });
    }

    // 2. Copy the empty WAL for the manifest's wal_id.
    const wal_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{col.wal_id});
    _ = try copyFile(io, col.dir, wal_name, dst, wal_name);
    const wal_h = try hashFile(io, dst, wal_name);
    try files.append(arena, .{ .name = try arena.dupe(u8, wal_name), .size = wal_h.size, .sha256 = wal_h.sha256 });

    // 3. Copy optional API sidecars if present.
    for ([_][]const u8{ "typesense.json", "meilisearch.json" }) |sidecar| {
        if (col.dir.access(io, sidecar, .{})) |_| {
            _ = try copyFile(io, col.dir, sidecar, dst, sidecar);
            const sh = try hashFile(io, dst, sidecar);
            try files.append(arena, .{ .name = sidecar, .size = sh.size, .sha256 = sh.sha256 });
        } else |_| {}
    }

    // 4. Copy MANIFEST last so the directory is valid only once complete.
    _ = try copyFile(io, col.dir, "MANIFEST", dst, "MANIFEST");
    const man_h = try hashFile(io, dst, "MANIFEST");
    try files.append(arena, .{ .name = "MANIFEST", .size = man_h.size, .sha256 = man_h.sha256 });

    return .{
        .wal_id = col.wal_id,
        .next_segment = col.next_segment,
        .files = files.items,
    };
}

/// Lists the live files (segments, WAL, MANIFEST) of a flushed collection for S3 upload
/// or read-replica segment shipping.
pub fn listFiles(arena: Allocator, io: Io, col: *Collection) !Info {
    var files: std.ArrayList(FileEntry) = .empty;
    var name_buf: [64]u8 = undefined;

    for (col.disks.items) |disk| {
        const seg_name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{disk.id});
        const sh = try hashFile(io, col.dir, seg_name);
        try files.append(arena, .{ .name = try arena.dupe(u8, seg_name), .size = sh.size, .sha256 = sh.sha256 });

        const ids_name = try std.fmt.bufPrint(&name_buf, "{d}.ids", .{disk.id});
        const ih = try hashFile(io, col.dir, ids_name);
        try files.append(arena, .{ .name = try arena.dupe(u8, ids_name), .size = ih.size, .sha256 = ih.sha256 });
    }
    const wal_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{col.wal_id});
    const wh = try hashFile(io, col.dir, wal_name);
    try files.append(arena, .{ .name = try arena.dupe(u8, wal_name), .size = wh.size, .sha256 = wh.sha256 });

    const mh = try hashFile(io, col.dir, "MANIFEST");
    try files.append(arena, .{ .name = "MANIFEST", .size = mh.size, .sha256 = mh.sha256 });

    return .{
        .wal_id = col.wal_id,
        .next_segment = col.next_segment,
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

    for (primary.disks.items) |disk| {
        const seg_name = try std.fmt.bufPrint(&name_buf, "{d}.zseg", .{disk.id});
        if (dst.access(io, seg_name, .{})) |_| {
            stats.segments_reused += 1;
        } else |_| {
            stats.bytes_transferred += try copyFile(io, primary.dir, seg_name, dst, seg_name);
            const ids_name = try std.fmt.bufPrint(&name_buf, "{d}.ids", .{disk.id});
            stats.bytes_transferred += try copyFile(io, primary.dir, ids_name, dst, ids_name);
            stats.segments_shipped += 1;
        }
    }

    const wal_name = try std.fmt.bufPrint(&name_buf, "wal-{d}.log", .{primary.wal_id});
    stats.bytes_transferred += try copyFile(io, primary.dir, wal_name, dst, wal_name);
    stats.bytes_transferred += try copyFile(io, primary.dir, "MANIFEST", dst, "MANIFEST.tmp");
    try dst.rename("MANIFEST.tmp", dst, "MANIFEST", io);

    return stats;
}

/// Restores a snapshot directory into `dest_path` under `dest_parent`.
pub fn restore(io: Io, src_parent: Io.Dir, src_path: []const u8, dest_parent: Io.Dir, dest_path: []const u8) !void {
    var src = try src_parent.openDir(io, src_path, .{ .iterate = true });
    defer src.close(io);
    var dst = try dest_parent.createDirPathOpen(io, dest_path, .{ .open_options = .{ .iterate = true } });
    defer dst.close(io);

    var it = src.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, "MANIFEST")) continue;
        _ = try copyFile(io, src, entry.name, dst, entry.name);
    }
    _ = try copyFile(io, src, "MANIFEST", dst, "MANIFEST.tmp");
    try dst.rename("MANIFEST.tmp", dst, "MANIFEST", io);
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
