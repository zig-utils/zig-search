//! The Typesense API, spoken by the node beside its own.
//!
//! A client made for Typesense is pointed at this node and goes on working: the same paths,
//! the same `X-TYPESENSE-API-KEY` header, the same JSON back. What is kept is the node's own:
//! a Typesense collection is a collection of the node, in the key's namespace, made from the
//! fields that were declared.
//!
//!   - a `string` or `string[]` field is searched text, in the order of the declaration;
//!   - every field is also a column, which is what `filter_by`, `sort_by`, `facet_by` and
//!     `group_by` read: a string field is so kept twice, as words and as whole values;
//!   - the declaration itself is kept beside the collection, in `typesense.json`.
//!
//!     GET    /collections                               POST /collections
//!     GET    /collections/{name}                        DELETE, PATCH
//!     POST   /collections/{name}/documents              ?action=create|upsert|update|emplace
//!     POST   /collections/{name}/documents/import       one document a line
//!     GET    /collections/{name}/documents/export
//!     GET    /collections/{name}/documents/search
//!     DELETE /collections/{name}/documents              ?filter_by=... or ?truncate=true
//!     GET    /collections/{name}/documents/{id}         DELETE, PATCH
//!     POST   /multi_search
//!     GET    /aliases   GET, PUT, DELETE /aliases/{name}
//!     GET    /keys      POST /keys   GET, DELETE /keys/{id}
//!     GET    /presets   GET, PUT, DELETE /presets/{name}
//!     GET    /debug, /metrics.json, /stats.json
const std = @import("std");
const http = @import("http");
const search = @import("search");
const whence = @import("whence.zig");
const server = @import("server.zig");
const meilisearch = @import("meilisearch.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Call = server.Call;
const Entry = server.Entry;
const Node = server.Node;
const Collection = search.collection.Collection;
const Value = std.json.Value;

pub const sidecar = "typesense.json";
/// The version of Typesense whose API this is.
pub const speaks = "30.2";

pub const HnswParams = struct {
    M: u16 = 16,
    ef_construction: u16 = 128,
};

/// One declared field.
pub const Field = struct {
    name: []const u8,
    type: []const u8 = "string",
    facet: bool = false,
    optional: bool = false,
    index: bool = true,
    sort: ?bool = null,
    infix: bool = false,
    locale: []const u8 = "",
    stem: bool = false,
    store: bool = true,
    num_dim: u16 = 0,
    vec_dist: []const u8 = "cosine",
    hnsw_params: ?HnswParams = null,

    fn isVector(self: Field) bool {
        return self.index and eql(u8, self.type, "float[]") and self.num_dim > 0;
    }

    fn isText(self: Field) bool {
        return self.index and (std.mem.eql(u8, self.type, "string") or std.mem.eql(u8, self.type, "string[]") or
            std.mem.eql(u8, self.type, "string*") or std.mem.eql(u8, self.type, "auto") or
            std.mem.eql(u8, self.type, "object") or std.mem.eql(u8, self.type, "object[]"));
    }

    /// The column a field is kept in, if it is kept in one.
    fn kind(self: Field) ?search.columns.Kind {
        if (!self.index) return null;
        const t = self.type;
        if (std.mem.eql(u8, t, "object") or std.mem.eql(u8, t, "object[]")) return null;
        if (self.isVector()) return null;
        if (std.mem.eql(u8, t, "int32") or std.mem.eql(u8, t, "int64") or std.mem.eql(u8, t, "bool")) return .int;
        if (std.mem.eql(u8, t, "float")) return .float;
        if (std.mem.eql(u8, t, "geopoint")) return .geo;
        if (std.mem.eql(u8, t, "int32[]") or std.mem.eql(u8, t, "int64[]") or std.mem.eql(u8, t, "float[]") or std.mem.eql(u8, t, "bool[]")) return .keyword;
        // A string is searched, and asked for a whole value through that; it is kept a
        // second time only to be counted, grouped or ordered by.
        if (self.isText()) return if (self.facet or self.sort == true) .keyword else null;
        return null;
    }

    /// Whether its values are lists of numbers, which are kept as text.
    fn isNumbers(self: Field) bool {
        const t = self.type;
        return std.mem.eql(u8, t, "int32[]") or std.mem.eql(u8, t, "int64[]") or std.mem.eql(u8, t, "float[]");
    }

    fn isNumber(self: Field) bool {
        const t = self.type;
        return std.mem.eql(u8, t, "int32") or std.mem.eql(u8, t, "int64") or std.mem.eql(u8, t, "float");
    }
};

/// A collection as it was declared.
pub const Declared = struct {
    name: []const u8 = "",
    fields: []const Field = &.{},
    default_sorting_field: []const u8 = "",
    token_separators: []const []const u8 = &.{},
    symbols_to_index: []const []const u8 = &.{},
    enable_nested_fields: bool = false,
    created_at: i64 = 0,
    synonym_sets: []const []const u8 = &.{},
    curation_sets: []const []const u8 = &.{},

    fn field(self: Declared, name: []const u8) ?Field {
        for (self.fields) |one| {
            if (std.mem.eql(u8, one.name, name)) return one;
        }
        return null;
    }
};

/// What is kept of a declaration while the node runs. It does not change: a collection that
/// is declared anew is another entry of the node.
pub const Meta = struct {
    arena: std.heap.ArenaAllocator,
    declared: Declared,
    /// O(1) lookup from field name to index in `declared.fields`.
    field_index: std.StringHashMapUnmanaged(usize) = .empty,
    /// What it was before it was changed: kept until the collection is closed, because a
    /// search may still be reading it.
    older: ?*Meta = null,

    pub fn create(gpa: Allocator, json: []const u8) !*Meta {
        const self = try gpa.create(Meta);
        errdefer gpa.destroy(self);
        self.older = null;
        self.field_index = .empty;
        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.declared = std.json.parseFromSliceLeaky(Declared, a, try a.dupe(u8, json), .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidBody,
        };
        if (self.declared.fields.len > 0) {
            try self.field_index.ensureTotalCapacity(a, @intCast(self.declared.fields.len));
            for (self.declared.fields, 0..) |f, i| {
                self.field_index.putAssumeCapacity(f.name, i);
            }
        }
        return self;
    }

    pub inline fn field(self: *const Meta, name: []const u8) ?Field {
        const idx = self.field_index.get(name) orelse return null;
        return self.declared.fields[idx];
    }

    pub fn destroy(self: *Meta, gpa: Allocator) void {
        var next: ?*Meta = self;
        while (next) |one| {
            next = one.older;
            one.arena.deinit();
            gpa.destroy(one);
        }
    }
};

/// Bounded in-memory buffer of search analytics hits (`popular_queries` / `nohits_queries`)
/// so HTTP search workers never block on WAL commits or fsyncs.
pub const AnalyticsBuffer = struct {
    const max_keys = 4096;

    mutex: http.io.Mutex = .{},
    pending: std.atomic.Value(usize) = .init(0),
    /// Key is `"dest_collection\x00normalized_query"`; owned by `node.gpa`.
    counts: std.StringHashMapUnmanaged(i64) = .empty,

    pub fn record(self: *AnalyticsBuffer, gpa: Allocator, dest_name: []const u8, raw_q: []const u8, delta: i64) void {
        if (dest_name.len == 0 or raw_q.len == 0 or raw_q.len > 1024) return;
        var key_stack: [1280]u8 = undefined;
        const total_len = dest_name.len + 1 + raw_q.len;
        if (total_len > key_stack.len) return;
        @memcpy(key_stack[0..dest_name.len], dest_name);
        key_stack[dest_name.len] = 0;
        for (raw_q, key_stack[dest_name.len + 1 .. total_len]) |b, *slot| slot.* = std.ascii.toLower(b);
        const key_slice = key_stack[0..total_len];

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.counts.getPtr(key_slice)) |slot| {
            slot.* += delta;
            return;
        }
        if (self.counts.count() >= max_keys) return;
        const owned = gpa.dupe(u8, key_slice) catch return;
        self.counts.put(gpa, owned, delta) catch {
            gpa.free(owned);
            return;
        };
        self.pending.store(self.counts.count(), .monotonic);
    }

    pub fn deinit(self: *AnalyticsBuffer, gpa: Allocator) void {
        var it = self.counts.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.counts.deinit(gpa);
        self.pending.store(0, .monotonic);
    }
};

const PendingHit = struct {
    dest: []const u8,
    norm_q: []const u8,
    delta: i64,
};

fn flushBufferedHits(node: *Node, namespace_name: []const u8, items: []const PendingHit) void {
    if (items.len == 0) return;
    // Sort by destination collection so each destination gets a single batched commit.
    var sorted_arena = std.heap.ArenaAllocator.init(node.gpa);
    defer sorted_arena.deinit();
    const a = sorted_arena.allocator();
    const copy = a.dupe(PendingHit, items) catch return;
    std.sort.pdq(PendingHit, copy, {}, struct {
        fn lt(_: void, x: PendingHit, y: PendingHit) bool {
            return std.mem.lessThan(u8, x.dest, y.dest);
        }
    }.lt);

    var i: usize = 0;
    while (i < copy.len) {
        const dest_name = copy[i].dest;
        var j = i + 1;
        while (j < copy.len and eql(u8, copy[j].dest, dest_name)) : (j += 1) {}
        const group = copy[i..j];
        i = j;

        const entry: ?*Entry = blk: {
            node.lock.lockSharedUncancelable(node.io);
            defer node.lock.unlockShared(node.io);
            const ns = node.namespaces.get(namespace_name) orelse break :blk null;
            const resolved = ns.resolve(dest_name) orelse break :blk null;
            _ = resolved.refs.fetchAdd(1, .acq_rel);
            break :blk resolved;
        };
        const dest_entry = entry orelse continue;
        defer dest_entry.release();

        dest_entry.writer.lockUncancelable(node.io);
        defer dest_entry.writer.unlock(node.io);
        if (dest_entry.dropped.load(.acquire)) continue;

        var scratch = std.heap.ArenaAllocator.init(node.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var wrote_any = false;
        for (group) |hit| {
            if (!search.document.addressable(hit.norm_q)) continue;
            var count: i64 = hit.delta;
            if (dest_entry.collection.get(sa, hit.norm_q) catch null) |existing| {
                if (std.json.parseFromSliceLeaky(Value, sa, existing, .{}) catch null) |val| {
                    if (val == .object) if (val.object.get("count")) |cv| switch (cv) {
                        .integer => |n| count = n +| hit.delta,
                        .float => |f| count = std.math.lossyCast(i64, f) +| hit.delta,
                        else => {},
                    };
                }
            }
            var doc_buf: std.ArrayList(u8) = .empty;
            doc_buf.appendSlice(sa, "{\"id\":") catch continue;
            server.appendJsonString(sa, &doc_buf, hit.norm_q) catch continue;
            doc_buf.appendSlice(sa, ",\"q\":") catch continue;
            server.appendJsonString(sa, &doc_buf, hit.norm_q) catch continue;
            doc_buf.print(sa, ",\"count\":{d}}}", .{count}) catch continue;
            dest_entry.collection.put(doc_buf.items) catch continue;
            wrote_any = true;
        }
        if (wrote_any) {
            dest_entry.collection.commit() catch continue;
            dest_entry.collection.refresh() catch {};
            server.add(&dest_entry.generation, 1);
        }
    }
}

pub fn flushNamespaceAnalytics(node: *Node, namespace_name: []const u8) void {
    var drained: std.StringHashMapUnmanaged(i64) = .empty;
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const ns = node.namespaces.get(namespace_name) orelse return;
        if (ns.analytics.pending.load(.monotonic) == 0) return;
        ns.analytics.mutex.lock();
        drained = ns.analytics.counts;
        ns.analytics.counts = .empty;
        ns.analytics.pending.store(0, .monotonic);
        ns.analytics.mutex.unlock();
    }
    defer {
        var kit = drained.keyIterator();
        while (kit.next()) |k| node.gpa.free(k.*);
        drained.deinit(node.gpa);
    }
    if (drained.count() == 0) return;
    var hits: std.ArrayList(PendingHit) = .empty;
    defer hits.deinit(node.gpa);
    var it = drained.iterator();
    while (it.next()) |kv| {
        const sep = std.mem.indexOfScalar(u8, kv.key_ptr.*, 0) orelse continue;
        hits.append(node.gpa, .{
            .dest = kv.key_ptr.*[0..sep],
            .norm_q = kv.key_ptr.*[sep + 1 ..],
            .delta = kv.value_ptr.*,
        }) catch continue;
    }
    flushBufferedHits(node, namespace_name, hits.items);
}

fn flushDestAnalytics(node: *Node, namespace_name: []const u8, dest_name: []const u8) void {
    // O(1) lock-free fast path: skip `node.lock` completely when no analytics events are pending.
    if (node.analytics_pending.load(.monotonic) == 0) return;
    var owned_keys: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_keys.items) |k| node.gpa.free(k);
        owned_keys.deinit(node.gpa);
    }
    var hits: std.ArrayList(PendingHit) = .empty;
    defer hits.deinit(node.gpa);
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const ns = node.namespaces.get(namespace_name) orelse return;
        if (ns.analytics.pending.load(.monotonic) == 0) return;
        ns.analytics.mutex.lock();
        defer ns.analytics.mutex.unlock();
        var it = ns.analytics.counts.iterator();
        while (it.next()) |kv| {
            const sep = std.mem.indexOfScalar(u8, kv.key_ptr.*, 0) orelse continue;
            if (!eql(u8, kv.key_ptr.*[0..sep], dest_name)) continue;
            owned_keys.append(node.gpa, @constCast(kv.key_ptr.*)) catch continue;
            hits.append(node.gpa, .{
                .dest = kv.key_ptr.*[0..sep],
                .norm_q = kv.key_ptr.*[sep + 1 ..],
                .delta = kv.value_ptr.*,
            }) catch continue;
        }
        for (owned_keys.items) |k| _ = ns.analytics.counts.remove(k);
        const before_n = ns.analytics.pending.load(.monotonic);
        const after_n = ns.analytics.counts.count();
        ns.analytics.pending.store(after_n, .monotonic);
        if (before_n > after_n) _ = node.analytics_pending.fetchSub(@min(before_n - after_n, node.analytics_pending.load(.monotonic)), .monotonic);
    }
    if (hits.items.len > 0) flushBufferedHits(node, namespace_name, hits.items);
}

pub fn flushAllAnalytics(node: *Node) void {
    var ns_names: std.ArrayList([]const u8) = .empty;
    defer ns_names.deinit(node.gpa);
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        var it = node.namespaces.keyIterator();
        while (it.next()) |k| {
            const ns = node.namespaces.get(k.*) orelse continue;
            if (ns.analytics.pending.load(.monotonic) > 0) {
                ns_names.append(node.gpa, k.*) catch {};
            }
        }
    }
    for (ns_names.items) |ns_name| flushNamespaceAnalytics(node, ns_name);
}

fn enqueueAnalytics(node: *Node, namespace_name: []const u8, dest_name: []const u8, raw_q: []const u8, delta: i64) void {
    var should_flush = false;
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const ns = node.namespaces.get(namespace_name) orelse return;
        const before_n = ns.analytics.pending.load(.monotonic);
        ns.analytics.record(node.gpa, dest_name, raw_q, delta);
        const after_n = ns.analytics.pending.load(.monotonic);
        if (after_n > before_n) _ = node.analytics_pending.fetchAdd(after_n - before_n, .monotonic);
        should_flush = after_n >= 512;
    }
    if (should_flush) flushNamespaceAnalytics(node, namespace_name);
}

/// Reads what was kept beside a collection, when it was made through this API.
pub fn load(node: *Node, entry: *Entry) void {
    var buf: [300]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ entry.namespace, entry.name, sidecar }) catch return;
    const json = node.dir.readFileAlloc(node.io, path, node.gpa, .unlimited) catch return;
    defer node.gpa.free(json);
    entry.ts.store(Meta.create(node.gpa, json) catch null, .release);
}

/// Writes a file under the node's directory so that it is there whole or not at all.
fn writeFile(node: *Node, path: []const u8, bytes: []const u8) !void {
    var buf: [320]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}.tmp", .{path});
    {
        const file = try node.dir.createFile(node.io, tmp, .{ .permissions = if (comptime @import("builtin").os.tag != .windows) .fromMode(0o600) else .default_file });
        defer file.close(node.io);
        if (comptime @import("builtin").os.tag != .windows) {
            file.setPermissions(node.io, .fromMode(0o600)) catch {};
        }
        try file.writePositionalAll(node.io, bytes, 0);
        if (node.options.sync) try search.power.syncFile(node.io, file);
    }
    try node.dir.rename(tmp, node.dir, path, node.io);
}

const rebuild_prefix = ".rebuild-";
const aside_prefix = ".swap-aside-";
const trade_prefix = ".trade-";

/// Clears away what a change of schema left behind if the node stopped in the middle of it.
/// Only recovers `.swap-aside-{seq}-{name}` directories created by schema rebuilds; dropped
/// collections use `.drop-{name}-{seq}` and are always deleted by `Node.openCollections`.
pub fn tidy(node: *Node, dir: Io.Dir) !void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| node.gpa.free(name);
        names.deinit(node.gpa);
    }
    var entries = dir.iterate();
    while (try entries.next(node.io)) |found| {
        if (found.kind != .directory) continue;
        if (std.mem.startsWith(u8, found.name, rebuild_prefix) or std.mem.startsWith(u8, found.name, aside_prefix) or std.mem.startsWith(u8, found.name, trade_prefix)) {
            try names.append(node.gpa, try node.gpa.dupe(u8, found.name));
        }
    }
    for (names.items) |name| {
        if (std.mem.startsWith(u8, name, aside_prefix)) {
            // Put aside during a schema swap (`.swap-aside-{seq}-{name}`), and nothing took its place.
            const after = name[aside_prefix.len..];
            const sep = std.mem.indexOfScalar(u8, after, '-');
            const was = if (sep) |idx| after[idx + 1 ..] else after;
            if (was.len > 0 and server.validName(was)) {
                if (dir.access(node.io, was, .{})) |_| {} else |_| {
                    dir.rename(name, dir, was, node.io) catch {};
                    continue;
                }
            }
        } else if (std.mem.startsWith(u8, name, trade_prefix)) {
            // `.trade-{a}.{b}`: what was `a`, as two indexes changed names. Where nothing is
            // called `a` it is that again, and where nothing is called `b` it is to be that.
            var both = std.mem.splitScalar(u8, name[trade_prefix.len..], '.');
            const back = while (both.next()) |was| {
                if (!server.validName(was)) continue;
                if (dir.access(node.io, was, .{})) |_| {} else |_| break was;
            } else null;
            if (back) |was| {
                dir.rename(name, dir, was, node.io) catch {};
                continue;
            }
        }
        dir.deleteTree(node.io, name) catch {};
    }
}

fn keep(node: *Node, namespace: []const u8, directory: []const u8, json: []const u8) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ namespace, directory, sidecar });
    try writeFile(node, path, json);
}

/// Writes what this API keeps of `entry` into `directory`, where the collection that takes
/// its place is being made, and gives a copy for that one. Caller holds `entry.writer`.
pub fn carry(node: *Node, entry: *Entry, directory: []const u8) !?*Meta {
    const held = entry.ts.load(.acquire) orelse return null;
    const json = try std.json.Stringify.valueAlloc(node.gpa, held.declared, .{});
    defer node.gpa.free(json);
    const meta = try Meta.create(node.gpa, json);
    errdefer meta.destroy(node.gpa);
    try keep(node, entry.namespace, directory, json);
    return meta;
}

pub fn handles(first: []const u8) bool {
    const names = [_][]const u8{ "collections", "multi_search", "aliases", "keys", "debug", "metrics.json", "stats.json", "presets", "synonym_sets", "curation_sets", "stopwords", "analytics", "operations" };
    for (names) |name| {
        if (std.mem.eql(u8, first, name)) return true;
    }
    return false;
}

const eql = std.mem.eql;

pub fn route(call: *Call, path: []const []const u8) !void {
    const method = call.req.method;
    const what = path[0];
    // The version is that of the Typesense API spoken here, which is what clients ask it for.
    if (eql(u8, what, "debug") and path.len == 1) {
        if (method != .GET) return error.MethodNotAllowed;
        {
            call.node.lock.lockSharedUncancelable(call.node.io);
            defer call.node.lock.unlockShared(call.node.io);
            _ = try call.accessLocked(null);
        }
        return out(call, "{{\"state\":1,\"version\":\"{s}\",\"zig_search\":\"{f}\"}}", .{ speaks, search.version });
    }
    if (eql(u8, what, "keys")) return keys(call, path[1..]);
    if (eql(u8, what, "presets")) return shelf(call, .presets, path[1..]);
    if (eql(u8, what, "synonym_sets")) return shelf(call, .synonym_sets, path[1..]);
    if (eql(u8, what, "curation_sets")) return shelf(call, .curation_sets, path[1..]);
    if (eql(u8, what, "stopwords")) return stopwords(call, path[1..]);
    if (eql(u8, what, "analytics")) return analytics(call, path[1..]);
    if (eql(u8, what, "operations")) return operations(call, path[1..]);
    if (eql(u8, what, "multi_search") and path.len == 1) return if (method == .POST) multiSearch(call) else error.MethodNotAllowed;
    if (eql(u8, what, "aliases")) return aliases(call, path[1..]);
    if (eql(u8, what, "metrics.json") or eql(u8, what, "stats.json")) return numbers(call, eql(u8, what, "stats.json"));
    if (!eql(u8, what, "collections")) return error.NotFound;
    if (path.len == 1) return switch (method) {
        .GET => listCollections(call),
        .POST => createCollection(call),
        else => error.MethodNotAllowed,
    };
    const name = path[1];
    if (path.len == 2) return switch (method) {
        .GET => describeCollection(call, name),
        .DELETE => dropCollection(call, name),
        .PATCH => patchCollection(call, name),
        else => error.MethodNotAllowed,
    };
    if (!eql(u8, path[2], "documents")) return error.NotFound;
    if (path.len == 3) return switch (method) {
        .POST => putDocument(call, name),
        .PATCH => patchMany(call, name),
        .DELETE => deleteMany(call, name),
        else => error.MethodNotAllowed,
    };
    if (path.len == 4 and eql(u8, path[3], "search")) return if (method == .GET) searchOne(call, name) else error.MethodNotAllowed;
    if (path.len == 4 and eql(u8, path[3], "import")) return if (method == .POST) importDocuments(call, name) else error.MethodNotAllowed;
    if (path.len == 4 and eql(u8, path[3], "export")) return if (method == .GET) exportDocuments(call, name) else error.MethodNotAllowed;
    if (path.len == 4) return switch (method) {
        .GET => getDocument(call, name, path[3]),
        .DELETE => deleteDocument(call, name, path[3]),
        .PATCH => patchDocument(call, name, path[3]),
        else => error.MethodNotAllowed,
    };
    return error.NotFound;
}

fn out(call: *Call, comptime fmt: []const u8, args: anytype) !void {
    try server.print(call.res, fmt, args);
}

/// Refuses a request with words of its own, as Typesense has for most of what goes wrong.
fn refuse(call: *Call, err: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
    call.detail = std.fmt.allocPrint(call.arena, fmt, args) catch return error.OutOfMemory;
    return err;
}

fn param(call: *Call, name: []const u8) ?[]const u8 {
    for (call.req.query) |one| {
        if (eql(u8, one.key, name)) return one.value;
    }
    return null;
}

// ---- Collections ----

/// The node's schema for a declaration.
fn schemaOf(arena: Allocator, declared: Declared) !search.collection.Schema {
    var fields: std.ArrayList([]const u8) = .empty;
    var specs: std.ArrayList(search.columns.Spec) = .empty;
    var vecs: std.ArrayList(search.vector.Spec) = .empty;
    for (declared.fields) |field| {
        if (eql(u8, field.name, "id") or std.mem.indexOfScalar(u8, field.name, '*') != null) continue;
        if (field.isText()) try fields.append(arena, field.name);
        if (field.kind()) |kind| try specs.append(arena, .{ .name = field.name, .kind = kind });
        if (field.isVector()) {
            const metric: search.vector.Metric = if (std.ascii.eqlIgnoreCase(field.vec_dist, "ip") or std.ascii.eqlIgnoreCase(field.vec_dist, "dot"))
                .dot
            else if (std.ascii.eqlIgnoreCase(field.vec_dist, "l2"))
                .l2
            else
                .cosine;
            const hp = field.hnsw_params orelse HnswParams{};
            try vecs.append(arena, .{
                .name = field.name,
                .dims = field.num_dim,
                .metric = metric,
                .m = @max(4, hp.M),
                .ef_construction = @max(16, hp.ef_construction),
            });
        }
    }
    // A collection of numbers alone still needs something to be searched.
    if (fields.items.len == 0) try fields.append(arena, "id");
    var separators: std.ArrayList(u8) = .empty;
    for (declared.token_separators) |one| try separators.appendSlice(arena, one);
    var symbols: std.ArrayList(u8) = .empty;
    for (declared.symbols_to_index) |one| try symbols.appendSlice(arena, one);
    var stem_lang: search.stemmer.Language = .none;
    for (declared.fields) |field| {
        if (field.stem) {
            stem_lang = search.stemmer.Language.parse(if (field.locale.len > 0) field.locale else "en") orelse .english;
            break;
        }
    }
    return .{ .id = "id", .fields = fields.items, .columns = specs.items, .vectors = vecs.items, .text = .{ .separators = separators.items, .index_symbols = symbols.items, .stem = stem_lang } };
}

const known_types = [_][]const u8{ "string", "string[]", "string*", "int32", "int32[]", "int64", "int64[]", "float", "float[]", "bool", "bool[]", "geopoint", "geopoint[]", "object", "object[]", "auto", "image" };

fn checkDeclared(call: *Call, declared: Declared) !void {
    if (!server.validName(declared.name)) return refuse(call, error.InvalidBody, "Collection name must be 1 to 64 of a-z, A-Z, 0-9, _ and -.", .{});
    if (declared.fields.len == 0) return refuse(call, error.InvalidBody, "Parameter `fields` is required.", .{});
    for (declared.fields, 0..) |field, at| {
        if (field.name.len == 0) return refuse(call, error.InvalidBody, "A field needs a `name`.", .{});
        const known = for (known_types) |one| {
            if (eql(u8, one, field.type)) break true;
        } else false;
        if (!known) return refuse(call, error.InvalidBody, "Field `{s}` has an invalid data type `{s}`, see docs for supported data types.", .{ field.name, field.type });
        if ((eql(u8, field.type, "object") or eql(u8, field.type, "object[]")) and !declared.enable_nested_fields) {
            return refuse(call, error.InvalidBody, "Field `{s}` has an invalid data type `{s}`: set `enable_nested_fields` to `true`.", .{ field.name, field.type });
        }
        for (declared.fields[0..at]) |earlier| {
            if (eql(u8, earlier.name, field.name)) return refuse(call, error.InvalidBody, "There are duplicate field names in the fields.", .{});
        }
    }
    const by = declared.default_sorting_field;
    if (by.len > 0) {
        const field = declared.field(by) orelse return refuse(call, error.InvalidBody, "Default sorting field is defined as `{s}` but is not found in the schema.", .{by});
        if (!field.isNumber()) return refuse(call, error.InvalidBody, "Default sorting field `{s}` must be a single valued numerical field.", .{by});
    }
}

/// Every document has an `id`, which is never one of the declared fields.
fn withoutId(arena: Allocator, fields: []const Field) ![]const Field {
    var kept: std.ArrayList(Field) = .empty;
    for (fields) |field| {
        if (!eql(u8, field.name, "id")) try kept.append(arena, field);
    }
    return kept.items;
}

fn nowSeconds(node: *Node) i64 {
    return Io.Timestamp.now(node.io, .real).toSeconds();
}

fn createCollection(call: *Call) !void {
    const node = call.node;
    const io = node.io;
    var declared = std.json.parseFromSliceLeaky(Declared, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
    };
    declared.fields = try withoutId(call.arena, declared.fields);
    try checkDeclared(call, declared);
    declared.created_at = nowSeconds(node);
    const name = declared.name;
    const schema = try schemaOf(call.arena, declared);
    const json = try std.json.Stringify.valueAlloc(call.arena, declared, .{});

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin or !server.allows(access.collections, name)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    try namespace.checkWhole(name);
    if (namespace.collections.contains(name) or namespace.aliases.contains(name)) {
        return refuse(call, error.Exists, "A collection with name `{s}` already exists.", .{name});
    }
    try call.checkCase(namespace, name);
    if (namespace.max_collections != 0 and namespace.collections.count() >= namespace.max_collections) return error.QuotaExceeded;
    var dir = try node.dir.openDir(io, namespace.name, .{});
    defer dir.close(io);
    dir.deleteTree(io, name) catch {};
    var collection = try Collection.create(node.gpa, io, dir, name, schema, .{ .sync = node.options.sync });
    errdefer {
        collection.close();
        dir.deleteTree(io, name) catch {};
    }
    try keep(node, namespace.name, name, json);
    const meta = try Meta.create(node.gpa, json);
    errdefer meta.destroy(node.gpa);
    const entry = try node.addEntry(namespace, name, collection);
    entry.ts.store(meta, .release);
    call.res.status = 201;
    try describe(call, entry);
}

/// A declaration for a collection that was made by the node's own API.
fn declaredOf(arena: Allocator, entry: *Entry) !Declared {
    if (entry.ts.load(.acquire)) |meta| return meta.declared;
    const schema = entry.collection.schema;
    var fields: std.ArrayList(Field) = .empty;
    for (schema.fields) |name| {
        var as_column = false;
        for (schema.columns) |spec| as_column = as_column or (spec.kind == .keyword and eql(u8, spec.name, name));
        try fields.append(arena, .{ .name = name, .type = "string", .optional = true, .facet = as_column });
    }
    for (schema.columns) |spec| {
        const listed = for (fields.items) |one| {
            if (eql(u8, one.name, spec.name)) break true;
        } else false;
        if (listed) continue;
        try fields.append(arena, .{ .name = spec.name, .optional = true, .facet = spec.kind == .keyword, .type = switch (spec.kind) {
            .int => "int64",
            .float => "float",
            .keyword => "string",
            .geo => "geopoint",
        } });
    }
    return .{ .name = entry.name, .fields = fields.items };
}

fn describe(call: *Call, entry: *Entry) !void {
    const declared = try declaredOf(call.arena, entry);
    const res = call.res;
    try out(call, "{{\"created_at\":{d},\"curation_sets\":", .{declared.created_at});
    try server.text(res, try std.json.Stringify.valueAlloc(call.arena, declared.curation_sets, .{}));
    try server.text(res, ",\"default_sorting_field\":");
    try server.string(res, declared.default_sorting_field);
    try out(call, ",\"enable_nested_fields\":{},\"fields\":[", .{declared.enable_nested_fields});
    for (declared.fields, 0..) |field, at| {
        if (at > 0) try server.text(res, ",");
        try out(call, "{{\"facet\":{},\"index\":{},\"infix\":{},\"locale\":", .{ field.facet, field.index, field.infix });
        try server.string(res, field.locale);
        try server.text(res, ",\"name\":");
        try server.string(res, field.name);
        try out(call, ",\"optional\":{},\"sort\":{},\"stem\":{},\"store\":{},\"type\":", .{ field.optional, field.sort orelse (field.isNumber() or eql(u8, field.type, "bool") or eql(u8, field.type, "geopoint")), field.stem, field.store });
        try server.string(res, field.type);
        if (field.num_dim > 0) {
            const hnsw: HnswParams = field.hnsw_params orelse .{};
            try out(call, ",\"num_dim\":{d},\"hnsw_params\":{{\"M\":{d},\"ef_construction\":{d}}},\"vec_dist\":", .{ field.num_dim, hnsw.M, hnsw.ef_construction });
            try server.string(res, field.vec_dist);
        }
        try server.text(res, "}");
    }
    try server.text(res, "],\"name\":");
    try server.string(res, entry.name);
    try out(call, ",\"num_documents\":{d},\"symbols_to_index\":", .{entry.collection.stats().documents});
    try server.text(res, try std.json.Stringify.valueAlloc(call.arena, declared.symbols_to_index, .{}));
    try server.text(res, ",\"synonym_sets\":");
    try server.text(res, try std.json.Stringify.valueAlloc(call.arena, declared.synonym_sets, .{}));
    try server.text(res, ",\"token_separators\":");
    try server.text(res, try std.json.Stringify.valueAlloc(call.arena, declared.token_separators, .{}));
    try server.text(res, "}");
}

fn noCollection(call: *Call, name: []const u8, err: anyerror) anyerror {
    if (err != error.NotFound) return err;
    return refuse(call, error.NotFound, "Not found: collection `{s}`.", .{name});
}

fn describeCollection(call: *Call, name: []const u8) !void {
    const entry = call.enter(name, .read, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    try describe(call, entry);
}

fn listCollections(call: *Call) !void {
    const node = call.node;
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const paging = Params{ .base = call.req.query };
    const limit = paging.number("limit", std.math.maxInt(usize)) catch return refuse(call, error.InvalidParameter, "Limit param should be unsigned integer.", .{});
    const offset = paging.number("offset", 0) catch return refuse(call, error.InvalidParameter, "Offset param should be unsigned integer.", .{});
    // In one order, or a page would not follow the one before it.
    var listed: std.ArrayList(*Entry) = .empty;
    var entries = namespace.collections.valueIterator();
    while (entries.next()) |slot| {
        if (server.allows(access.collections, slot.*.name)) try listed.append(call.arena, slot.*);
    }
    std.sort.pdq(*Entry, listed.items, {}, struct {
        fn before(_: void, a: *Entry, b: *Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.before);
    const from = @min(offset, listed.items.len);
    try server.text(call.res, "[");
    for (listed.items[from..@min(from +| limit, listed.items.len)], 0..) |entry, at| {
        if (at > 0) try server.text(call.res, ",");
        try describe(call, entry);
    }
    try server.text(call.res, "]");
}

fn dropCollection(call: *Call, name: []const u8) !void {
    const node = call.node;
    node.lock.lockUncancelable(node.io);
    defer node.lock.unlock(node.io);
    const access = try call.accessLocked(null);
    if (access.role != .admin or !server.allows(access.collections, name)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    try namespace.checkWhole(name);
    const entry = namespace.collections.get(name) orelse return refuse(call, error.NotFound, "No collection with name `{s}` found.", .{name});
    // What it was is the answer, so it is written before it goes.
    try describe(call, entry);
    _ = namespace.collections.remove(name);
    var gone: std.ArrayList([]const u8) = .empty;
    var all = namespace.aliases.iterator();
    while (all.next()) |alias| {
        if (eql(u8, alias.value_ptr.*, name)) try gone.append(call.arena, alias.key_ptr.*);
    }
    for (gone.items) |alias| {
        const pair = namespace.aliases.fetchRemove(alias).?;
        node.gpa.free(pair.key);
        node.gpa.free(pair.value);
    }
    if (gone.items.len > 0) node.save() catch {};
    node.retireEntryLocked(entry);
}

// ---- Documents ----

const Action = enum { create, upsert, update, emplace };

fn actionOf(call: *Call) !Action {
    const given = param(call, "action") orelse return .create;
    return std.meta.stringToEnum(Action, given) orelse refuse(call, error.InvalidParameter, "Parameter `action` must be one of create, upsert, update and emplace.", .{});
}

fn typeName(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .integer => "int",
        .float, .number_string => "float",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn fits(field_type: []const u8, value: Value) bool {
    const t = field_type;
    if (eql(u8, t, "auto") or eql(u8, t, "string*") or eql(u8, t, "image")) return true;
    if (std.mem.endsWith(u8, t, "[]")) {
        if (value != .array) return false;
        if (eql(u8, t, "geopoint[]")) return true;
        for (value.array.items) |item| {
            if (!fits(t[0 .. t.len - 2], item)) return false;
        }
        return true;
    }
    if (eql(u8, t, "string")) return value == .string;
    if (eql(u8, t, "int32")) return value == .integer and std.math.cast(i32, value.integer) != null;
    if (eql(u8, t, "int64")) return value == .integer;
    if (eql(u8, t, "float")) return value == .float or value == .integer;
    if (eql(u8, t, "bool")) return value == .bool;
    if (eql(u8, t, "geopoint")) return value == .array and value.array.items.len == 2;
    if (eql(u8, t, "object")) return value == .object;
    return true;
}

/// What is done with a value of another type than its field was declared with.
const Dirty = enum { coerce_or_reject, coerce_or_drop, drop, reject };

fn dirtyOf(call: *Call) !Dirty {
    const given = param(call, "dirty_values") orelse return .coerce_or_reject;
    return std.meta.stringToEnum(Dirty, given) orelse
        refuse(call, error.InvalidParameter, "Parameter `dirty_values` must be one of: coerce_or_reject, coerce_or_drop, drop, reject.", .{});
}

/// The value as one of `field_type`, when it can be read as one: `"1937"` for a number.
fn coerced(arena: Allocator, field_type: []const u8, value: Value) Allocator.Error!?Value {
    if (fits(field_type, value)) return value;
    if (std.mem.endsWith(u8, field_type, "[]")) {
        if (value != .array) return null;
        var items = std.json.Array.init(arena);
        for (value.array.items) |item| try items.append(try coerced(arena, field_type[0 .. field_type.len - 2], item) orelse return null);
        return .{ .array = items };
    }
    if (eql(u8, field_type, "string")) return switch (value) {
        .integer => |n| .{ .string = try std.fmt.allocPrint(arena, "{d}", .{n}) },
        .float => |n| .{ .string = try std.fmt.allocPrint(arena, "{d}", .{n}) },
        .number_string => |text| .{ .string = text },
        .bool => |yes| .{ .string = if (yes) "true" else "false" },
        else => null,
    };
    if (eql(u8, field_type, "int32") or eql(u8, field_type, "int64")) return switch (value) {
        .string => |text| .{ .integer = std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 10) catch return null },
        // Doubles from here on are further apart than one.
        .float => |n| if (@abs(n) < 9007199254740992) .{ .integer = @intFromFloat(n) } else null,
        .bool => |yes| .{ .integer = @intFromBool(yes) },
        else => null,
    };
    if (eql(u8, field_type, "float")) return switch (value) {
        .string => |text| number: {
            const n = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch return null;
            break :number if (std.math.isFinite(n)) .{ .float = n } else null;
        },
        .bool => |yes| .{ .float = if (yes) 1 else 0 },
        else => null,
    };
    if (eql(u8, field_type, "bool")) return switch (value) {
        .string => |text| if (std.ascii.eqlIgnoreCase(text, "true")) .{ .bool = true } else if (std.ascii.eqlIgnoreCase(text, "false")) .{ .bool = false } else null,
        .integer => |n| if (n == 0 or n == 1) .{ .bool = n == 1 } else null,
        else => null,
    };
    return null;
}

/// A document ready to be put, or why it cannot be.
const Ready = union(enum) {
    document: struct { json: []const u8, id: []const u8 },
    refused: struct { status: u16, message: []const u8 },
};

fn refusal(arena: Allocator, status: u16, comptime fmt: []const u8, args: anytype) !Ready {
    return .{ .refused = .{ .status = status, .message = try std.fmt.allocPrint(arena, fmt, args) } };
}

/// Writes an object, with `id` first when it is given one that the object lacks.
fn writeObject(arena: Allocator, object: std.json.ObjectMap, id: ?[]const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(arena, '{');
    var first = true;
    if (id) |text| {
        try buf.appendSlice(arena, "\"id\":");
        try buf.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, text, .{}));
        first = false;
    }
    var members = object.iterator();
    while (members.next()) |member| {
        if (id != null and eql(u8, member.key_ptr.*, "id")) continue;
        if (!first) try buf.append(arena, ',');
        first = false;
        try buf.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, member.key_ptr.*, .{}));
        try buf.append(arena, ':');
        try buf.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, member.value_ptr.*, .{}));
    }
    try buf.append(arena, '}');
    return buf.items;
}

/// Fast zero-DOM JSON scanner/validator for `action == .upsert` bulk imports.
/// Returns `Ready.document` on clean valid objects, or `null` to fall back to the full
/// `std.json.Value` path (which handles rewrites, escapes in keys/ids, and detailed error messages).
/// Where the first byte from `from` on is that may end or bend a JSON string (a quote, a
/// backslash or a control character), or some place before it near the end of `s`.
fn plainUntil(s: []const u8, from: usize) usize {
    const Chunk = @Vector(16, u8);
    var at = from;
    while (at + 16 <= s.len) : (at += 16) {
        const chunk: Chunk = s[at..][0..16].*;
        const special = (chunk == @as(Chunk, @splat('"'))) | (chunk == @as(Chunk, @splat('\\'))) | (chunk < @as(Chunk, @splat(0x20)));
        const mask: u16 = @bitCast(special);
        if (mask != 0) return at + @ctz(mask);
    }
    return at;
}

const FastJson = struct {
    s: []const u8,
    pos: usize = 0,

    inline fn ws(self: *FastJson) void {
        while (self.pos < self.s.len) : (self.pos += 1) {
            switch (self.s[self.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    inline fn take(self: *FastJson, c: u8) bool {
        if (self.pos >= self.s.len or self.s[self.pos] != c) return false;
        self.pos += 1;
        return true;
    }

    /// Reads a plain string with no backslash escapes (used for keys and `id`).
    fn plainString(self: *FastJson) ?[]const u8 {
        if (!self.take('"')) return null;
        const start = self.pos;
        while (self.pos < self.s.len) : (self.pos += 1) {
            const c = self.s[self.pos];
            if (c == '"') {
                const slice = self.s[start..self.pos];
                self.pos += 1;
                return slice;
            }
            if (c == '\\' or c < 0x20) return null;
        }
        return null;
    }

    /// Skips any valid JSON string (including escape sequences).
    fn skipString(self: *FastJson) bool {
        if (!self.take('"')) return false;
        while (self.pos < self.s.len) {
            self.pos = plainUntil(self.s, self.pos);
            if (self.pos >= self.s.len) return false;
            const c = self.s[self.pos];
            if (c == '"') {
                self.pos += 1;
                return true;
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.s.len) return false;
                const esc = self.s[self.pos];
                switch (esc) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => self.pos += 1,
                    'u' => {
                        if (self.pos + 5 > self.s.len) return false;
                        for (self.s[self.pos + 1 .. self.pos + 5]) |h| {
                            if (!std.ascii.isHex(h)) return false;
                        }
                        self.pos += 5;
                    },
                    else => return false,
                }
                continue;
            }
            if (c < 0x20) return false;
            self.pos += 1;
        }
        return false;
    }

    /// Skips a JSON number and returns `.int`, `.float`, or `null` if invalid.
    fn skipNumber(self: *FastJson) ?enum { int, float } {
        const start = self.pos;
        if (self.pos < self.s.len and self.s[self.pos] == '-') self.pos += 1;
        if (self.pos >= self.s.len) return null;
        if (self.s[self.pos] == '0') {
            self.pos += 1;
        } else if (self.s[self.pos] >= '1' and self.s[self.pos] <= '9') {
            while (self.pos < self.s.len and self.s[self.pos] >= '0' and self.s[self.pos] <= '9') self.pos += 1;
        } else return null;
        var is_float = false;
        if (self.pos < self.s.len and self.s[self.pos] == '.') {
            is_float = true;
            self.pos += 1;
            const fstart = self.pos;
            while (self.pos < self.s.len and self.s[self.pos] >= '0' and self.s[self.pos] <= '9') self.pos += 1;
            if (self.pos == fstart) return null;
        }
        if (self.pos < self.s.len and (self.s[self.pos] == 'e' or self.s[self.pos] == 'E')) {
            is_float = true;
            self.pos += 1;
            if (self.pos < self.s.len and (self.s[self.pos] == '+' or self.s[self.pos] == '-')) self.pos += 1;
            const estart = self.pos;
            while (self.pos < self.s.len and self.s[self.pos] >= '0' and self.s[self.pos] <= '9') self.pos += 1;
            if (self.pos == estart) return null;
        }
        if (!is_float) {
            // Make sure integer fits in i64 like std.json.Value.integer.
            if (self.pos - start >= 19) {
                _ = std.fmt.parseInt(i64, self.s[start..self.pos], 10) catch return null;
            }
            return .int;
        }
        return .float;
    }

    fn skipLiteral(self: *FastJson, lit: []const u8) bool {
        if (self.pos + lit.len > self.s.len) return false;
        if (!std.mem.eql(u8, self.s[self.pos..][0..lit.len], lit)) return false;
        self.pos += lit.len;
        return true;
    }

    fn skipValue(self: *FastJson, depth: u8) bool {
        if (depth > 32) return false;
        self.ws();
        if (self.pos >= self.s.len) return false;
        return switch (self.s[self.pos]) {
            '"' => self.skipString(),
            't' => self.skipLiteral("true"),
            'f' => self.skipLiteral("false"),
            'n' => self.skipLiteral("null"),
            '-', '0'...'9' => self.skipNumber() != null,
            '[' => blk: {
                self.pos += 1;
                self.ws();
                if (self.take(']')) break :blk true;
                while (true) {
                    if (!self.skipValue(depth + 1)) break :blk false;
                    self.ws();
                    if (self.take(']')) break :blk true;
                    if (!self.take(',')) break :blk false;
                }
            },
            '{' => blk: {
                self.pos += 1;
                self.ws();
                if (self.take('}')) break :blk true;
                while (true) {
                    self.ws();
                    if (!self.skipString()) break :blk false;
                    self.ws();
                    if (!self.take(':')) break :blk false;
                    if (!self.skipValue(depth + 1)) break :blk false;
                    self.ws();
                    if (self.take('}')) break :blk true;
                    if (!self.take(',')) break :blk false;
                }
            },
            else => false,
        };
    }

    fn validateField(self: *FastJson, field: Field) bool {
        self.ws();
        if (self.pos >= self.s.len) return false;
        if (self.s[self.pos] == 'n') {
            if (!self.skipLiteral("null")) return false;
            return field.optional;
        }
        const t = field.type;
        if (eql(u8, t, "string")) return self.skipString();
        if (eql(u8, t, "int32") or eql(u8, t, "int64")) return (self.skipNumber() orelse return false) == .int;
        if (eql(u8, t, "float")) return self.skipNumber() != null;
        if (eql(u8, t, "bool")) return if (self.s[self.pos] == 't') self.skipLiteral("true") else self.skipLiteral("false");
        if (eql(u8, t, "geopoint")) {
            if (!self.take('[')) return false;
            self.ws();
            if (self.skipNumber() == null) return false;
            self.ws();
            if (!self.take(',')) return false;
            self.ws();
            if (self.skipNumber() == null) return false;
            self.ws();
            return self.take(']');
        }
        if (eql(u8, t, "string[]")) {
            if (!self.take('[')) return false;
            self.ws();
            if (self.take(']')) return true;
            while (true) {
                self.ws();
                if (!self.skipString()) return false;
                self.ws();
                if (self.take(']')) return true;
                if (!self.take(',')) return false;
            }
        }
        if (eql(u8, t, "auto") or eql(u8, t, "string*") or eql(u8, t, "image")) return self.skipValue(0);
        return false;
    }
};

fn readyFast(declared: Declared, line: []const u8) ?Ready {
    if (declared.enable_nested_fields or declared.fields.len > 64) return null;
    var p = FastJson{ .s = line };
    p.ws();
    if (!p.take('{')) return null;
    p.ws();
    if (p.take('}')) return null; // missing id

    var id: ?[]const u8 = null;
    var seen: u64 = 0;
    while (true) {
        p.ws();
        const key = p.plainString() orelse return null;
        p.ws();
        if (!p.take(':')) return null;
        p.ws();
        if (eql(u8, key, "id")) {
            const given = p.plainString() orelse return null;
            if (given.len == 0 or !search.document.addressable(given)) return null;
            id = given;
        } else {
            var matched = false;
            for (declared.fields, 0..) |field, fi| {
                if (eql(u8, field.name, key)) {
                    matched = true;
                    if (!p.validateField(field)) return null;
                    seen |= @as(u64, 1) << @intCast(fi);
                    break;
                }
            }
            if (!matched) {
                if (!p.skipValue(0)) return null;
            }
        }
        p.ws();
        if (p.take('}')) break;
        if (!p.take(',')) return null;
    }
    p.ws();
    if (p.pos != line.len) return null;
    const final_id = id orelse return null;
    for (declared.fields, 0..) |field, fi| {
        if (field.optional or eql(u8, field.name, "id") or std.mem.indexOfAny(u8, field.name, "*.") != null) continue;
        if (seen & (@as(u64, 1) << @intCast(fi)) == 0) return null;
    }
    return .{ .document = .{ .json = line, .id = final_id } };
}

/// Checks a document against the declaration and gives it an id if it has none. With
/// `update` or `emplace` it is laid over the document of that id, if there is one.
fn ready(arena: Allocator, entry: *Entry, declared: Declared, line: []const u8, action: Action, fixed_id: ?[]const u8, dirty: Dirty) !Ready {
    if (action == .upsert and fixed_id == null) {
        if (readyFast(declared, line)) |fast| return fast;
    }
    if (search.document.nestedDeeper(line, search.document.max_depth)) return refusal(arena, 400, "Bad JSON: nested too deep.", .{});
    const parsed = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refusal(arena, 400, "Bad JSON: not a properly formed document.", .{}),
    };
    if (parsed != .object) return refusal(arena, 400, "Bad JSON: not a properly formed document.", .{});
    var object = parsed.object;
    var id: ?[]const u8 = fixed_id;
    var rewrite = false;
    if (object.get("id")) |given| {
        if (given != .string) return refusal(arena, 400, "Document's `id` field should be a string.", .{});
        if (given.string.len == 0) return refusal(arena, 400, "The `id` should not be empty.", .{});
        if (id == null) {
            if (!search.document.addressable(given.string)) return refusal(arena, 400, "The `id` cannot be `.` or `..`: no address can name such a document.", .{});
            id = given.string;
        }
    } else if (id == null) {
        if (action == .update) return refusal(arena, 400, "For update, the `id` key must be provided.", .{});
        var random: [8]u8 = undefined;
        entry.node.io.randomSecure(&random) catch return error.OutOfMemory;
        id = try arena.dupe(u8, &std.fmt.bytesToHex(random, .lower));
        rewrite = true;
    } else rewrite = true;

    const existing: ?[]const u8 = if (action == .upsert) null else try entry.collection.get(arena, id.?);
    switch (action) {
        .create => if (existing != null) return refusal(arena, 409, "A document with id {s} already exists.", .{id.?}),
        .update => if (existing == null) return refusal(arena, 404, "Could not find a document with id: {s}", .{id.?}),
        else => {},
    }
    if ((action == .update or action == .emplace) and existing != null) {
        // What is given is laid over what is there.
        const before = std.json.parseFromSliceLeaky(Value, arena, existing.?, .{}) catch return error.OutOfMemory;
        object = (try mergePatch(arena, before, .{ .object = object })).object;
        rewrite = true;
    }
    for (declared.fields) |field| {
        if (eql(u8, field.name, "id") or std.mem.indexOfScalar(u8, field.name, '*') != null) continue;
        const value = (try search.document.getPath(arena, .{ .object = object }, field.name)) orelse {
            if (field.optional) continue;
            return refusal(arena, 400, "Field `{s}` has been declared in the schema, but is not found in the document.", .{field.name});
        };
        if (value == .null) {
            if (field.optional) continue;
            return refusal(arena, 400, "Field `{s}` must be {s}.", .{ field.name, article(field.type) });
        }
        if (fits(field.type, value)) continue;
        // Only a member of the document itself is put right, not one inside another.
        const slot = object.getPtr(field.name);
        if (slot != null and (dirty == .coerce_or_reject or dirty == .coerce_or_drop)) {
            if (try coerced(arena, field.type, value)) |right| {
                slot.?.* = right;
                rewrite = true;
                continue;
            }
        }
        if (slot != null and field.optional and (dirty == .coerce_or_drop or dirty == .drop)) {
            _ = object.orderedRemove(field.name);
            rewrite = true;
            continue;
        }
        return refusal(arena, 400, "Field `{s}` must be {s}.", .{ field.name, article(field.type) });
    }
    const json = if (rewrite) try writeObject(arena, object, id) else line;
    return .{ .document = .{ .json = json, .id = id.? } };
}

/// A change laid over a value, as RFC 7386 has it: an object member by member, however deep,
/// `null` taking a member away, and anything else in the place of what was there.
fn mergePatch(arena: Allocator, before: Value, change: Value) Allocator.Error!Value {
    if (change != .object) return change;
    var merged: std.json.ObjectMap = if (before == .object) before.object else .empty;
    var members = change.object.iterator();
    while (members.next()) |member| {
        const name = member.key_ptr.*;
        if (member.value_ptr.* == .null) {
            _ = merged.orderedRemove(name);
            continue;
        }
        const laid = try mergePatch(arena, merged.get(name) orelse .null, member.value_ptr.*);
        try merged.put(arena, name, laid);
    }
    return .{ .object = merged };
}

fn article(field_type: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "string", "a string" },   .{ "string[]", "an array" },   .{ "int32", "an int32" },      .{ "int64", "an int64" },
        .{ "float", "a float" },     .{ "bool", "a bool" },         .{ "geopoint", "a geopoint" }, .{ "object", "an object" },
        .{ "int32[]", "an array" },  .{ "int64[]", "an array" },    .{ "float[]", "an array" },    .{ "bool[]", "an array" },
        .{ "object[]", "an array" }, .{ "geopoint[]", "an array" },
    };
    for (table) |pair| {
        if (eql(u8, pair[0], field_type)) return pair[1];
    }
    return "of its type";
}

fn hasAutoField(declared: Declared) bool {
    for (declared.fields) |field| {
        if (eql(u8, field.name, ".*") or eql(u8, field.type, "auto")) return true;
    }
    return false;
}

fn hasObjectField(declared: Declared) bool {
    if (hasAutoField(declared)) return true;
    if (!declared.enable_nested_fields) return false;
    for (declared.fields) |field| {
        if (eql(u8, field.type, "object") or eql(u8, field.type, "object[]")) return true;
    }
    return false;
}

fn inferLeafType(val: Value, in_array: bool) ?[]const u8 {
    return switch (val) {
        .string => if (in_array) "string[]" else "string",
        .integer => if (in_array) "int64[]" else "int64",
        .float => if (in_array) "float[]" else "float",
        .bool => if (in_array) "bool[]" else "bool",
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .null) continue;
                switch (item) {
                    .string => break :blk "string[]",
                    .integer => break :blk "int64[]",
                    .float => break :blk "float[]",
                    .bool => break :blk "bool[]",
                    else => break :blk null,
                }
            }
            break :blk null;
        },
        else => null,
    };
}

fn collectNestedFields(
    arena: Allocator,
    fields: *std.ArrayList(Field),
    parent: Field,
    prefix: []const u8,
    val: Value,
    in_array: bool,
    depth: usize,
) !void {
    if (depth >= 8 or fields.items.len >= 128) return;
    switch (val) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |kv| {
                const sub_path = try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, kv.key_ptr.* });
                const child = kv.value_ptr.*;
                switch (child) {
                    .object => try collectNestedFields(arena, fields, parent, sub_path, child, in_array, depth + 1),
                    .array => |arr| {
                        var has_obj = false;
                        for (arr.items) |item| {
                            if (item == .object) {
                                has_obj = true;
                                try collectNestedFields(arena, fields, parent, sub_path, item, true, depth + 1);
                            }
                        }
                        if (!has_obj) {
                            if (inferLeafType(child, true)) |t| try addDiscoveredField(arena, fields, parent, sub_path, t);
                        }
                    },
                    else => {
                        if (inferLeafType(child, in_array)) |t| try addDiscoveredField(arena, fields, parent, sub_path, t);
                    },
                }
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (item == .object) try collectNestedFields(arena, fields, parent, prefix, item, true, depth + 1);
            }
        },
        else => {},
    }
}

fn addDiscoveredField(arena: Allocator, fields: *std.ArrayList(Field), parent: Field, path: []const u8, field_type: []const u8) !void {
    if (fields.items.len >= 128) return;
    for (fields.items) |existing| {
        if (eql(u8, existing.name, path)) return;
    }
    try fields.append(arena, .{
        .name = path,
        .type = field_type,
        .facet = parent.facet,
        .optional = true,
        .index = parent.index,
        .sort = parent.sort,
        .infix = parent.infix,
        .locale = parent.locale,
        .stem = parent.stem,
        .store = parent.store,
    });
}

/// Discovers any new dotted subfields under declared `object` / `object[]` fields and
/// atomically rebuilds the collection schema so they are indexed immediately.
/// Caller holds `entry.writer`.
fn maybeExpandNestedFields(call: *Call, entry: *Entry, declared_in: Declared, docs_json: []const []const u8) !void {
    if (!hasObjectField(declared_in) or docs_json.len == 0) return;
    const arena = call.arena;
    var fields: std.ArrayList(Field) = .empty;
    try fields.appendSlice(arena, declared_in.fields);
    const before = fields.items.len;
    for (docs_json) |raw| {
        const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch continue;
        if (parsed != .object) continue;
        for (declared_in.fields) |parent| {
            if (eql(u8, parent.name, ".*")) {
                var it = parsed.object.iterator();
                while (it.next()) |kv| {
                    const k = kv.key_ptr.*;
                    if (eql(u8, k, "id")) continue;
                    if (inferLeafType(kv.value_ptr.*, false)) |t| {
                        try addDiscoveredField(arena, &fields, parent, k, t);
                    }
                }
                continue;
            }
            const is_obj = eql(u8, parent.type, "object");
            const is_obj_arr = eql(u8, parent.type, "object[]");
            if (!is_obj and !is_obj_arr) continue;
            const child = parsed.object.get(parent.name) orelse continue;
            try collectNestedFields(arena, &fields, parent, parent.name, child, is_obj_arr, 0);
        }
    }
    if (fields.items.len == before) return;
    var updated = declared_in;
    updated.name = entry.name;
    updated.fields = fields.items;
    try rebuildEntry(call, entry, updated);
}

fn putDocument(call: *Call, name: []const u8) !void {
    const action = try actionOf(call);
    var room: u64 = 0;
    const entry = call.enter(name, .write, &room) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    const one = try ready(call.arena, entry, declared, std.mem.trim(u8, call.req.body, " \t\r\n"), action, null, try dirtyOf(call));
    switch (one) {
        .refused => |why| {
            call.res.status = why.status;
            try server.text(call.res, "{\"message\":");
            try server.string(call.res, why.message);
            return server.text(call.res, "}");
        },
        .document => |doc| {
            if (room == 0 and try entry.collection.get(call.arena, doc.id) == null) return error.QuotaExceeded;
            try entry.collection.put(doc.json);
            try entry.collection.commit();
            try entry.collection.refresh();
            server.add(&entry.generation, 1);
            try maybeExpandNestedFields(call, entry, declared, &.{doc.json});
            call.counted(entry.namespace, 1, 0);
            call.res.status = 201;
            try server.text(call.res, doc.json);
        },
    }
}

fn patchDocument(call: *Call, name: []const u8, id: []const u8) !void {
    const entry = call.enter(name, .write, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    const one = try ready(call.arena, entry, declared, std.mem.trim(u8, call.req.body, " \t\r\n"), .update, id, try dirtyOf(call));
    switch (one) {
        .refused => |why| {
            call.res.status = why.status;
            try server.text(call.res, "{\"message\":");
            try server.string(call.res, why.message);
            return server.text(call.res, "}");
        },
        .document => |doc| {
            try entry.collection.put(doc.json);
            try entry.collection.commit();
            try entry.collection.refresh();
            server.add(&entry.generation, 1);
            try maybeExpandNestedFields(call, entry, declared, &.{doc.json});
            try server.text(call.res, doc.json);
        },
    }
}

/// Updates all documents matching `filter_by` by merging the JSON patch body into each.
fn patchMany(call: *Call, name: []const u8) !void {
    const entry = call.enter(name, .write, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    const filter_text = param(call, "filter_by") orelse "";
    if (filter_text.len == 0) return refuse(call, error.InvalidParameter, "Parameter `filter_by` must be provided.", .{});
    const filter = try filterOf(call, declared, filter_text);
    const patch_body = std.mem.trim(u8, call.req.body, " \t\r\n");
    const parsed_patch = std.json.parseFromSliceLeaky(Value, call.arena, patch_body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
    };
    if (parsed_patch != .object) return refuse(call, error.InvalidBody, "Bad JSON.", .{});
    const dirty = try dirtyOf(call);

    var updated: u64 = 0;
    {
        try call.lockWriter(entry);
        defer entry.writer.unlock(call.node.io);
        var scratch = std.heap.ArenaAllocator.init(call.node.gpa);
        defer scratch.deinit();
        var ids: std.ArrayList([]const u8) = .empty;
        var offset: usize = 0;
        while (true) {
            const found = try entry.collection.find(call.arena, "", .{ .filter = filter, .limit = 1000, .offset = offset });
            for (found.hits) |hit| {
                const id = try idOf(call.arena, hit.document) orelse continue;
                try ids.append(call.arena, id);
            }
            if (found.hits.len < 1000) break;
            offset += found.hits.len;
        }
        for (ids.items) |id| {
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            const one = try ready(a, entry, declared, patch_body, .update, id, dirty);
            switch (one) {
                .refused => |why| {
                    call.res.status = why.status;
                    try server.text(call.res, "{\"message\":");
                    try server.string(call.res, why.message);
                    return server.text(call.res, "}");
                },
                .document => |doc| {
                    try entry.collection.put(doc.json);
                    updated += 1;
                },
            }
        }
        if (updated > 0) {
            try entry.collection.commit();
            try entry.collection.refresh();
            server.add(&entry.generation, 1);
        }
    }
    try out(call, "{{\"num_updated\":{d}}}", .{updated});
}

fn operations(call: *Call, rest: []const []const u8) !void {
    if (call.req.method != .POST) return error.MethodNotAllowed;
    const node = call.node;
    const io = node.io;
    if (rest.len == 2 and eql(u8, rest[0], "cache") and eql(u8, rest[1], "clear")) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        var entries = namespace.collections.valueIterator();
        while (entries.next()) |slot| server.add(&slot.*.generation, 1);
        return server.text(call.res, "{\"success\":true}");
    }
    if (rest.len == 1 and eql(u8, rest[0], "snapshot")) {
        const snap_path = param(call, "snapshot_path") orelse "";
        const snap_name = std.fs.path.basename(snap_path);
        if (snap_name.len == 0 or !server.validName(snap_name)) {
            return refuse(call, error.InvalidParameter, "Parameter `snapshot_path` must end with a valid snapshot name.", .{});
        }
        const ns_name = blk: {
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            const access = try call.accessLocked(null);
            if (!access.root) return error.Forbidden;
            break :blk try call.arena.dupe(u8, access.namespace);
        };
        var col_names: std.ArrayList([]const u8) = .empty;
        {
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            const ns = node.namespaces.get(ns_name) orelse return error.NotFound;
            var it = ns.collections.keyIterator();
            while (it.next()) |k| try col_names.append(call.arena, try call.arena.dupe(u8, k.*));
            if (ns.damaged.count() > 0) return error.Unavailable;
        }
        for (col_names.items) |cname| {
            const entry = call.enter(cname, .read, null) catch |err| switch (err) {
                // Dropped since the names were read.
                error.NotFound => continue,
                else => return err,
            };
            defer entry.release();
            try call.lockWriter(entry);
            defer entry.writer.unlock(io);
            if (entry.dropped.load(.acquire)) continue;
            var dst_buf: [320]u8 = undefined;
            const dst = try std.fmt.bufPrint(&dst_buf, server.snapshots_dir ++ "/{s}/{s}/{s}", .{ ns_name, snap_name, cname });
            _ = try node.snapshot(call.arena, entry, dst);
        }
        return server.text(call.res, "{\"success\":true}");
    }
    return error.NotFound;
}

fn importDocuments(call: *Call, name: []const u8) !void {
    const action = try actionOf(call);
    const dirty = try dirtyOf(call);
    var room: u64 = 0;
    const entry = call.enter(name, .write, &room) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    const res = call.res;
    res.content_type = "text/plain; charset=utf-8";
    var put: u64 = 0;
    {
        try call.lockWriter(entry);
        defer entry.writer.unlock(call.node.io);
        var scratch = std.heap.ArenaAllocator.init(call.node.gpa);
        defer scratch.deinit();
        var batch = entry.collection.beginBatch();
        batch.room = room;
        defer batch.end();
        const use_batch = action == .upsert;
        const by_id = eql(u8, entry.collection.schema.id, "id");
        const fast_create = action == .create and !hasObjectField(declared);
        const scan_nested = hasObjectField(declared);
        const return_id = if (param(call, "return_id")) |v| eql(u8, v, "true") else false;
        const return_doc = if (param(call, "return_doc")) |v| eql(u8, v, "true") else false;
        var nested_samples: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, call.req.body, '\n');
        var first = true;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            _ = scratch.reset(.retain_capacity);
            if (!first) try server.text(res, "\n");
            first = false;
            if (fast_create) {
                if (readyFast(declared, line)) |fast| {
                    const doc = fast.document;
                    if (batch.putIfAbsent(doc.id, doc.json)) |inserted| {
                        if (inserted) {
                            put += 1;
                            if (!return_id and !return_doc) {
                                try server.text(res, "{\"success\":true}");
                            } else {
                                try server.text(res, "{\"success\":true");
                                if (return_id) {
                                    try server.text(res, ",\"id\":");
                                    try server.string(res, doc.id);
                                }
                                if (return_doc) {
                                    try server.text(res, ",\"document\":");
                                    try server.text(res, doc.json);
                                }
                                try server.text(res, "}");
                            }
                        } else {
                            try out(call, "{{\"code\":409,\"document\":", .{});
                            try server.string(res, line);
                            try server.text(res, ",\"error\":\"A document with id ");
                            try server.text(res, doc.id);
                            try server.text(res, " already exists.\",\"success\":false}");
                        }
                        continue;
                    } else |err| {
                        if (err == error.OutOfMemory) return err;
                        const full = err == error.QuotaExceeded;
                        try out(call, "{{\"code\":{d},\"document\":", .{@as(u16, if (full) 403 else 400)});
                        try server.string(res, line);
                        try out(call, ",\"error\":\"{s}\",\"success\":false}}", .{if (full) "The namespace is at its limit." else @errorName(err)});
                        continue;
                    }
                }
                // Release held batch lock before slow `ready()` calls `collection.get()`.
                batch.end();
            }
            const one: Ready = try ready(scratch.allocator(), entry, declared, line, action, null, dirty);
            switch (one) {
                .document => |doc| {
                    const put_res = if (by_id) batch.putValidated(doc.id, doc.json) else batch.put(doc.json);
                    // The next one may have to be read before it is laid over another.
                    if (!use_batch) batch.end();
                    if (put_res) {
                        put += 1;
                        if (scan_nested) try nested_samples.append(call.arena, try call.arena.dupe(u8, doc.json));
                        if (!return_id and !return_doc) {
                            try server.text(res, "{\"success\":true}");
                        } else {
                            try server.text(res, "{\"success\":true");
                            if (return_id) {
                                try server.text(res, ",\"id\":");
                                try server.string(res, doc.id);
                            }
                            if (return_doc) {
                                try server.text(res, ",\"document\":");
                                try server.text(res, doc.json);
                            }
                            try server.text(res, "}");
                        }
                        continue;
                    } else |err| {
                        if (err == error.OutOfMemory) return err;
                        const full = err == error.QuotaExceeded;
                        try out(call, "{{\"code\":{d},\"document\":", .{@as(u16, if (full) 403 else 400)});
                        try server.string(res, line);
                        try out(call, ",\"error\":\"{s}\",\"success\":false}}", .{if (full) "The namespace is at its limit." else @errorName(err)});
                    }
                },
                .refused => |why| {
                    try out(call, "{{\"code\":{d},\"document\":", .{why.status});
                    try server.string(res, line);
                    try server.text(res, ",\"error\":");
                    try server.string(res, why.message);
                    try server.text(res, ",\"success\":false}");
                },
            }
        }
        batch.end();
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        if (nested_samples.items.len > 0) try maybeExpandNestedFields(call, entry, declared, nested_samples.items);
    }
    call.counted(entry.namespace, put, 0);
}

fn noDocument(call: *Call, id: []const u8) anyerror {
    return refuse(call, error.NotFound, "Could not find a document with id: {s}", .{id});
}

fn getDocument(call: *Call, name: []const u8, id: []const u8) !void {
    const entry = call.enter(name, .document, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    flushDestAnalytics(call.node, entry.namespace, entry.name);
    const found = try entry.collection.get(call.arena, id) orelse return noDocument(call, id);
    const shape = try Shape.with(call.arena, try declaredOf(call.arena, entry), param(call, "include_fields"), param(call, "exclude_fields"));
    try server.text(call.res, try shape.of(call.arena, found));
}

fn deleteDocument(call: *Call, name: []const u8, id: []const u8) !void {
    const entry = call.enter(name, .write, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    const found = try entry.collection.get(call.arena, id) orelse return noDocument(call, id);
    _ = try entry.collection.delete(id);
    try entry.collection.commit();
    try entry.collection.refresh();
    server.add(&entry.generation, 1);
    call.counted(entry.namespace, 0, 1);
    try server.text(call.res, found);
}

fn idOf(arena: Allocator, document: []const u8) !?[]const u8 {
    return search.document.idOf(arena, .{ .id = "id", .fields = &.{} }, document);
}

/// Removes the documents a filter passes, or all of them.
fn deleteMany(call: *Call, name: []const u8) !void {
    const entry = call.enter(name, .write, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    const everything = if (param(call, "truncate")) |flag| eql(u8, flag, "true") else false;
    const filter_text = param(call, "filter_by") orelse "";
    if (!everything and filter_text.len == 0) return refuse(call, error.InvalidParameter, "Parameter `filter_by` or `truncate` must be provided.", .{});
    var filter: ?search.filter.Expr = null;
    if (!everything) filter = try filterOf(call, declared, filter_text);
    var deleted: u64 = 0;
    {
        try call.lockWriter(entry);
        defer entry.writer.unlock(call.node.io);
        var scratch = std.heap.ArenaAllocator.init(call.node.gpa);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            const found = try entry.collection.find(a, "", .{ .filter = filter, .limit = 1000 });
            if (found.hits.len == 0) break;
            const before = deleted;
            for (found.hits) |hit| {
                // By the name the collection has for it, which need not be `id`.
                const id = try search.document.idOf(a, entry.collection.schema, hit.document) orelse continue;
                if (try entry.collection.delete(id)) deleted += 1;
            }
            if (deleted == before) break;
            try entry.collection.commit();
            try entry.collection.refresh();
        }
        server.add(&entry.generation, 1);
    }
    call.counted(entry.namespace, 0, deleted);
    try out(call, "{{\"num_deleted\":{d}}}", .{deleted});
}

fn exportDocuments(call: *Call, name: []const u8) !void {
    const entry = call.enter(name, .documents, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    const declared = try declaredOf(call.arena, entry);
    const res = call.res;
    res.content_type = "text/plain; charset=utf-8";
    const shape = try Shape.with(call.arena, declared, param(call, "include_fields"), param(call, "exclude_fields"));
    var first = true;
    if (param(call, "filter_by")) |filter_text| if (filter_text.len > 0) {
        const filter = try filterOf(call, declared, filter_text);
        var offset: usize = 0;
        while (true) {
            const found = try entry.collection.find(call.arena, "", .{ .filter = filter, .limit = 1000, .offset = offset });
            for (found.hits) |hit| {
                if (!first) try server.text(res, "\n");
                first = false;
                try server.text(res, try shape.of(call.arena, hit.document));
            }
            if (found.hits.len < 1000) return;
            offset += found.hits.len;
        }
    };
    var cursor: ?search.collection.Cursor = null;
    while (true) {
        const page = try entry.collection.page(call.arena, cursor, 10_000, 8 << 20);
        for (page.documents) |one| {
            if (!first) try server.text(res, "\n");
            first = false;
            try server.text(res, try shape.of(call.arena, one));
        }
        cursor = page.next orelse return;
    }
}

/// Which members of a document are returned.
const Shape = struct {
    include: []const u8 = "",
    exclude: []const u8 = "",

    /// Fields declared with `store: false` are searched and never shown.
    fn with(arena: Allocator, declared: Declared, include: ?[]const u8, exclude: ?[]const u8) !Shape {
        var out_list: std.ArrayList(u8) = .empty;
        try out_list.appendSlice(arena, exclude orelse "");
        for (declared.fields) |field| if (!field.store) try out_list.print(arena, ",{s}", .{field.name});
        return .{ .include = include orelse "", .exclude = out_list.items };
    }

    fn of(self: Shape, arena: Allocator, document: []const u8) ![]const u8 {
        if (self.include.len == 0 and self.exclude.len == 0) return document;
        const parsed = std.json.parseFromSliceLeaky(Value, arena, document, .{}) catch return document;
        if (parsed != .object) return document;
        const left = try search.document.shaped(arena, parsed.object, "", try names(arena, self.include), try names(arena, self.exclude));
        return std.json.Stringify.valueAlloc(arena, Value{ .object = left }, .{});
    }

    fn names(arena: Allocator, list: []const u8) ![]const []const u8 {
        var out_list: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |part| try out_list.append(arena, part);
        return out_list.items;
    }
};

// ---- Changing a collection ----

const FieldChange = struct {
    name: []const u8 = "",
    drop: bool = false,
    type: []const u8 = "string",
    facet: bool = false,
    optional: bool = false,
    index: bool = true,
    sort: ?bool = null,
    infix: bool = false,
    locale: []const u8 = "",
    stem: bool = false,
    store: bool = true,
    num_dim: u16 = 0,
    vec_dist: []const u8 = "cosine",
    hnsw_params: ?HnswParams = null,
};

const Patch = struct {
    fields: []const FieldChange = &.{},
    synonym_sets: ?[]const []const u8 = null,
    curation_sets: ?[]const []const u8 = null,
};

fn sameSchema(a: search.collection.Schema, b: search.collection.Schema) bool {
    if (a.fields.len != b.fields.len or a.columns.len != b.columns.len or a.vectors.len != b.vectors.len) return false;
    if (a.text.stem != b.text.stem or a.text.split != b.text.split) return false;
    if (!eql(u8, a.text.separators, b.text.separators) or !eql(u8, a.text.index_symbols, b.text.index_symbols)) return false;
    for (a.fields, b.fields) |x, y| if (!eql(u8, x, y)) return false;
    for (a.columns, b.columns) |x, y| if (x.kind != y.kind or !eql(u8, x.name, y.name)) return false;
    for (a.vectors, b.vectors) |x, y| if (x.dims != y.dims or x.metric != y.metric or x.quantization != y.quantization or !eql(u8, x.name, y.name)) return false;
    return true;
}

/// Adds and drops fields, and says which sets a collection reads. A change to what is
/// indexed makes the collection again from its own documents, beside the one being
/// searched, and puts it in its place in one step. The sets alone are only written beside
/// it. See `rebuildEntry` for what stays.
fn patchCollection(call: *Call, name: []const u8) !void {
    const node = call.node;
    const io = node.io;
    const patch = std.json.parseFromSliceLeaky(Patch, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
    };
    const entry = call.enter(name, .write, null) catch |err| return noCollection(call, name, err);
    defer entry.release();
    {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
    }
    try call.lockWriter(entry);
    defer entry.writer.unlock(io);
    if (entry.dropped.load(.acquire)) return noCollection(call, name, error.NotFound);

    var declared = try declaredOf(call.arena, entry);
    declared.name = entry.name;
    var fields: std.ArrayList(Field) = .empty;
    try fields.appendSlice(call.arena, declared.fields);
    var changed = false;
    for (patch.fields) |change| {
        if (change.name.len == 0) return refuse(call, error.InvalidBody, "A field needs a `name`.", .{});
        if (eql(u8, change.name, "id")) continue;
        changed = true;
        const at: ?usize = for (fields.items, 0..) |field, i| {
            if (eql(u8, field.name, change.name)) break i;
        } else null;
        if (change.drop) {
            _ = fields.orderedRemove(at orelse return refuse(call, error.InvalidBody, "Field `{s}` is not part of collection schema.", .{change.name}));
            continue;
        }
        if (at != null) return refuse(call, error.InvalidBody, "Field `{s}` is already part of the schema: To change this field, drop it first before adding it back to the schema.", .{change.name});
        try fields.append(call.arena, .{ .name = change.name, .type = change.type, .facet = change.facet, .optional = change.optional, .index = change.index, .sort = change.sort, .infix = change.infix, .locale = change.locale, .stem = change.stem, .store = change.store, .num_dim = change.num_dim, .vec_dist = change.vec_dist, .hnsw_params = change.hnsw_params });
    }
    declared.fields = fields.items;
    if (patch.synonym_sets) |sets| declared.synonym_sets = sets;
    if (patch.curation_sets) |sets| declared.curation_sets = sets;
    if (changed) {
        try checkDeclared(call, declared);
        try rebuildEntry(call, entry, declared);
    } else try keepDeclared(call, entry, declared);
    try server.text(call.res, call.req.body);
}

/// Persists `declared` beside a collection of which nothing that is indexed changes.
/// Caller holds `entry.writer`.
fn keepDeclared(call: *Call, entry: *Entry, declared: Declared) !void {
    const node = call.node;
    const json = try std.json.Stringify.valueAlloc(call.arena, declared, .{});
    const meta = try Meta.create(node.gpa, json);
    errdefer meta.destroy(node.gpa);
    try keep(node, entry.namespace, entry.name, json);
    meta.older = entry.ts.load(.acquire);
    entry.ts.store(meta, .release);
    server.add(&entry.generation, 1);
}

/// Persists `declared` and, if the underlying search schema changed, atomically rebuilds
/// the collection beside the live one and swaps it into place. Caller holds `entry.writer`.
fn rebuildEntry(call: *Call, entry: *Entry, declared: Declared) !void {
    const node = call.node;
    const io = node.io;
    // Only what the declaration changes: it does not say all of a collection made by the
    // node's own API, nor what another API has changed since.
    const have = entry.collection.schema;
    const was = try schemaOf(call.arena, try declaredOf(call.arena, entry));
    var schema = try have.changed(call.arena, was, try schemaOf(call.arena, declared));
    // One language is for every field, so a field that is added does not bring another.
    if (was.text.stem == .none and have.text.stem != .none) schema.text.stem = have.text.stem;
    if (sameSchema(schema, have)) return keepDeclared(call, entry, declared);

    const json = try std.json.Stringify.valueAlloc(call.arena, declared, .{});
    const meta = try Meta.create(node.gpa, json);
    var meta_given = false;
    errdefer if (!meta_given) meta.destroy(node.gpa);
    var ns_dir = try node.dir.openDir(io, entry.namespace, .{});
    defer ns_dir.close(io);
    const rebuild_seq = node.aside_seq.fetchAdd(1, .monotonic) + 1;
    var buf: [200]u8 = undefined;
    const beside = try std.fmt.bufPrint(&buf, "{s}{d}-{s}", .{ rebuild_prefix, rebuild_seq, entry.name });
    ns_dir.deleteTree(io, beside) catch {};
    var made = try Collection.create(node.gpa, io, ns_dir, beside, schema, .{ .sync = node.options.sync });
    var made_given = false;
    errdefer if (!made_given) {
        made.close();
        ns_dir.deleteTree(io, beside) catch {};
    };
    {
        var scratch = std.heap.ArenaAllocator.init(node.gpa);
        defer scratch.deinit();
        var cursor: ?search.collection.Cursor = null;
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const page = try entry.collection.page(scratch.allocator(), cursor, 10_000, 8 << 20);
            for (page.documents) |one| try made.put(one);
            try made.commit();
            cursor = page.next orelse break;
        }
        try made.refresh();
    }
    {
        var path_buf: [320]u8 = undefined;
        try writeFile(node, try std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ entry.namespace, beside, sidecar }), json);
    }
    const other = try meilisearch.carry(node, entry, beside);
    var other_given = false;
    errdefer if (!other_given) if (other) |one| one.destroy(node.gpa);

    // The exchange: the old one is put aside, the new one takes the name.
    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const namespace = node.namespaces.get(entry.namespace) orelse return error.NotFound;
    if (namespace.collections.get(entry.name) != entry) return noCollection(call, entry.name, error.NotFound);
    const swap_seq = node.aside_seq.fetchAdd(1, .monotonic) + 1;
    var aside_buf: [200]u8 = undefined;
    const aside = try std.fmt.bufPrint(&aside_buf, "{s}{d}-{s}", .{ aside_prefix, swap_seq, entry.name });
    const aside_path = try std.fmt.allocPrint(node.gpa, "{s}/{s}", .{ entry.namespace, aside });
    errdefer node.gpa.free(aside_path);
    ns_dir.deleteTree(io, aside) catch {};
    try ns_dir.rename(entry.name, ns_dir, aside, io);
    ns_dir.rename(beside, ns_dir, entry.name, io) catch |err| {
        ns_dir.rename(aside, ns_dir, entry.name, io) catch {};
        return err;
    };
    const kept_name = try call.arena.dupe(u8, entry.name);
    _ = namespace.collections.remove(entry.name);
    const fresh = node.addEntry(namespace, kept_name, made) catch |err| {
        // The old one goes back under its name, in the node and on disk.
        ns_dir.rename(entry.name, ns_dir, beside, io) catch {};
        ns_dir.rename(aside, ns_dir, entry.name, io) catch {};
        namespace.collections.putAssumeCapacity(entry.name, entry);
        return err;
    };
    made_given = true;
    fresh.ts.store(meta, .release);
    meta_given = true;
    fresh.ms.store(other, .release);
    other_given = true;
    entry.aside = aside_path;
    entry.dropped.store(true, .release);
    // The node's own hold on the old one; this request still has its own.
    entry.release();
}

// ---- Keys ----

const NewKey = struct {
    description: []const u8 = "",
    actions: []const []const u8 = &.{},
    collections: []const []const u8 = &.{},
    expires_at: i64 = 0,
    value: []const u8 = "",
    // Of this engine, not of Typesense.
    allowed_origins: []const []const u8 = &.{},
    allowed_ips: []const []const u8 = &.{},
};

/// What a list of Typesense actions lets a key do here.
fn roleOf(actions: []const []const u8) server.Role {
    var role: server.Role = .search;
    for (actions) |action| {
        if (eql(u8, action, "documents:search") or eql(u8, action, "documents:get") or eql(u8, action, "documents:export") or
            eql(u8, action, "collections:get") or eql(u8, action, "collections:list") or
            eql(u8, action, "aliases:get") or eql(u8, action, "aliases:list") or
            eql(u8, action, "metrics.json:list") or eql(u8, action, "stats.json:list") or eql(u8, action, "health:get"))
        {
            continue;
        }
        if (std.mem.startsWith(u8, action, "documents:")) {
            if (role == .search) role = .write;
            continue;
        }
        return .admin;
    }
    return role;
}

fn describeKey(call: *Call, key: *const server.Key, with_value: bool) !void {
    const res = call.res;
    try server.text(res, "{\"actions\":");
    try server.text(res, if (key.actions.len > 0) key.actions else "[]");
    try server.text(res, ",\"collections\":[");
    var first = true;
    var parts = std.mem.tokenizeScalar(u8, key.collections, ',');
    while (parts.next()) |part| {
        if (!first) try server.text(res, ",");
        first = false;
        try server.string(res, part);
    }
    try server.text(res, "],\"description\":");
    try server.string(res, key.description);
    try out(call, ",\"expires_at\":{d},\"id\":", .{if (key.expires == 0) @as(i64, 64723363199) else key.expires});
    try server.string(res, key.id);
    if (with_value) {
        try server.text(res, ",\"value\":");
        try server.string(res, key.secret);
    } else {
        try server.text(res, ",\"value_prefix\":");
        try server.string(res, key.secret[0..@min(key.secret.len, 4)]);
    }
    try Call.writeLimits(res, key.limits);
    if (!with_value) try Call.writeUse(res, key);
    try server.text(res, "}");
}

fn keys(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const method = call.req.method;
    if (rest.len > 1) return error.NotFound;
    if (method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
        if (rest.len == 0) try server.text(call.res, "{\"keys\":[");
        var first = true;
        var all = node.keys.valueIterator();
        while (all.next()) |slot| {
            const key = slot.*;
            if (key.is_meili or key.secret.len == 0 or !eql(u8, key.namespace, access.namespace)) continue;
            if (!server.covers(access.collections, key.collections) or !access.limits.covers(key.limits)) continue;
            if (rest.len == 1) {
                if (eql(u8, key.id, rest[0])) return describeKey(call, key, false);
                continue;
            }
            if (!first) try server.text(call.res, ",");
            first = false;
            try describeKey(call, key, false);
        }
        if (rest.len == 1) return refuse(call, error.NotFound, "Not Found", .{});
        return server.text(call.res, "]}");
    }
    if (method == .POST and rest.len == 0) {
        const new = std.json.parseFromSliceLeaky(NewKey, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
        };
        if (new.actions.len == 0) return refuse(call, error.InvalidBody, "Parameter `actions` is required.", .{});
        if (new.collections.len == 0) return refuse(call, error.InvalidBody, "Parameter `collections` is required.", .{});
        var reach: std.ArrayList(u8) = .empty;
        for (new.collections, 0..) |one, at| {
            if (one.len == 0 or std.mem.indexOfScalar(u8, one, ',') != null) return refuse(call, error.InvalidBody, "A collection name cannot be empty or have a comma in it.", .{});
            if (at > 0) try reach.append(call.arena, ',');
            // Typesense writes "every collection" as `.*`.
            try reach.appendSlice(call.arena, if (eql(u8, one, ".*")) "*" else one);
        }
        const asked = try whence.Limits.of(call.arena, new.allowed_origins, new.allowed_ips) orelse return refuse(call, error.InvalidBody, "{s}", .{Call.bad_limits});
        var secret = new.value;
        if (secret.len == 0) {
            var random: [24]u8 = undefined;
            try io.randomSecure(&random);
            secret = try call.arena.dupe(u8, &std.fmt.bytesToHex(random, .lower));
        } else if (secret.len < 8) return refuse(call, error.InvalidBody, "A key needs at least 8 characters.", .{});
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(secret, &hash, .{});
        const id = std.fmt.bytesToHex(hash[0..6].*, .lower);
        const role = roleOf(new.actions);

        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        var asking: ?*server.Key = null;
        const access = try call.accessLocked(&asking);
        if (access.role != .admin) return error.Forbidden;
        if (asking) |own| if (!own.mayGive(new.actions)) return refuse(call, error.Forbidden, "A key cannot make one that may do what it may not do itself.", .{});
        if (!server.covers(access.collections, reach.items)) return refuse(call, error.Forbidden, "A key cannot make one that reaches collections it does not reach itself.", .{});
        const limits = access.limits.given(asked);
        if (!access.limits.covers(limits)) return refuse(call, error.Forbidden, "A key cannot make one that may be used where it may not be used itself.", .{});
        if (!node.namespaces.contains(access.namespace)) return error.NotFound;
        if (node.keys.contains(hash)) return refuse(call, error.Exists, "A key with that value already exists.", .{});
        const key = try node.addKey(&id, hash, access.namespace, role, reach.items, 0, new.description);
        errdefer node.removeKey(hash);
        try key.also(new.expires_at, secret, try std.json.Stringify.valueAlloc(call.arena, new.actions, .{}));
        try key.limit(limits);
        try node.save();
        call.res.status = 201;
        return describeKey(call, key, true);
    }
    if (method == .DELETE and rest.len == 1) {
        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
        var found: ?[32]u8 = null;
        var all = node.keys.valueIterator();
        while (all.next()) |slot| {
            if (!slot.*.is_meili and eql(u8, slot.*.id, rest[0]) and eql(u8, slot.*.namespace, access.namespace) and
                server.covers(access.collections, slot.*.collections) and access.limits.covers(slot.*.limits)) found = slot.*.hash;
        }
        const hash = found orelse return refuse(call, error.NotFound, "Not Found", .{});
        node.removeKey(hash);
        try node.save();
        try server.text(call.res, "{\"id\":");
        try server.string(call.res, rest[0]);
        return server.text(call.res, "}");
    }
    return error.MethodNotAllowed;
}

/// Which key each scoped key was made from, for those that were seen to be real, by their
/// hashes. A scoped key says of its key only the first four characters, and a host may begin
/// all of its keys alike: without this, every search would try every one of them.
pub const Signers = struct {
    const stripe_count = 16;
    /// In a stripe. A full one is begun again: what is in it can be found out again.
    const most = 4096;

    const Stripe = struct {
        lock: Io.Mutex = .init,
        found: std.AutoHashMapUnmanaged([32]u8, [32]u8) = .empty,
    };

    stripes: [stripe_count]Stripe = @splat(.{}),
    /// Signatures made to compare one with.
    tried: std.atomic.Value(u64) = .init(0),

    fn get(self: *Signers, io: Io, scoped_hash: [32]u8) ?[32]u8 {
        const stripe = &self.stripes[scoped_hash[0] % stripe_count];
        stripe.lock.lockUncancelable(io);
        defer stripe.lock.unlock(io);
        return stripe.found.get(scoped_hash);
    }

    fn put(self: *Signers, node: *Node, scoped_hash: [32]u8, key_hash: [32]u8) void {
        const stripe = &self.stripes[scoped_hash[0] % stripe_count];
        stripe.lock.lockUncancelable(node.io);
        defer stripe.lock.unlock(node.io);
        if (stripe.found.count() >= most) stripe.found.clearRetainingCapacity();
        // With no memory for it, it is found out again the next time.
        stripe.found.put(node.gpa, scoped_hash, key_hash) catch {};
    }

    pub fn deinit(self: *Signers, gpa: Allocator) void {
        for (&self.stripes) |*stripe| stripe.found.deinit(gpa);
    }

    fn signed(self: *Signers, key: *const server.Key, params: []const u8, digest: *const [44]u8) bool {
        server.add(&self.tried, 1);
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, params, key.secret);
        var expected: [44]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&expected, &mac);
        return std.crypto.timing_safe.eql([44]u8, expected, digest.*);
    }
};

/// The parameter in which a scoped key may say the `id` of the key it was made from.
const key_id_param = "key_id";

/// The key a scoped key was made from, if any. The node's lock is held, shared or alone, so no
/// key goes while this looks.
fn signerOf(node: *Node, scoped_hash: [32]u8, fixed: std.json.ObjectMap, params: []const u8, prefix: []const u8, digest: *const [44]u8) ?*server.Key {
    const signers = &node.signers;
    // One that names its key is of that key or of none.
    if (fixed.get(key_id_param)) |id| if (id == .string) {
        const key = node.keys_by_id.get(id.string) orelse return null;
        if (key.is_meili or key.secret.len < 4 or !eql(u8, key.secret[0..4], prefix)) return null;
        return if (signers.signed(key, params, digest)) key else null;
    };
    if (signers.get(node.io, scoped_hash)) |key_hash| if (node.keys.get(key_hash)) |key| {
        // The hash is of the whole scoped key and of the whole secret, so the signature is as
        // good as it was. A key that was taken away and made again may be another API's.
        if (!key.is_meili and key.secret.len > 0) return key;
    };
    var every = node.keys.valueIterator();
    while (every.next()) |slot| {
        const one = slot.*;
        // Only a key that can do no more than search makes a scoped key.
        if (one.role != .search or one.is_meili or one.secret.len < 4 or !eql(u8, one.secret[0..4], prefix)) continue;
        if (!signers.signed(one, params, digest)) continue;
        signers.put(node, scoped_hash, one.hash);
        return one;
    }
    return null;
}

/// A scoped key as Typesense makes them: base64 of a signature, the first four characters
/// of the key it was made from, and the search parameters it fixes. It can be made by
/// whoever holds that key, without asking the node. `hash` is that of all of it. The node's
/// lock is held.
pub fn scoped(call: *Call, given: []const u8, hash: [32]u8, key_out: ?*?*server.Key) !server.Access {
    const node = call.node;
    const b64 = std.base64.standard;
    const size = b64.Decoder.calcSizeForSlice(given) catch return error.Unauthorized;
    if (size < 44 + 4 + 2 or size > 16 << 10) return error.Unauthorized;
    const raw = try call.arena.alloc(u8, size);
    b64.Decoder.decode(raw, given) catch return error.Unauthorized;
    const params = raw[48..];
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, params, .{}) catch return error.Unauthorized;
    if (parsed != .object) return error.Unauthorized;
    const key = signerOf(node, hash, parsed.object, params, raw[44..48], raw[0..44]) orelse return error.Unauthorized;
    const now = nowSeconds(node);
    if (key.expires != 0 and now >= key.expires) return error.Unauthorized;
    // A scoped key is for searching, and only a key that can do no more makes one.
    if (key.role != .search) return error.Unauthorized;
    if (parsed.object.get("expires_at")) |until| {
        if (until != .integer or now >= until.integer) return error.Unauthorized;
    }
    try call.within(key);
    if (!std.mem.endsWith(u8, call.req.path, "/documents/search") and !std.mem.endsWith(u8, call.req.path, "/multi_search")) return error.Forbidden;
    call.scope = .{ .embedded = params };
    if (key_out) |slot| slot.* = key;
    return .{ .root = false, .role = .search, .namespace = try call.arena.dupe(u8, key.namespace), .collections = try call.arena.dupe(u8, key.collections) };
}

/// Makes a scoped key of `key` as Typesense's clients do: `params` is the JSON object of
/// what the key fixes, such as `{"filter_by":"tenant:=7","expires_at":1900000000}`.
pub fn scopedKey(arena: Allocator, key: []const u8, params: []const u8) ![]const u8 {
    if (key.len < 4) return error.InvalidBody;
    const b64 = std.base64.standard;
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, params, key);
    var digest: [44]u8 = undefined;
    _ = b64.Encoder.encode(&digest, &mac);
    const raw = try std.mem.concat(arena, u8, &.{ &digest, key[0..4], params });
    const text = try arena.alloc(u8, b64.Encoder.calcSize(raw.len));
    return b64.Encoder.encode(text, raw);
}

// ---- Synonym sets, curation sets and presets ----

const extras_file = "typesense-extras.json";

const Kind = enum { synonym_sets, curation_sets, presets, stopwords, analytics_rules };

pub const AnalyticsEventSpec = struct {
    type: []const u8 = "",
    name: []const u8 = "",
    weight: i64 = 1,
};

pub const AnalyticsRule = struct {
    name: []const u8 = "",
    kind: enum { popular_queries, nohits_queries, counter } = .popular_queries,
    source_collections: []const []const u8 = &.{},
    destination_collection: []const u8 = "",
    counter_field: []const u8 = "",
    event_type: []const u8 = "",
    rule_tag: []const u8 = "",
    weight: i64 = 1,
    capture_search_requests: bool = true,
    events: []const AnalyticsEventSpec = &.{},
    limit: usize = 1000,
};

/// One rule of a curation set.
pub const Curation = struct {
    id: []const u8 = "",
    rule: struct { query: []const u8 = "", match: []const u8 = "exact", filter_by: []const u8 = "", tags: []const []const u8 = &.{} } = .{},
    /// In seconds; 0 is no bound.
    effective_from_ts: i64 = 0,
    effective_to_ts: i64 = 0,
    includes: []const struct { id: []const u8, position: usize = 1 } = &.{},
    excludes: []const struct { id: []const u8 } = &.{},
    filter_by: []const u8 = "",
    sort_by: []const u8 = "",
    replace_query: []const u8 = "",
    remove_matched_tokens: bool = false,
    filter_curated_hits: bool = false,
    stop_processing: bool = true,
    metadata: ?Value = null,
};

/// What a namespace has of the three, as it was given and as a search reads it. It never
/// changes: a change makes another, and this one goes when the last search lets go of it.
pub const Extras = struct {
    gpa: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    arena: std.heap.ArenaAllocator,
    /// `{"synonym_sets":{name:{"items":[...]}},"curation_sets":{...},"presets":{name:value}}`
    json: []const u8,
    tree: Value,
    /// For each synonym set, the words that count as each word.
    words: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const []const u8)) = .empty,
    curations: std.StringHashMapUnmanaged([]const Curation) = .empty,
    /// For each synonym set, its items with a member of more than one word.
    phrases: std.StringHashMapUnmanaged([]const Phrase) = .empty,
    /// For each set of stop words, its words as a search reads words.
    stops: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty,
    /// Configured analytics rules (`popular_queries`, `nohits_queries`, `counter`).
    analytics_rules: []const AnalyticsRule = &.{},

    /// Words that mean the same, one of them at least more than one word. With a `root`,
    /// only the root is read as the others.
    pub const Phrase = struct {
        root: []const []const u8 = &.{},
        members: []const []const []const u8,
    };

    pub const empty_json = "{\"synonym_sets\":{},\"curation_sets\":{},\"presets\":{},\"stopwords\":{},\"analytics_rules\":{}}";

    pub fn load(node: *Node, namespace: []const u8) !?*Extras {
        var buf: [200]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ namespace, extras_file });
        const json = node.dir.readFileAlloc(node.io, path, node.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer node.gpa.free(json);
        return try build(node.gpa, json);
    }

    pub fn build(gpa: Allocator, json: []const u8) !*Extras {
        const self = try gpa.create(Extras);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa), .json = "", .tree = .null };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.json = try a.dupe(u8, json);
        self.tree = std.json.parseFromSliceLeaky(Value, a, self.json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidBody,
        };
        if (self.tree != .object) return error.InvalidBody;
        if (self.section(.synonym_sets)) |sets| {
            var all = sets.iterator();
            while (all.next()) |set| {
                var words: std.StringHashMapUnmanaged([]const []const u8) = .empty;
                var phrases: std.ArrayList(Phrase) = .empty;
                const items = itemsOf(set.value_ptr.*) orelse continue;
                for (items) |item| {
                    if (item != .object) continue;
                    const list = item.object.get("synonyms") orelse continue;
                    if (list != .array) continue;
                    // An item with more than one word in a member is read by asking again
                    // with the other members in its place: see `variantsOf`.
                    var members: std.ArrayList([]const []const u8) = .empty;
                    var longest: usize = 0;
                    for (list.array.items) |one| {
                        if (one != .string) continue;
                        const member = try wordsOf(a, one.string);
                        if (member.len == 0) continue;
                        longest = @max(longest, member.len);
                        try members.append(a, member);
                    }
                    var root_words: []const []const u8 = &.{};
                    if (item.object.get("root")) |given| {
                        if (given == .string) root_words = try wordsOf(a, given.string);
                    }
                    if (@max(longest, root_words.len) > 1) {
                        try phrases.append(a, .{ .root = root_words, .members = members.items });
                        continue;
                    }
                    var same: std.ArrayList([]const u8) = .empty;
                    for (list.array.items) |one| {
                        if (one != .string) continue;
                        if (try oneWord(a, one.string)) |word| try same.append(a, word);
                    }
                    const root: ?[]const u8 = if (item.object.get("root")) |given| (if (given == .string and given.string.len > 0) try oneWord(a, given.string) else null) else null;
                    if (item.object.get("root")) |given| {
                        // A root that is more than one word is not something a search here reads.
                        if (given == .string and given.string.len > 0 and root == null) continue;
                    }
                    if (root) |word| {
                        try addWords(a, &words, word, same.items, null);
                    } else for (same.items, 0..) |word, at| {
                        try addWords(a, &words, word, same.items, at);
                    }
                }
                try self.words.put(a, set.key_ptr.*, words);
                try self.phrases.put(a, set.key_ptr.*, phrases.items);
            }
        }
        if (self.section(.curation_sets)) |sets| {
            var all = sets.iterator();
            while (all.next()) |set| {
                const items = itemsOf(set.value_ptr.*) orelse continue;
                var rules: std.ArrayList(Curation) = .empty;
                for (items) |item| {
                    const rule = std.json.parseFromValueLeaky(Curation, a, item, .{ .ignore_unknown_fields = true }) catch continue;
                    try rules.append(a, rule);
                }
                try self.curations.put(a, set.key_ptr.*, rules.items);
            }
        }
        if (self.section(.stopwords)) |sets| {
            var all = sets.iterator();
            while (all.next()) |set| {
                var words: std.StringHashMapUnmanaged(void) = .empty;
                const list = if (set.value_ptr.* == .object) set.value_ptr.object.get("stopwords") else null;
                if (list != null and list.? == .array) for (list.?.array.items) |one| {
                    if (one != .string) continue;
                    for (try wordsOf(a, one.string)) |word| try words.put(a, word, {});
                };
                try self.stops.put(a, set.key_ptr.*, words);
            }
        }
        if (self.section(.analytics_rules)) |rules_map| {
            var parsed_rules: std.ArrayList(AnalyticsRule) = .empty;
            var all = rules_map.iterator();
            while (all.next()) |kv| {
                if (parseAnalyticsRule(a, kv.key_ptr.*, kv.value_ptr.*)) |rule| {
                    try parsed_rules.append(a, rule);
                }
            }
            self.analytics_rules = parsed_rules.items;
        }
        return self;
    }

    fn parseAnalyticsRule(a: Allocator, key_name: []const u8, val: Value) ?AnalyticsRule {
        if (val != .object) return null;
        const obj = val.object;
        const type_val = obj.get("type") orelse return null;
        if (type_val != .string) return null;
        const kind: @FieldType(AnalyticsRule, "kind") = if (eql(u8, type_val.string, "popular_queries"))
            .popular_queries
        else if (eql(u8, type_val.string, "nohits_queries"))
            .nohits_queries
        else if (eql(u8, type_val.string, "counter"))
            .counter
        else
            return null;

        const name = if (obj.get("name")) |n| (if (n == .string and n.string.len > 0) n.string else key_name) else key_name;
        const event_type = if (obj.get("event_type")) |v| (if (v == .string) v.string else "") else "";
        const rule_tag = if (obj.get("rule_tag")) |v| (if (v == .string) v.string else "") else "";
        const params_val = obj.get("params") orelse return null;
        if (params_val != .object) return null;
        const p = params_val.object;

        var sources: std.ArrayList([]const u8) = .empty;
        var events: std.ArrayList(AnalyticsEventSpec) = .empty;
        if (p.get("source")) |src_val| if (src_val == .object) {
            if (src_val.object.get("collections")) |cols| if (cols == .array) {
                for (cols.array.items) |c| if (c == .string) sources.append(a, c.string) catch {};
            };
            if (src_val.object.get("events")) |evs| if (evs == .array) {
                for (evs.array.items) |ev| {
                    if (ev != .object) continue;
                    const etype = if (ev.object.get("type")) |v| (if (v == .string) v.string else "") else "";
                    const ename = if (ev.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                    const eweight: i64 = if (ev.object.get("weight")) |v| switch (v) {
                        .integer => |n| n,
                        .float => |f| std.math.lossyCast(i64, f),
                        else => 1,
                    } else 1;
                    events.append(a, .{ .type = etype, .name = ename, .weight = eweight }) catch {};
                }
            };
        };
        if (sources.items.len == 0) {
            if (obj.get("collection")) |c| if (c == .string and c.string.len > 0) sources.append(a, c.string) catch {};
        }

        var dest: []const u8 = "";
        var counter_field: []const u8 = "";
        if (p.get("destination")) |dst_val| if (dst_val == .object) {
            if (dst_val.object.get("collection")) |c| if (c == .string) {
                dest = c.string;
            };
            if (dst_val.object.get("counter_field")) |cf| if (cf == .string) {
                counter_field = cf.string;
            };
        };
        if (dest.len == 0) {
            if (p.get("destination_collection")) |c| if (c == .string) {
                dest = c.string;
            };
        }
        // Typesense 30.2 flat counter rules increment `counter_field` on top-level `collection`.
        if (dest.len == 0 and kind == .counter and sources.items.len > 0) {
            dest = sources.items[0];
        }
        if (counter_field.len == 0) {
            if (p.get("counter_field")) |cf| if (cf == .string) {
                counter_field = cf.string;
            };
        }
        const weight: i64 = if (p.get("weight")) |v| switch (v) {
            .integer => |n| n,
            .float => |f| std.math.lossyCast(i64, f),
            else => 1,
        } else 1;
        const capture_search_requests: bool = if (p.get("capture_search_requests")) |v| (if (v == .bool) v.bool else true) else true;
        const limit: usize = if (p.get("limit")) |lv| (if (lv == .integer and lv.integer > 0) @intCast(lv.integer) else 1000) else 1000;

        return .{
            .name = name,
            .kind = kind,
            .source_collections = sources.items,
            .destination_collection = dest,
            .counter_field = counter_field,
            .event_type = event_type,
            .rule_tag = rule_tag,
            .weight = weight,
            .capture_search_requests = capture_search_requests,
            .events = events.items,
            .limit = limit,
        };
    }

    /// The words of a text, as a search reads words.
    pub fn wordsOf(a: Allocator, text: []const u8) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        var tokens = search.analysis.Tokenizer.init(text, .{});
        var buf: [search.analysis.max_token_len]u8 = undefined;
        while (tokens.next(&buf)) |token| try found.append(a, try a.dupe(u8, token.text));
        return found.items;
    }

    /// Where `part` is in `whole`, word for word.
    fn placeOf(whole: []const []const u8, part: []const []const u8) ?usize {
        if (part.len == 0 or part.len > whole.len) return null;
        var at: usize = 0;
        while (at + part.len <= whole.len) : (at += 1) {
            const same = for (part, whole[at..][0..part.len]) |x, y| {
                if (!eql(u8, x, y)) break false;
            } else true;
            if (same) return at;
        }
        return null;
    }

    /// The query written again with other words that mean the same, for each item of the
    /// sets with a member of more than one word that the query has.
    pub fn variantsOf(self: *const Extras, a: Allocator, sets: []const []const u8, q: []const u8) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        const asked = try wordsOf(a, q);
        for (sets) |name| {
            for (self.phrases.get(name) orelse continue) |phrase| {
                if (phrase.root.len > 0) {
                    const at = placeOf(asked, phrase.root) orelse continue;
                    for (phrase.members) |other| try putVariant(a, &found, asked, at, phrase.root.len, other);
                    continue;
                }
                for (phrase.members, 0..) |member, i| {
                    const at = placeOf(asked, member) orelse continue;
                    for (phrase.members, 0..) |other, j| {
                        if (i != j) try putVariant(a, &found, asked, at, member.len, other);
                    }
                }
            }
        }
        return found.items;
    }

    const most_variants = 8;

    fn putVariant(a: Allocator, found: *std.ArrayList([]const u8), asked: []const []const u8, at: usize, len: usize, with: []const []const u8) !void {
        if (found.items.len == most_variants) return;
        var text: std.ArrayList(u8) = .empty;
        for ([_][]const []const u8{ asked[0..at], with, asked[at + len ..] }) |part| {
            for (part) |word| {
                if (text.items.len > 0) try text.append(a, ' ');
                try text.appendSlice(a, word);
            }
        }
        for (found.items) |before| {
            if (eql(u8, before, text.items)) return;
        }
        try found.append(a, text.items);
    }

    fn addWords(a: Allocator, words: *std.StringHashMapUnmanaged([]const []const u8), word: []const u8, others: []const []const u8, skip: ?usize) !void {
        var all: std.ArrayList([]const u8) = .empty;
        if (words.get(word)) |before| try all.appendSlice(a, before);
        for (others, 0..) |other, at| {
            if (skip == at or eql(u8, other, word)) continue;
            try all.append(a, other);
        }
        try words.put(a, word, all.items);
    }

    /// The text as one word of a query, or null when it is none or more than one.
    fn oneWord(a: Allocator, text: []const u8) !?[]const u8 {
        var tokens = search.analysis.Tokenizer.init(text, .{});
        var buf: [search.analysis.max_token_len]u8 = undefined;
        const first = tokens.next(&buf) orelse return null;
        const word = try a.dupe(u8, first.text);
        var second: [search.analysis.max_token_len]u8 = undefined;
        if (tokens.next(&second) != null) return null;
        return word;
    }

    fn itemsOf(set: Value) ?[]const Value {
        if (set != .object) return null;
        const items = set.object.get("items") orelse return null;
        return if (items == .array) items.array.items else null;
    }

    fn section(self: *const Extras, kind: Kind) ?std.json.ObjectMap {
        const found = self.tree.object.get(@tagName(kind)) orelse return null;
        return if (found == .object) found.object else null;
    }

    pub fn retain(self: *Extras) *Extras {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Extras) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

/// What a search asks of the synonym sets its collection reads.
const Same = struct {
    extras: *const Extras,
    sets: []const []const u8,
    arena: Allocator,
    /// How the words of the collection are cut: the query's are by the time they get here.
    stem: search.stemmer.Language = .none,

    fn cut(self: *const Same, word: []const u8) ![]const u8 {
        const own = try self.arena.dupe(u8, word);
        return own[0..search.stemmer.stemInPlace(self.stem, own, own.len)];
    }

    /// The words that mean the same as any that is cut to `word`, cut themselves.
    fn ofStem(self: *const Same, word: []const u8) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (self.sets) |name| {
            const words = self.extras.words.get(name) orelse continue;
            var all = words.iterator();
            while (all.next()) |one| {
                if (!eql(u8, try self.cut(one.key_ptr.*), word)) continue;
                for (one.value_ptr.*) |other| {
                    const short = try self.cut(other);
                    if (!eql(u8, short, word)) try found.append(self.arena, short);
                }
            }
        }
        return found.items;
    }

    fn of(context: *const anyopaque, word: []const u8) []const []const u8 {
        const self: *const Same = @ptrCast(@alignCast(context));
        if (self.stem != .none) return self.ofStem(word) catch &.{};
        var found: []const []const u8 = &.{};
        for (self.sets) |name| {
            const words = self.extras.words.get(name) orelse continue;
            const more = words.get(word) orelse continue;
            if (found.len == 0) {
                found = more;
            } else {
                found = std.mem.concat(self.arena, []const u8, &.{ found, more }) catch found;
            }
        }
        return found;
    }
};

fn writeValue(call: *Call, value: Value) !void {
    try server.text(call.res, try std.json.Stringify.valueAlloc(call.arena, value, .{}));
}

/// A set or a preset as the API shows it: with its name in it.
fn writeNamed(call: *Call, name: []const u8, kind: Kind, value: Value) !void {
    try server.text(call.res, "{\"name\":");
    try server.string(call.res, name);
    if (kind == .presets) {
        try server.text(call.res, ",\"value\":");
        try writeValue(call, value);
    } else {
        try server.text(call.res, ",\"items\":");
        try writeValue(call, if (value == .object) (value.object.get("items") orelse Value{ .array = .init(call.arena) }) else Value{ .array = .init(call.arena) });
    }
    try server.text(call.res, "}");
}

/// A curation is shown with what it left unsaid, as Typesense shows it.
fn curationDefaults(a: Allocator, item: *std.json.ObjectMap) !void {
    if (!item.contains("filter_curated_hits")) try item.put(a, "filter_curated_hits", .{ .bool = false });
    if (!item.contains("remove_matched_tokens")) try item.put(a, "remove_matched_tokens", .{ .bool = false });
    if (!item.contains("stop_processing")) try item.put(a, "stop_processing", .{ .bool = true });
}

fn shelf(call: *Call, kind: Kind, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const method = call.req.method;
    const sets = kind != .presets;
    if (rest.len > 3 or (rest.len >= 2 and (!sets or !eql(u8, rest[1], "items")))) return error.NotFound;
    if (method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        const section: ?std.json.ObjectMap = if (namespace.extras) |extras| extras.section(kind) else null;
        if (rest.len == 0) {
            try server.text(call.res, if (sets) "[" else "{\"presets\":[");
            var first = true;
            if (section) |all| {
                var each = all.iterator();
                while (each.next()) |one| {
                    if (!first) try server.text(call.res, ",");
                    first = false;
                    try writeNamed(call, one.key_ptr.*, kind, one.value_ptr.*);
                }
            }
            return server.text(call.res, if (sets) "]" else "]}");
        }
        const found = (if (section) |all| all.get(rest[0]) else null) orelse return refuse(call, error.NotFound, "Not Found", .{});
        if (rest.len == 1) return writeNamed(call, rest[0], kind, found);
        const items = Extras.itemsOf(found) orelse &.{};
        if (rest.len == 2) {
            try server.text(call.res, "[");
            for (items, 0..) |item, at| {
                if (at > 0) try server.text(call.res, ",");
                try writeValue(call, item);
            }
            return server.text(call.res, "]");
        }
        for (items) |item| {
            if (item == .object) if (item.object.get("id")) |id| {
                if (id == .string and eql(u8, id.string, rest[2])) return writeValue(call, item);
            };
        }
        return refuse(call, error.NotFound, "Not Found", .{});
    }
    if (rest.len == 0 or rest.len == 2 or (method != .PUT and method != .DELETE)) return error.MethodNotAllowed;
    const a = call.arena;
    var given: Value = .null;
    if (method == .PUT) {
        given = std.json.parseFromSliceLeaky(Value, a, call.req.body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
        };
        if (given != .object) return refuse(call, error.InvalidBody, "Bad JSON.", .{});
    }
    if (!server.validName(rest[0])) return error.InvalidName;

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    var tree = std.json.parseFromSliceLeaky(Value, a, if (namespace.extras) |extras| extras.json else Extras.empty_json, .{}) catch return error.OutOfMemory;
    const section = &tree.object.getPtr(@tagName(kind)).?.object;
    if (rest.len == 1) {
        if (method == .PUT) {
            if (kind == .presets) {
                const value = given.object.get("value") orelse return refuse(call, error.InvalidBody, "Parameter `value` is required.", .{});
                try section.put(a, rest[0], value);
                try writeNamed(call, rest[0], kind, value);
            } else {
                const items = given.object.get("items") orelse return refuse(call, error.InvalidBody, "Parameter `items` is required.", .{});
                if (items != .array) return refuse(call, error.InvalidBody, "Parameter `items` must be an array.", .{});
                for (items.array.items) |*item| {
                    if (item.* != .object or item.object.get("id") == null) return refuse(call, error.InvalidBody, "Every item needs an `id`.", .{});
                    if (kind == .curation_sets) try curationDefaults(a, &item.object);
                }
                var set: std.json.ObjectMap = .empty;
                try set.put(a, "items", items);
                try section.put(a, rest[0], .{ .object = set });
                try writeNamed(call, rest[0], kind, .{ .object = set });
            }
        } else {
            if (!section.orderedRemove(rest[0])) return refuse(call, error.NotFound, "Not Found", .{});
            try server.text(call.res, "{\"name\":");
            try server.string(call.res, rest[0]);
            try server.text(call.res, "}");
        }
    } else {
        // One item of a set.
        const set = section.getPtr(rest[0]) orelse return refuse(call, error.NotFound, "Not Found", .{});
        const items = &set.object.getPtr("items").?.array;
        const at: ?usize = for (items.items, 0..) |item, i| {
            if (item == .object) if (item.object.get("id")) |id| {
                if (id == .string and eql(u8, id.string, rest[2])) break i;
            };
        } else null;
        if (method == .PUT) {
            try given.object.put(a, "id", .{ .string = rest[2] });
            if (kind == .curation_sets) try curationDefaults(a, &given.object);
            if (at) |i| items.items[i] = given else try items.append(given);
            try writeValue(call, given);
        } else {
            _ = items.orderedRemove(at orelse return refuse(call, error.NotFound, "Not Found", .{}));
            try server.text(call.res, "{\"id\":");
            try server.string(call.res, rest[2]);
            try server.text(call.res, "}");
        }
    }
    try keepExtras(node, namespace, a, tree);
}

/// Puts what a namespace has of sets and presets in place of what it had. The node's lock
/// is held alone.
fn keepExtras(node: *Node, namespace: *server.Namespace, a: Allocator, tree: Value) !void {
    const json = try std.json.Stringify.valueAlloc(a, tree, .{});
    const next = try Extras.build(node.gpa, json);
    errdefer next.release();
    var buf: [200]u8 = undefined;
    try writeFile(node, try std.fmt.bufPrint(&buf, "{s}/{s}", .{ namespace.name, extras_file }), json);
    if (namespace.extras) |old| old.release();
    namespace.extras = next;
    // Answers kept from before may have read what is now otherwise.
    var entries = namespace.collections.valueIterator();
    while (entries.next()) |slot| server.add(&slot.*.generation, 1);
}

fn writeStops(call: *Call, id: []const u8, set: Value) !void {
    try server.text(call.res, "{\"id\":");
    try server.string(call.res, id);
    if (set == .object) if (set.object.get("locale")) |locale| {
        if (locale == .string and locale.string.len > 0) {
            try server.text(call.res, ",\"locale\":");
            try server.string(call.res, locale.string);
        }
    };
    try server.text(call.res, ",\"stopwords\":");
    try writeValue(call, if (set == .object) (set.object.get("stopwords") orelse Value{ .array = .init(call.arena) }) else Value{ .array = .init(call.arena) });
    try server.text(call.res, "}");
}

/// Sets of words a search leaves out when it names the set.
fn stopwords(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const method = call.req.method;
    if (rest.len > 1) return error.NotFound;
    if (method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        const section: ?std.json.ObjectMap = if (namespace.extras) |extras| extras.section(.stopwords) else null;
        if (rest.len == 1) {
            const found = (if (section) |all| all.get(rest[0]) else null) orelse return refuse(call, error.NotFound, "Stopword `{s}` not found.", .{rest[0]});
            try server.text(call.res, "{\"stopwords\":");
            try writeStops(call, rest[0], found);
            return server.text(call.res, "}");
        }
        try server.text(call.res, "{\"stopwords\":[");
        if (section) |all| {
            var each = all.iterator();
            var first = true;
            while (each.next()) |one| {
                if (!first) try server.text(call.res, ",");
                first = false;
                try writeStops(call, one.key_ptr.*, one.value_ptr.*);
            }
        }
        return server.text(call.res, "]}");
    }
    if (rest.len != 1 or (method != .PUT and method != .DELETE)) return error.MethodNotAllowed;
    if (!server.validName(rest[0])) return error.InvalidName;
    const a = call.arena;
    var given: Value = .null;
    if (method == .PUT) {
        given = std.json.parseFromSliceLeaky(Value, a, call.req.body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
        };
        const list = if (given == .object) given.object.get("stopwords") else null;
        if (list == null or list.? != .array) return refuse(call, error.InvalidBody, "Parameter `stopwords` is required as string array value", .{});
    }
    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    var tree = std.json.parseFromSliceLeaky(Value, a, if (namespace.extras) |extras| extras.json else Extras.empty_json, .{}) catch return error.OutOfMemory;
    // What was kept before there were stop words has no place for them yet.
    if (tree.object.getPtr("stopwords") == null) try tree.object.put(a, "stopwords", .{ .object = .empty });
    const section = &tree.object.getPtr("stopwords").?.object;
    if (method == .PUT) {
        try section.put(a, rest[0], given);
        try writeStops(call, rest[0], given);
    } else {
        if (!section.orderedRemove(rest[0])) return refuse(call, error.NotFound, "Stopword `{s}` not found.", .{rest[0]});
        try server.text(call.res, "{\"id\":");
        try server.string(call.res, rest[0]);
        try server.text(call.res, "}");
    }
    try keepExtras(node, namespace, a, tree);
}

// ---- Filters ----

/// Typesense's `filter_by`, as the node's own filter.
fn filterOf(call: *Call, declared: Declared, text: []const u8) !search.filter.Expr {
    var translator = Translator{ .arena = call.arena, .text = text, .declared = declared };
    translator.either() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidParameter, "{s}", .{translator.why orelse "Could not parse the filter query."}),
    };
    translator.space();
    if (translator.at != text.len) return refuse(call, error.InvalidParameter, "Could not parse the filter query.", .{});
    return search.filter.parse(call.arena, translator.to.items, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(call, error.InvalidParameter, "Could not parse the filter query.", .{}),
    };
}

/// Says what is wrong with a search.
fn problem(trouble: *Trouble, arena: Allocator, status: u16, comptime fmt: []const u8, args: anytype) anyerror {
    trouble.* = .{ .status = status, .message = std.fmt.allocPrint(arena, fmt, args) catch return error.OutOfMemory };
    return error.InvalidParameter;
}

/// A `filter_by` by itself, as the text of the node's own filter. Filters are only put
/// together as text once each has been read to its end like this: one that closes a
/// parenthesis it did not open would otherwise reach out of the pair put around it, and
/// past what a scoped key fixes.
fn translated(arena: Allocator, declared: Declared, text: []const u8, trouble: *Trouble) ![]const u8 {
    var translator = Translator{ .arena = arena, .text = text, .declared = declared };
    translator.either() catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return problem(trouble, arena, 400, "{s}", .{translator.why orelse "Could not parse the filter query."});
    };
    translator.space();
    if (translator.at != text.len) return problem(trouble, arena, 400, "Could not parse the filter query.", .{});
    _ = search.filter.parse(arena, translator.to.items, null) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return problem(trouble, arena, 400, "Could not parse the filter query.", .{});
    };
    return translator.to.items;
}

const Translator = struct {
    arena: Allocator,
    text: []const u8,
    declared: Declared,
    at: usize = 0,
    to: std.ArrayList(u8) = .empty,
    why: ?[]const u8 = null,
    depth: usize = 0,

    const Error = error{ Invalid, OutOfMemory };

    fn space(self: *Translator) void {
        while (self.at < self.text.len and (self.text[self.at] == ' ' or self.text[self.at] == '\t' or self.text[self.at] == '\n')) self.at += 1;
    }

    fn starts(self: *Translator, what: []const u8) bool {
        return std.mem.startsWith(u8, self.text[self.at..], what);
    }

    fn add(self: *Translator, bytes: []const u8) !void {
        try self.to.appendSlice(self.arena, bytes);
    }

    fn fail(self: *Translator, comptime fmt: []const u8, args: anytype) Error {
        self.why = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.Invalid;
    }

    fn either(self: *Translator) Error!void {
        try self.both();
        while (true) {
            self.space();
            if (!self.starts("||")) return;
            self.at += 2;
            try self.add(" OR ");
            try self.both();
        }
    }

    fn both(self: *Translator) Error!void {
        try self.one();
        while (true) {
            self.space();
            if (!self.starts("&&")) return;
            self.at += 2;
            try self.add(" AND ");
            try self.one();
        }
    }

    fn one(self: *Translator) Error!void {
        self.space();
        if (self.starts("(")) {
            self.depth += 1;
            if (self.depth > 32) return error.Invalid;
            self.at += 1;
            try self.add("(");
            try self.either();
            self.space();
            if (!self.starts(")")) return error.Invalid;
            self.at += 1;
            try self.add(")");
            self.depth -= 1;
            return;
        }
        const start = self.at;
        while (self.at < self.text.len and self.text[self.at] != ':' and self.text[self.at] != ' ' and self.text[self.at] != '(') self.at += 1;
        const name = self.text[start..self.at];
        if (name.len == 0 or !self.starts(":")) return error.Invalid;
        self.at += 1;
        // Every document has an id, declared or not.
        const field = self.declared.field(name) orelse if (eql(u8, name, "id")) Field{ .name = "id", .type = "string", .facet = true } else return self.fail("Could not find a filter field named `{s}` in the schema.", .{name});
        const by_id = eql(u8, name, "id");
        const searched_only = field.isText() and field.kind() == null and !by_id;
        const kind = field.kind() orelse if (by_id) search.columns.Kind.keyword else if (searched_only) search.columns.Kind.keyword else return self.fail("Field `{s}` is not kept for filtering: declare it with `facet: true`.", .{name});
        self.space();
        if (kind == .geo) return self.place(name);
        var op: []const u8 = "=";
        var negated = false;
        // With no `=`, a string is asked for its words and not for the whole of its value.
        var words = kind == .keyword and field.isText() and !by_id;
        for ([_][2][]const u8{ .{ "!=", "!=" }, .{ ">=", ">=" }, .{ "<=", "<=" }, .{ "=", "=" }, .{ ">", ">" }, .{ "<", "<" } }) |pair| {
            if (self.starts(pair[0])) {
                op = pair[1];
                self.at += pair[0].len;
                words = false;
                break;
            }
        }
        // `:!` is the opposite of `:`, as `:!=` is of `:=`.
        if (eql(u8, op, "=") and self.starts("!")) {
            op = "!=";
            self.at += 1;
        }
        if (eql(u8, op, "!=")) negated = true;
        const listed = field.isNumbers();
        self.space();
        if (self.starts("[")) {
            self.at += 1;
            if (negated) try self.add("NOT ");
            try self.add("(");
            var count: usize = 0;
            while (true) {
                self.space();
                if (self.starts("]")) break;
                if (count > 0) try self.add(" OR ");
                try self.item(name, "=", kind, ",]", words, searched_only, listed);
                count += 1;
                self.space();
                if (self.starts(",")) self.at += 1;
            }
            self.at += 1;
            if (count == 0) return error.Invalid;
            try self.add(")");
            return;
        }
        try self.item(name, op, kind, "", words, searched_only, listed);
    }

    /// One value or one range of values, written as a comparison with the column.
    fn item(self: *Translator, name: []const u8, op: []const u8, kind: search.columns.Kind, enders: []const u8, words: bool, searched_only: bool, listed: bool) Error!void {
        const given = try self.valueText(enders);
        if (kind != .keyword or listed) {
            const opposite = eql(u8, op, "!=");
            if (std.mem.indexOf(u8, given, "..")) |dots| {
                const low = std.mem.trim(u8, given[0..dots], " ");
                const high = std.mem.trim(u8, given[dots + 2 ..], " ");
                try self.number(name, low);
                try self.number(name, high);
                if (opposite) try self.add("NOT ");
                if (listed) {
                    try self.to.print(self.arena, "number({s}, {s}, {s})", .{ name, low, high });
                } else try self.to.print(self.arena, "({s} >= {s} AND {s} <= {s})", .{ name, low, name, high });
                return;
            }
            try self.number(name, given);
            if (listed) {
                try self.to.print(self.arena, "number({s}) {s} {s}", .{ name, op, given });
                return;
            }
            try self.to.print(self.arena, "{s} {s} {s}", .{ name, op, given });
            return;
        }
        if (searched_only and !words) {
            // The whole of a value, asked of the field as it is searched.
            if (!eql(u8, op, "=") and !eql(u8, op, "!=")) return self.fail("Field `{s}` is a string: it is asked for a value with `:=` or `:!=`.", .{name});
            try self.to.print(self.arena, "{s}{s} IS \"", .{ if (eql(u8, op, "!=")) "NOT " else "", name });
        } else if (words) {
            try self.to.print(self.arena, "{s}{s} HAS \"", .{ if (eql(u8, op, "!=")) "NOT " else "", name });
        } else try self.to.print(self.arena, "{s} {s} \"", .{ name, op });
        for (given) |byte| {
            if (byte == '"' or byte == '\\') try self.to.append(self.arena, '\\');
            try self.to.append(self.arena, byte);
        }
        try self.to.append(self.arena, '"');
    }

    /// What is compared with a number is written into the filter as it is given, so it has to
    /// be a number, or `true` or `false`.
    fn number(self: *Translator, name: []const u8, given: []const u8) Error!void {
        if (eql(u8, given, "true") or eql(u8, given, "false")) return;
        const value = std.fmt.parseFloat(f64, given) catch std.math.nan(f64);
        if (!std.math.isFinite(value)) return self.fail("Error with filter field `{s}`: Not a number.", .{name});
    }

    /// A value: between backticks as it is, or up to what ends it.
    fn valueText(self: *Translator, enders: []const u8) Error![]const u8 {
        self.space();
        if (self.starts("`")) {
            const end = std.mem.indexOfScalarPos(u8, self.text, self.at + 1, '`') orelse return error.Invalid;
            defer self.at = end + 1;
            return self.text[self.at + 1 .. end];
        }
        const start = self.at;
        while (self.at < self.text.len) : (self.at += 1) {
            const byte = self.text[self.at];
            if (std.mem.indexOfScalar(u8, enders, byte) != null) break;
            if (enders.len == 0 and (self.starts("&&") or self.starts("||") or byte == ')')) break;
        }
        const found = std.mem.trim(u8, self.text[start..self.at], " \t");
        if (found.len == 0) return error.Invalid;
        return found;
    }

    /// `(lat, lng, 5 km)` is a circle; four corners of a box are that box.
    fn place(self: *Translator, name: []const u8) Error!void {
        if (!self.starts("(")) return error.Invalid;
        const end = std.mem.indexOfScalarPos(u8, self.text, self.at, ')') orelse return error.Invalid;
        const inside = self.text[self.at + 1 .. end];
        self.at = end + 1;
        var nums: [8]f64 = undefined;
        var count: usize = 0;
        var unit: []const u8 = "";
        var parts = std.mem.tokenizeScalar(u8, inside, ',');
        while (parts.next()) |raw| {
            var part = std.mem.trim(u8, raw, " \t");
            if (std.mem.endsWith(u8, part, "km") or std.mem.endsWith(u8, part, "mi")) {
                unit = part[part.len - 2 ..];
                part = std.mem.trim(u8, part[0 .. part.len - 2], " \t");
            }
            if (count == nums.len) return self.fail("Only a circle or a box is a place a filter can name.", .{});
            nums[count] = std.fmt.parseFloat(f64, part) catch return error.Invalid;
            count += 1;
        }
        if (count == 3 and unit.len > 0) {
            const metres = nums[2] * (if (eql(u8, unit, "km")) @as(f64, 1000) else 1609.344);
            try self.to.print(self.arena, "geo_radius({s}, {d}, {d}, {d})", .{ name, nums[0], nums[1], metres });
            return;
        }
        if (count != 8) return self.fail("Only a circle or a box is a place a filter can name.", .{});
        var south = nums[0];
        var north = nums[0];
        var west = nums[1];
        var east = nums[1];
        for (0..4) |corner| {
            south = @min(south, nums[corner * 2]);
            north = @max(north, nums[corner * 2]);
            west = @min(west, nums[corner * 2 + 1]);
            east = @max(east, nums[corner * 2 + 1]);
        }
        for (0..4) |corner| {
            const lat = nums[corner * 2];
            const lng = nums[corner * 2 + 1];
            if ((lat != south and lat != north) or (lng != west and lng != east)) return self.fail("Only a circle or a box is a place a filter can name.", .{});
        }
        try self.to.print(self.arena, "geo_box({s}, {d}, {d}, {d}, {d})", .{ name, south, west, north, east });
    }
};

// ---- Searching ----

/// The parameters of one search: from the address, or from one member of a multi-search
/// laid over what the address gives them all.
const Params = struct {
    /// Zero-copy view of URL query params when no overlay is needed.
    base: []const http.QueryParam = &.{},
    names: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList([]const u8) = .empty,

    fn get(self: *const Params, name: []const u8) ?[]const u8 {
        var at = self.names.items.len;
        while (at > 0) {
            at -= 1;
            if (eql(u8, self.names.items[at], name)) return self.values.items[at];
        }
        var bi = self.base.len;
        while (bi > 0) {
            bi -= 1;
            if (eql(u8, self.base[bi].key, name)) return self.base[bi].value;
        }
        return null;
    }

    fn set(self: *Params, arena: Allocator, name: []const u8, value: []const u8) !void {
        try self.names.append(arena, name);
        try self.values.append(arena, value);
    }

    fn number(self: *const Params, name: []const u8, default: usize) !usize {
        const given = self.get(name) orelse return default;
        return std.fmt.parseInt(usize, given, 10) catch error.InvalidParameter;
    }

    fn flag(self: *const Params, name: []const u8, default: bool) bool {
        const given = self.get(name) orelse return default;
        return eql(u8, given, "true") or eql(u8, given, "1");
    }
};

/// Single-pass parsed Typesense search parameters to avoid ~35 linear scans per request.
const SearchParams = struct {
    q: ?[]const u8 = null,
    query_by: ?[]const u8 = null,
    query_by_weights: ?[]const u8 = null,
    infix: ?[]const u8 = null,
    filter_by: ?[]const u8 = null,
    sort_by: ?[]const u8 = null,
    facet_by: ?[]const u8 = null,
    facet_query: ?[]const u8 = null,
    max_facet_values: ?[]const u8 = null,
    group_by: ?[]const u8 = null,
    group_limit: ?[]const u8 = null,
    group_missing_values: ?[]const u8 = null,
    per_page: ?[]const u8 = null,
    page: ?[]const u8 = null,
    limit: ?[]const u8 = null,
    offset: ?[]const u8 = null,
    count: ?[]const u8 = null,
    num_typos: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    drop_tokens_threshold: ?[]const u8 = null,
    typo_tokens_threshold: ?[]const u8 = null,
    search_cutoff_ms: ?[]const u8 = null,
    enable_overrides: ?[]const u8 = null,
    curation_tags: ?[]const u8 = null,
    override_tags: ?[]const u8 = null,
    stopwords: ?[]const u8 = null,
    enable_synonyms: ?[]const u8 = null,
    synonym_sets: ?[]const u8 = null,
    min_len_1typo: ?[]const u8 = null,
    min_len_2typo: ?[]const u8 = null,
    filter_curated_hits: ?[]const u8 = null,
    enable_highlight: ?[]const u8 = null,
    enable_highlight_v1: ?[]const u8 = null,
    highlight_fields: ?[]const u8 = null,
    highlight_full_fields: ?[]const u8 = null,
    highlight_start_tag: ?[]const u8 = null,
    highlight_end_tag: ?[]const u8 = null,
    highlight_affix_num_tokens: ?[]const u8 = null,
    snippet_threshold: ?[]const u8 = null,
    include_fields: ?[]const u8 = null,
    exclude_fields: ?[]const u8 = null,
    enable_analytics: ?[]const u8 = null,
    vector_query: ?[]const u8 = null,
    pinned_hits: ?[]const u8 = null,
    hidden_hits: ?[]const u8 = null,
    sort_facet_values_by: ?[]const u8 = null,
    split_join_tokens: ?[]const u8 = null,

    inline fn put(self: *SearchParams, key: []const u8, val: []const u8) void {
        if (key.len == 0) return;
        switch (key[0]) {
            'q' => {
                if (eql(u8, key, "q")) self.q = val else if (eql(u8, key, "query_by")) self.query_by = val else if (eql(u8, key, "query_by_weights")) self.query_by_weights = val;
            },
            'f' => {
                if (eql(u8, key, "filter_by")) self.filter_by = val else if (eql(u8, key, "facet_by")) self.facet_by = val else if (eql(u8, key, "facet_query")) self.facet_query = val else if (eql(u8, key, "filter_curated_hits")) self.filter_curated_hits = val;
            },
            's' => {
                if (eql(u8, key, "sort_by")) self.sort_by = val else if (eql(u8, key, "search_cutoff_ms")) self.search_cutoff_ms = val else if (eql(u8, key, "stopwords")) self.stopwords = val else if (eql(u8, key, "snippet_threshold")) self.snippet_threshold = val else if (eql(u8, key, "sort_facet_values_by")) self.sort_facet_values_by = val else if (eql(u8, key, "synonym_sets")) self.synonym_sets = val else if (eql(u8, key, "split_join_tokens")) self.split_join_tokens = val;
            },
            'p' => {
                if (eql(u8, key, "per_page")) self.per_page = val else if (eql(u8, key, "page")) self.page = val else if (eql(u8, key, "prefix")) self.prefix = val else if (eql(u8, key, "pinned_hits")) self.pinned_hits = val;
            },
            'i' => {
                if (eql(u8, key, "infix")) self.infix = val else if (eql(u8, key, "include_fields")) self.include_fields = val;
            },
            'e' => {
                if (eql(u8, key, "exclude_fields")) self.exclude_fields = val else if (eql(u8, key, "enable_overrides")) self.enable_overrides = val else if (eql(u8, key, "enable_synonyms")) self.enable_synonyms = val else if (eql(u8, key, "enable_highlight")) self.enable_highlight = val else if (eql(u8, key, "enable_highlight_v1")) self.enable_highlight_v1 = val else if (eql(u8, key, "enable_analytics")) self.enable_analytics = val;
            },
            'g' => {
                if (eql(u8, key, "group_by")) self.group_by = val else if (eql(u8, key, "group_limit")) self.group_limit = val else if (eql(u8, key, "group_missing_values")) self.group_missing_values = val;
            },
            'h' => {
                if (eql(u8, key, "highlight_fields")) self.highlight_fields = val else if (eql(u8, key, "highlight_full_fields")) self.highlight_full_fields = val else if (eql(u8, key, "highlight_start_tag")) self.highlight_start_tag = val else if (eql(u8, key, "highlight_end_tag")) self.highlight_end_tag = val else if (eql(u8, key, "highlight_affix_num_tokens")) self.highlight_affix_num_tokens = val else if (eql(u8, key, "hidden_hits")) self.hidden_hits = val;
            },
            'v' => {
                if (eql(u8, key, "vector_query")) self.vector_query = val;
            },
            'l' => {
                if (eql(u8, key, "limit")) self.limit = val;
            },
            'o' => {
                if (eql(u8, key, "offset")) self.offset = val else if (eql(u8, key, "override_tags")) self.override_tags = val;
            },
            'c' => {
                if (eql(u8, key, "count")) self.count = val else if (eql(u8, key, "curation_tags")) self.curation_tags = val;
            },
            'n' => {
                if (eql(u8, key, "num_typos")) self.num_typos = val;
            },
            'd' => {
                if (eql(u8, key, "drop_tokens_threshold")) self.drop_tokens_threshold = val;
            },
            't' => {
                if (eql(u8, key, "typo_tokens_threshold")) self.typo_tokens_threshold = val;
            },
            'm' => {
                if (eql(u8, key, "max_facet_values")) self.max_facet_values = val else if (eql(u8, key, "min_len_1typo")) self.min_len_1typo = val else if (eql(u8, key, "min_len_2typo")) self.min_len_2typo = val;
            },
            else => {},
        }
    }

    fn from(params: *const Params) SearchParams {
        var sp = SearchParams{};
        for (params.base) |one| sp.put(one.key, one.value);
        for (params.names.items, params.values.items) |k, v| sp.put(k, v);
        return sp;
    }

    inline fn flagVal(raw: ?[]const u8, default: bool) bool {
        const given = raw orelse return default;
        return eql(u8, given, "true") or eql(u8, given, "1");
    }

    inline fn numVal(raw: ?[]const u8, default: usize) !usize {
        const given = raw orelse return default;
        return std.fmt.parseInt(usize, given, 10) catch error.InvalidParameter;
    }
};

/// What went wrong with one search, in Typesense's words.
const Trouble = struct { status: u16 = 400, message: []const u8 = "" };

fn textMatch(score: search.segment.Score) u64 {
    return (@as(u64, 255 - @min(score.missing, 255)) << 48) | (@as(u64, 255 - @min(score.typos, 255)) << 40) |
        (@as(u64, 65535 - @min(score.proximity, 65535)) << 24) | (@as(u64, 255 - @min(score.attribute, 255)) << 8) |
        @as(u64, 1 - @min(score.inexact, 1));
}

fn distance(from: [2]f64, to: [2]f64) f64 {
    return search.columns.distance(from, to);
}

/// How the words of a query are shown in the documents it found.
pub const Marks = struct {
    words: []const Asked,
    fields: []const []const u8,
    full: []const []const u8,
    open: []const u8,
    close: []const u8,
    affix: usize,
    threshold: usize,
    config: search.analysis.Config,
    same: ?*const Same,
    infix: bool = false,
    v1: bool = true,

    const Span = struct { start: u32, end: u32, from: u32, until: u32, hit: bool };

    /// Reusable scratch buffers across hits in one search response.
    pub const Scratch = struct {
        spans: std.ArrayList(Span) = .empty,
        matched: std.ArrayList([]const u8) = .empty,
        by_name: std.ArrayList(u8) = .empty,
        listed: std.ArrayList(u8) = .empty,
        common: std.ArrayList(u8) = .empty,
    };

    const Asked = struct {
        text: []const u8,
        chars: usize = 0,
        prefix: bool = false,
        typos: u8 = 0,
        automaton: ?search.levenshtein.Automaton = null,
        synonyms: []const []const u8 = &.{},
    };

    /// The words of a query as they are looked for in what it found. `typos` is whether any of
    /// that was found by words with typos, and `variants` are the other wordings asked for.
    fn wordsOf(arena: Allocator, q: []const u8, config: search.analysis.Config, options: search.segment.SearchOptions, typos: bool, same: ?*const Same, variants: []const []const u8) ![]const Asked {
        var asked: std.ArrayList(Asked) = .empty;
        var tokens = search.analysis.Tokenizer.init(q, config);
        var token_buf: [search.analysis.max_token_len]u8 = undefined;
        while (tokens.next(&token_buf)) |token| {
            const chars = std.unicode.utf8CountCodepoints(token.text) catch token.text.len;
            const most: u8 = if (chars >= options.min_len_two_typos) @min(options.typos, 2) else if (chars >= options.min_len_one_typo) @min(options.typos, 1) else 0;
            const word = try arena.dupe(u8, token.text);
            try asked.append(arena, .{
                .text = word,
                .chars = chars,
                .typos = most,
                .automaton = if (most > 0 and typos) search.levenshtein.Automaton.init(word, most, false) else null,
                .synonyms = if (same) |it| Same.of(it, word) else &.{},
            });
        }
        if (asked.items.len > 0 and options.prefix) asked.items[asked.items.len - 1].prefix = true;
        // Include tokens from multi-word synonym expansions so synonym hits are highlighted too.
        for (variants) |variant| {
            var vtokens = search.analysis.Tokenizer.init(variant, config);
            while (vtokens.next(&token_buf)) |token| {
                const seen = for (asked.items) |prev| {
                    if (eql(u8, prev.text, token.text)) break true;
                } else false;
                if (seen) continue;
                const chars = std.unicode.utf8CountCodepoints(token.text) catch token.text.len;
                try asked.append(arena, .{ .text = try arena.dupe(u8, token.text), .chars = chars });
            }
        }
        return asked.items;
    }

    /// For a search by the node's own API: `"highlight":{field:{...}}` of each document.
    pub fn plain(arena: Allocator, q: []const u8, config: search.analysis.Config, options: search.segment.SearchOptions, typos: bool, rules: ?*const Rules, fields: []const []const u8, open: []const u8, close: []const u8) !Marks {
        return .{
            .words = try wordsOf(arena, q, config, options, typos, if (rules) |it| it.same else null, if (rules) |it| it.variants else &.{}),
            .fields = fields,
            .full = &.{},
            .open = open,
            .close = close,
            .affix = 4,
            .threshold = 30,
            .config = config,
            .same = null,
            .infix = options.infix != .off,
            .v1 = false,
        };
    }

    /// Writes `,"highlight":{...}` of one document.
    pub fn show(self: *const Marks, a: Allocator, to: *std.ArrayList(u8), document: []const u8, scratch: *Scratch) !void {
        var values: [16]?[]const u8 = @splat(null);
        var no_point: ?[2]f64 = null;
        if (self.fields.len <= values.len and scanPlainDoc(document, self.fields, values[0..self.fields.len], null, &no_point)) {
            return self.ofPlain(a, to, values[0..self.fields.len], scratch);
        }
        const parsed = std.json.parseFromSliceLeaky(Value, a, document, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Value.null,
        };
        if (parsed != .object) return to.appendSlice(a, ",\"highlight\":{}");
        return self.of(a, to, parsed.object);
    }

    const whole = std.math.maxInt(usize);

    const MatchSpan = struct {
        from_chars: usize = 0,
        len_chars: usize = whole,
    };

    /// Which character span of a word is marked, or null for none.
    fn matches(self: *const Marks, token: []const u8) ?MatchSpan {
        var prefix_len: ?usize = null;
        var infix_hit: ?MatchSpan = null;
        for (self.words) |*word| {
            if (eql(u8, word.text, token)) return .{ .from_chars = 0, .len_chars = whole };
            if (word.automaton) |*automaton| {
                if (automaton.distanceOf(token) <= word.typos) return .{ .from_chars = 0, .len_chars = whole };
            }
            for (word.synonyms) |other| {
                if (eql(u8, other, token)) return .{ .from_chars = 0, .len_chars = whole };
            }
            if (word.prefix and std.mem.startsWith(u8, token, word.text)) {
                prefix_len = @max(prefix_len orelse 0, word.chars);
            } else if (self.infix and word.text.len > 0) {
                if (std.mem.indexOf(u8, token, word.text) != null) {
                    // Typesense 30.2 highlights the entire token matched via infix.
                    infix_hit = .{ .from_chars = 0, .len_chars = whole };
                }
            }
        }
        if (prefix_len) |len| return .{ .from_chars = 0, .len_chars = len };
        return infix_hit;
    }

    const Marked = struct { snippet: []const u8, value: []const u8, matched: []const []const u8 };

    /// One string with the words that match marked: all of it, and the part around the
    /// first of them when it is long.
    fn mark(self: *const Marks, a: Allocator, raw: []const u8) !Marked {
        var scratch = Scratch{};
        return self.markWith(a, raw, &scratch);
    }

    fn markWith(self: *const Marks, a: Allocator, raw: []const u8, scratch: *Scratch) !Marked {
        scratch.spans.clearRetainingCapacity();
        scratch.matched.clearRetainingCapacity();
        var tokens = search.analysis.Tokenizer.init(raw, self.config);
        var buf: [search.analysis.max_token_len]u8 = undefined;
        var first: ?usize = null;
        while (tokens.next(&buf)) |token| {
            const m = self.matches(token.text);
            var from = token.start;
            var until = token.end;
            if (m) |span| {
                if (span.len_chars != whole) {
                    var at: usize = token.start;
                    var skip = span.from_chars;
                    while (skip > 0 and at < token.end) : (skip -= 1) at += std.unicode.utf8ByteSequenceLength(raw[at]) catch 1;
                    from = @intCast(@min(at, token.end));
                    var left = span.len_chars;
                    while (left > 0 and at < token.end) : (left -= 1) at += std.unicode.utf8ByteSequenceLength(raw[at]) catch 1;
                    until = @intCast(@min(at, token.end));
                }
                if (first == null) first = scratch.spans.items.len;
                try scratch.matched.append(a, raw[from..until]);
            }
            try scratch.spans.append(a, .{ .start = token.start, .end = token.end, .from = from, .until = until, .hit = m != null });
        }
        if (scratch.matched.items.len == 0) return .{ .snippet = raw, .value = raw, .matched = &.{} };
        const write = struct {
            fn part(marks: *const Marks, to: Allocator, text: []const u8, all: []const Span, from: usize, until: usize) ![]const u8 {
                if (all.len == 0) return text;
                const begin: usize = if (from == 0) 0 else all[from].start;
                const finish: usize = if (until == all.len) text.len else all[until - 1].end;
                var made: std.ArrayList(u8) = .empty;
                var at = begin;
                for (all[from..until]) |span| {
                    try made.appendSlice(to, text[at..span.from]);
                    if (span.hit) try made.appendSlice(to, marks.open);
                    try made.appendSlice(to, text[span.from..span.until]);
                    if (span.hit) try made.appendSlice(to, marks.close);
                    try made.appendSlice(to, text[span.until..span.end]);
                    at = span.end;
                }
                try made.appendSlice(to, text[at..finish]);
                return made.items;
            }
        }.part;
        const value = try write(self, a, raw, scratch.spans.items, 0, scratch.spans.items.len);
        var snippet = value;
        if (scratch.spans.items.len > self.threshold) if (first) |at| {
            snippet = try write(self, a, raw, scratch.spans.items, at -| self.affix, @min(at + self.affix + 1, scratch.spans.items.len));
        };
        return .{ .snippet = snippet, .value = value, .matched = scratch.matched.items };
    }

    /// `"highlight":{...},"highlights":[...]` of one document using pre-extracted plain string
    /// field values (zero DOM parse, zero `Stringify.valueAlloc`).
    fn ofPlain(self: *const Marks, a: Allocator, to: *std.ArrayList(u8), vals: []const ?[]const u8, scratch: *Scratch) !void {
        scratch.by_name.clearRetainingCapacity();
        scratch.listed.clearRetainingCapacity();
        for (self.fields, vals) |name, maybe_raw| {
            const raw = maybe_raw orelse continue;
            const one = try self.markWith(a, raw, scratch);
            if (one.matched.len == 0) continue;
            const in_full = for (self.full) |f| {
                if (eql(u8, f, name)) break true;
            } else false;
            if (scratch.by_name.items.len > 0) try scratch.by_name.append(a, ',');
            if (self.v1 and scratch.listed.items.len > 0) try scratch.listed.append(a, ',');

            // What the two forms have in common is written, and its text escaped, once.
            const common = &scratch.common;
            common.clearRetainingCapacity();
            try common.appendSlice(a, "\"matched_tokens\":[");
            for (one.matched, 0..) |tok, ti| {
                if (ti > 0) try common.append(a, ',');
                try server.appendJsonString(a, common, tok);
            }
            try common.appendSlice(a, "],\"snippet\":");
            try server.appendJsonString(a, common, one.snippet);
            if (in_full) {
                try common.appendSlice(a, ",\"value\":");
                try server.appendJsonString(a, common, one.value);
            }
            try common.append(a, '}');

            try server.appendJsonString(a, &scratch.by_name, name);
            try scratch.by_name.appendSlice(a, ":{");
            try scratch.by_name.appendSlice(a, common.items);
            if (self.v1) {
                try scratch.listed.appendSlice(a, "{\"field\":");
                try server.appendJsonString(a, &scratch.listed, name);
                try scratch.listed.append(a, ',');
                try scratch.listed.appendSlice(a, common.items);
            }
        }
        try to.appendSlice(a, ",\"highlight\":{");
        try to.appendSlice(a, scratch.by_name.items);
        if (self.v1) {
            try to.appendSlice(a, "},\"highlights\":[");
            try to.appendSlice(a, scratch.listed.items);
            try to.append(a, ']');
        } else {
            try to.append(a, '}');
        }
    }

    /// Scans top-level JSON fields directly from `raw_doc` without building a `std.json.Value`
    /// DOM. Returns `false` if any requested highlight field is an array/object/escaped string
    /// or if the JSON is non-trivial, so the caller falls back cleanly to DOM parsing.
    fn scanPlainDoc(
        raw_doc: []const u8,
        fields: []const []const u8,
        out_vals: []?[]const u8,
        geo_name: ?[]const u8,
        geo_out: *?[2]f64,
    ) bool {
        @memset(out_vals, null);
        geo_out.* = null;
        for (fields) |fname| if (std.mem.indexOfScalar(u8, fname, '.') != null) return false;
        if (geo_name) |gn| if (std.mem.indexOfScalar(u8, gn, '.') != null) return false;
        // Once all are found the rest need not be read: a document that has a key twice is
        // refused when it is written.
        var missing = fields.len + @intFromBool(geo_name != null);
        if (missing == 0) return true;
        var i: usize = 0;
        while (i < raw_doc.len and (raw_doc[i] == ' ' or raw_doc[i] == '\t' or raw_doc[i] == '\r' or raw_doc[i] == '\n')) : (i += 1) {}
        if (i >= raw_doc.len or raw_doc[i] != '{') return false;
        i += 1;
        while (true) {
            while (i < raw_doc.len and (raw_doc[i] == ' ' or raw_doc[i] == '\t' or raw_doc[i] == '\r' or raw_doc[i] == '\n')) : (i += 1) {}
            if (i >= raw_doc.len) return false;
            if (raw_doc[i] == '}') return true;
            if (raw_doc[i] != '"') return false;
            i += 1;
            const ks = i;
            while (i < raw_doc.len and raw_doc[i] != '"' and raw_doc[i] != '\\') : (i += 1) {}
            if (i >= raw_doc.len or raw_doc[i] == '\\') return false;
            const key = raw_doc[ks..i];
            i += 1;
            while (i < raw_doc.len and (raw_doc[i] == ' ' or raw_doc[i] == '\t' or raw_doc[i] == '\r' or raw_doc[i] == '\n')) : (i += 1) {}
            if (i >= raw_doc.len or raw_doc[i] != ':') return false;
            i += 1;
            while (i < raw_doc.len and (raw_doc[i] == ' ' or raw_doc[i] == '\t' or raw_doc[i] == '\r' or raw_doc[i] == '\n')) : (i += 1) {}
            if (i >= raw_doc.len) return false;

            var matched_field: ?usize = null;
            for (fields, 0..) |fname, fi| {
                if (eql(u8, fname, key)) {
                    matched_field = fi;
                    break;
                }
            }
            const is_geo = if (geo_name) |gn| eql(u8, gn, key) else false;

            if (raw_doc[i] == '"') {
                i += 1;
                const vs = i;
                var has_escape = false;
                while (true) : (i += 1) {
                    i = plainUntil(raw_doc, i);
                    if (i >= raw_doc.len) break;
                    const c = raw_doc[i];
                    if (c == '\\') {
                        has_escape = true;
                        i += 1;
                        if (i >= raw_doc.len) return false;
                    } else if (c == '"') {
                        break;
                    }
                }
                if (i >= raw_doc.len) return false;
                if (matched_field) |fi| {
                    if (has_escape) return false;
                    out_vals[fi] = raw_doc[vs..i];
                    missing -= 1;
                    if (missing == 0) return true;
                }
                i += 1;
            } else if (raw_doc[i] == '[' or raw_doc[i] == '{') {
                if (matched_field != null) return false;
                const arr_start = i;
                var depth: usize = 0;
                var in_s = false;
                while (i < raw_doc.len) : (i += 1) {
                    const c = raw_doc[i];
                    if (in_s) {
                        if (c == '\\') {
                            i += 1;
                            if (i >= raw_doc.len) return false;
                        } else if (c == '"') in_s = false;
                    } else if (c == '"') {
                        in_s = true;
                    } else if (c == '[' or c == '{') {
                        depth += 1;
                    } else if (c == ']' or c == '}') {
                        depth -= 1;
                        if (depth == 0) {
                            i += 1;
                            break;
                        }
                    }
                }
                if (depth != 0) return false;
                if (is_geo and raw_doc[arr_start] == '[') {
                    const inner = std.mem.trim(u8, raw_doc[arr_start + 1 .. i - 1], " \t\r\n");
                    const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return false;
                    if (std.mem.indexOfScalar(u8, inner[comma + 1 ..], ',') != null) return false;
                    const lat = std.fmt.parseFloat(f64, std.mem.trim(u8, inner[0..comma], " \t\r\n")) catch return false;
                    const lng = std.fmt.parseFloat(f64, std.mem.trim(u8, inner[comma + 1 ..], " \t\r\n")) catch return false;
                    geo_out.* = .{ lat, lng };
                    missing -= 1;
                    if (missing == 0) return true;
                }
            } else {
                while (i < raw_doc.len and raw_doc[i] != ',' and raw_doc[i] != '}') : (i += 1) {}
            }

            while (i < raw_doc.len and (raw_doc[i] == ' ' or raw_doc[i] == '\t' or raw_doc[i] == '\r' or raw_doc[i] == '\n')) : (i += 1) {}
            if (i >= raw_doc.len) return false;
            if (raw_doc[i] == ',') {
                i += 1;
                continue;
            }
            if (raw_doc[i] == '}') return true;
            return false;
        }
    }

    /// `"highlight":{...},"highlights":[...]` of one document.
    fn of(self: *const Marks, a: Allocator, to: *std.ArrayList(u8), doc: std.json.ObjectMap) !void {
        const json = struct {
            fn of(arena: Allocator, value: anytype) ![]const u8 {
                return std.json.Stringify.valueAlloc(arena, value, .{});
            }
        }.of;
        var by_name: std.ArrayList(u8) = .empty;
        var listed: std.ArrayList(u8) = .empty;
        for (self.fields) |name| {
            const value = (try search.document.getPath(a, .{ .object = doc }, name)) orelse continue;
            const in_full = for (self.full) |one| {
                if (eql(u8, one, name)) break true;
            } else false;
            switch (value) {
                .string => |raw| {
                    const one = try self.mark(a, raw);
                    if (one.matched.len == 0) continue;
                    if (by_name.items.len > 0) try by_name.append(a, ',');
                    if (listed.items.len > 0) try listed.append(a, ',');
                    const tokens = try json(a, one.matched);
                    const snippet = try json(a, one.snippet);
                    try by_name.print(a, "{s}:{{\"matched_tokens\":{s},\"snippet\":{s}", .{ try json(a, name), tokens, snippet });
                    try listed.print(a, "{{\"field\":{s},\"matched_tokens\":{s},\"snippet\":{s}", .{ try json(a, name), tokens, snippet });
                    if (in_full) {
                        const full = try json(a, one.value);
                        try by_name.print(a, ",\"value\":{s}", .{full});
                        try listed.print(a, ",\"value\":{s}", .{full});
                    }
                    try by_name.append(a, '}');
                    try listed.append(a, '}');
                },
                .object => |obj| {
                    var sub_by_name: std.ArrayList(u8) = .empty;
                    var obj_it = obj.iterator();
                    while (obj_it.next()) |entry_kv| {
                        if (entry_kv.value_ptr.* != .string) continue;
                        const one = try self.mark(a, entry_kv.value_ptr.string);
                        if (one.matched.len == 0) continue;
                        const sub_path = try std.fmt.allocPrint(a, "{s}.{s}", .{ name, entry_kv.key_ptr.* });
                        const tokens = try json(a, one.matched);
                        const snippet = try json(a, one.snippet);
                        if (sub_by_name.items.len > 0) try sub_by_name.append(a, ',');
                        try sub_by_name.print(a, "{s}:{{\"matched_tokens\":{s},\"snippet\":{s}}}", .{ try json(a, entry_kv.key_ptr.*), tokens, snippet });
                        if (listed.items.len > 0) try listed.append(a, ',');
                        try listed.print(a, "{{\"field\":{s},\"matched_tokens\":{s},\"snippet\":{s}}}", .{ try json(a, sub_path), tokens, snippet });
                    }
                    if (sub_by_name.items.len > 0) {
                        if (by_name.items.len > 0) try by_name.append(a, ',');
                        try by_name.print(a, "{s}:{{{s}}}", .{ try json(a, name), sub_by_name.items });
                    }
                },
                .array => |list| {
                    var each: std.ArrayList(u8) = .empty;
                    var indices: std.ArrayList(usize) = .empty;
                    var tokens: std.ArrayList(u8) = .empty;
                    var snippets: std.ArrayList(u8) = .empty;
                    for (list.items, 0..) |item, at| {
                        if (item != .string) continue;
                        const one = try self.mark(a, item.string);
                        if (each.items.len > 0) try each.append(a, ',');
                        try each.print(a, "{{\"matched_tokens\":{s},\"snippet\":{s}}}", .{ try json(a, one.matched), try json(a, one.snippet) });
                        if (one.matched.len == 0) continue;
                        if (indices.items.len > 0) {
                            try tokens.append(a, ',');
                            try snippets.append(a, ',');
                        }
                        try indices.append(a, at);
                        try tokens.appendSlice(a, try json(a, one.matched));
                        try snippets.appendSlice(a, try json(a, one.snippet));
                    }
                    if (indices.items.len == 0) continue;
                    if (by_name.items.len > 0) try by_name.append(a, ',');
                    if (listed.items.len > 0) try listed.append(a, ',');
                    try by_name.print(a, "{s}:[{s}]", .{ try json(a, name), each.items });
                    try listed.print(a, "{{\"field\":{s},\"indices\":{s},\"matched_tokens\":[{s}],\"snippets\":[{s}]}}", .{ try json(a, name), try json(a, indices.items), tokens.items, snippets.items });
                },
                else => continue,
            }
        }
        if (self.v1) {
            try to.print(a, ",\"highlight\":{{{s}}},\"highlights\":[{s}]", .{ by_name.items, listed.items });
        } else {
            try to.print(a, ",\"highlight\":{{{s}}}", .{by_name.items});
        }
    }
};

/// One document of the page while several searches' pages are put in one order.
const Ranked = struct {
    hit: search.collection.Hit,
    place: usize,
    keys: [3]Key = @splat(.none),

    const Key = union(enum) { none, number: f64, text: []const u8 };

    fn keyOf(value: ?Value) Key {
        const given = value orelse return .none;
        return switch (given) {
            .integer => |n| .{ .number = @floatFromInt(n) },
            .float => |n| .{ .number = n },
            .bool => |yes| .{ .number = @floatFromInt(@intFromBool(yes)) },
            .string => |bytes| .{ .text = bytes },
            else => .none,
        };
    }

    fn before(sorts: []const search.query.SortBy, a: Ranked, b: Ranked) bool {
        if (sorts.len == 0) {
            if (a.hit.score.key() != b.hit.score.key()) return a.hit.score.key() < b.hit.score.key();
        }
        for (sorts, 0..) |sort, at| {
            switch (sort) {
                .relevance => if (a.hit.score.key() != b.hit.score.key()) return a.hit.score.key() < b.hit.score.key(),
                else => {
                    const descending = switch (sort) {
                        .column => |it| it.descending,
                        .distance => |it| it.descending,
                        else => false,
                    };
                    const x = a.keys[at];
                    const y = b.keys[at];
                    // A document without the value comes after every one that has it.
                    if (x == .none or y == .none) {
                        if (x == .none and y == .none) continue;
                        return y == .none;
                    }
                    const order: std.math.Order = if (x == .number and y == .number) std.math.order(x.number, y.number) else if (x == .text and y == .text) std.mem.order(u8, x.text, y.text) else .eq;
                    if (order == .eq) continue;
                    return (order == .lt) != descending;
                },
            }
        }
        return a.place < b.place;
    }
};

const PlaceholderBinding = struct {
    name: []const u8,
    value: []const u8,
};

const CurationMatch = struct {
    start: usize = 0,
    end: usize = 0,
    bindings: []const PlaceholderBinding = &.{},
};

const PatternPart = union(enum) {
    literal: []const u8,
    placeholder: []const u8,
};

fn isSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

fn parsePattern(arena: Allocator, pattern: []const u8) ![]const PatternPart {
    var parts: std.ArrayList(PatternPart) = .empty;
    var i: usize = 0;
    while (i < pattern.len) {
        while (i < pattern.len and isSpaceByte(pattern[i])) i += 1;
        if (i >= pattern.len) break;
        if (pattern[i] == '{') {
            if (std.mem.indexOfScalarPos(u8, pattern, i + 1, '}')) |close| {
                const name = std.mem.trim(u8, pattern[i + 1 .. close], " \t");
                if (name.len > 0) {
                    try parts.append(arena, .{ .placeholder = name });
                    i = close + 1;
                    continue;
                }
            }
        }
        const start = i;
        while (i < pattern.len and pattern[i] != '{') i += 1;
        const lit = std.mem.trim(u8, pattern[start..i], " \t");
        if (lit.len > 0) try parts.append(arena, .{ .literal = lit });
    }
    return parts.items;
}

fn candidateValuesFor(arena: Allocator, entry: *Entry, field: Field) !?[]const []const u8 {
    if (!field.facet or field.kind() == null or field.kind() == .geo) return null;
    const is_bool = eql(u8, field.type, "bool");
    const res = entry.collection.find(arena, "", .{
        .facets = &.{.{ .column = field.name, .limit = 4096 }},
        .limit = 0,
    }) catch return null;
    if (res.facets.len == 0) return &.{};
    var vals: std.ArrayList([]const u8) = .empty;
    for (res.facets[0].values) |v| {
        const s = switch (v.value) {
            .keyword => |text| text,
            .int => |n| if (is_bool) (if (n != 0) "true" else "false") else try std.fmt.allocPrint(arena, "{d}", .{n}),
            .float => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
        };
        if (s.len > 0) try vals.append(arena, s);
    }
    // Longest first so multi-word facet values (e.g. "science fiction") win over shorter prefixes.
    std.sort.pdq([]const u8, vals.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return a.len > b.len;
        }
    }.lt);
    return vals.items;
}

fn textFieldHasValue(arena: Allocator, entry: *Entry, field_name: []const u8, cand: []const u8) bool {
    var fbuf: std.ArrayList(u8) = .empty;
    fbuf.appendSlice(arena, field_name) catch return false;
    fbuf.appendSlice(arena, " IS \"") catch return false;
    for (cand) |b| {
        if (b == '"' or b == '\\') fbuf.append(arena, '\\') catch return false;
        fbuf.append(arena, b) catch return false;
    }
    fbuf.append(arena, '"') catch return false;
    const expr = search.filter.parse(arena, fbuf.items, null) catch return false;
    const res = entry.collection.find(arena, "", .{ .filter = expr, .limit = 1 }) catch return false;
    return res.hits.len > 0;
}

fn matchPartsAt(
    arena: Allocator,
    entry: *Entry,
    declared: Declared,
    asked: []const u8,
    parts: []const PatternPart,
    cand_lists: []const ?[]const []const u8,
    part_idx: usize,
    pos_in: usize,
    exact: bool,
    bindings: *std.ArrayList(PlaceholderBinding),
) !?usize {
    var pos = pos_in;
    if (part_idx > 0) {
        if (pos >= asked.len or !isSpaceByte(asked[pos])) return null;
        while (pos < asked.len and isSpaceByte(asked[pos])) pos += 1;
    }
    if (part_idx == parts.len) {
        return if (exact) (if (pos == asked.len) pos else null) else pos;
    }
    switch (parts[part_idx]) {
        .literal => |lit| {
            // Match whitespace-separated words of `lit` case-insensitively.
            var lit_words = std.mem.tokenizeAny(u8, lit, " \t");
            var cur = pos;
            var first_word = true;
            while (lit_words.next()) |w| {
                if (!first_word) {
                    if (cur >= asked.len or !isSpaceByte(asked[cur])) return null;
                    while (cur < asked.len and isSpaceByte(asked[cur])) cur += 1;
                }
                first_word = false;
                if (cur + w.len > asked.len) return null;
                if (!std.ascii.eqlIgnoreCase(asked[cur .. cur + w.len], w)) return null;
                cur += w.len;
                if (cur < asked.len and !isSpaceByte(asked[cur])) return null;
            }
            if (part_idx + 1 == parts.len) {
                return if (exact) (if (cur == asked.len) cur else null) else cur;
            }
            return try matchPartsAt(arena, entry, declared, asked, parts, cand_lists, part_idx + 1, cur, exact, bindings);
        },
        .placeholder => |name| {
            const saved = bindings.items.len;
            if (cand_lists[part_idx]) |cands| {
                for (cands) |cand| {
                    if (pos + cand.len > asked.len) continue;
                    if (!std.ascii.eqlIgnoreCase(asked[pos .. pos + cand.len], cand)) continue;
                    const end = pos + cand.len;
                    if (end < asked.len and !isSpaceByte(asked[end])) continue;
                    try bindings.append(arena, .{ .name = name, .value = cand });
                    const done = if (part_idx + 1 == parts.len)
                        (if (exact) (if (end == asked.len) @as(?usize, end) else null) else @as(?usize, end))
                    else
                        try matchPartsAt(arena, entry, declared, asked, parts, cand_lists, part_idx + 1, end, exact, bindings);
                    if (done) |fin| return fin;
                    bindings.shrinkRetainingCapacity(saved);
                }
                return null;
            }
            // Non-facet text field: try word-boundary spans longest-first and verify via `IS`.
            var ends: std.ArrayList(usize) = .empty;
            var scan = pos;
            while (scan < asked.len) {
                while (scan < asked.len and !isSpaceByte(asked[scan])) scan += 1;
                try ends.append(arena, scan);
                while (scan < asked.len and isSpaceByte(asked[scan])) scan += 1;
            }
            var idx = ends.items.len;
            while (idx > 0) {
                idx -= 1;
                const end = ends.items[idx];
                const cand = asked[pos..end];
                if (!textFieldHasValue(arena, entry, name, cand)) continue;
                try bindings.append(arena, .{ .name = name, .value = cand });
                const done = if (part_idx + 1 == parts.len)
                    (if (exact) (if (end == asked.len) @as(?usize, end) else null) else @as(?usize, end))
                else
                    try matchPartsAt(arena, entry, declared, asked, parts, cand_lists, part_idx + 1, end, exact, bindings);
                if (done) |fin| return fin;
                bindings.shrinkRetainingCapacity(saved);
            }
            return null;
        },
    }
}

fn matchCurationQuery(arena: Allocator, entry: *Entry, declared: Declared, asked: []const u8, want: []const u8, match_mode: []const u8) !?CurationMatch {
    if (want.len == 0 or asked.len == 0) return null;
    const is_contains = eql(u8, match_mode, "contains");
    if (std.mem.indexOfScalar(u8, want, '{') == null) {
        if (is_contains) {
            // Whole words: a rule for `art` is not one for `cart`.
            var from: usize = 0;
            while (std.ascii.findIgnoreCase(asked[from..], want)) |found_at| {
                const at = from + found_at;
                const end = at + want.len;
                if ((at == 0 or isSpaceByte(asked[at - 1])) and (end == asked.len or isSpaceByte(asked[end]))) return .{ .start = at, .end = end };
                from = at + 1;
            }
            return null;
        }
        if (!std.ascii.eqlIgnoreCase(asked, want)) return null;
        return .{ .start = 0, .end = asked.len };
    }
    const parts = try parsePattern(arena, want);
    if (parts.len == 0) return null;
    const cand_lists = try arena.alloc(?[]const []const u8, parts.len);
    for (parts, cand_lists) |part, *slot| {
        switch (part) {
            .literal => slot.* = null,
            .placeholder => |name| {
                const field = declared.field(name) orelse return null;
                if (!field.facet and !field.isText()) return null;
                slot.* = try candidateValuesFor(arena, entry, field);
            },
        }
    }
    var bindings: std.ArrayList(PlaceholderBinding) = .empty;
    if (!is_contains) {
        const end = try matchPartsAt(arena, entry, declared, asked, parts, cand_lists, 0, 0, true, &bindings) orelse return null;
        return .{ .start = 0, .end = end, .bindings = bindings.items };
    }
    var start: usize = 0;
    while (start < asked.len) {
        bindings.clearRetainingCapacity();
        if (try matchPartsAt(arena, entry, declared, asked, parts, cand_lists, 0, start, false, &bindings)) |end| {
            return .{ .start = start, .end = end, .bindings = bindings.items };
        }
        while (start < asked.len and !isSpaceByte(asked[start])) start += 1;
        while (start < asked.len and isSpaceByte(asked[start])) start += 1;
    }
    return null;
}

fn substitutePlaceholders(arena: Allocator, template: []const u8, bindings: []const PlaceholderBinding, for_filter: bool) ![]const u8 {
    if (bindings.len == 0 or std.mem.indexOfScalar(u8, template, '{') == null) return template;
    var out_buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '{') {
            if (std.mem.indexOfScalarPos(u8, template, i + 1, '}')) |close| {
                const name = std.mem.trim(u8, template[i + 1 .. close], " \t");
                const found: ?[]const u8 = for (bindings) |b| {
                    if (eql(u8, b.name, name)) break b.value;
                } else null;
                if (found) |val| {
                    const already_quoted = i > 0 and template[i - 1] == '`';
                    const needs_ticks = for_filter and !already_quoted and (std.mem.indexOf(u8, val, "&&") != null or std.mem.indexOf(u8, val, "||") != null or std.mem.indexOfAny(u8, val, "),]`") != null);
                    if (needs_ticks) try out_buf.append(arena, '`');
                    try out_buf.appendSlice(arena, val);
                    if (needs_ticks) try out_buf.append(arena, '`');
                    i = close + 1;
                    continue;
                }
            }
        }
        try out_buf.append(arena, template[i]);
        i += 1;
    }
    return out_buf.items;
}

/// Runs one search and writes Typesense's answer to `buf`. When the search itself is at
/// fault, `trouble` says how and the error is `error.InvalidParameter`. Says whether the
/// answer is the same whenever it is asked for, until something is written.
const VectorQuery = struct {
    field: []const u8,
    values: []const f32,
    /// Null when not said: as many as a page ends at.
    k: ?usize = null,
    alpha: f32 = 0.3,
    distance_threshold: ?f32 = null,
    ef: usize = 64,
};

/// Parses Typesense's `vector_query=emb:([0.1, 0.2, ...], k:10, alpha:0.5, distance_threshold:0.8, ef:64)`.
fn parseVectorQuery(arena: Allocator, raw: []const u8) !?VectorQuery {
    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return null;
    const field = std.mem.trim(u8, raw[0..colon], " \t");
    if (field.len == 0) return null;
    const after_colon = std.mem.trim(u8, raw[colon + 1 ..], " \t");
    if (!std.mem.startsWith(u8, after_colon, "(") or !std.mem.endsWith(u8, after_colon, ")")) return null;
    const inner = std.mem.trim(u8, after_colon[1 .. after_colon.len - 1], " \t");
    const open_b = std.mem.indexOfScalar(u8, inner, '[') orelse return null;
    const close_b = std.mem.indexOfScalarPos(u8, inner, open_b + 1, ']') orelse return null;
    var vals: std.ArrayList(f32) = .empty;
    var num_it = std.mem.tokenizeAny(u8, inner[open_b + 1 .. close_b], ", \t\r\n");
    while (num_it.next()) |tok| {
        const v = std.fmt.parseFloat(f32, tok) catch return null;
        try vals.append(arena, v);
    }
    if (vals.items.len == 0) return null;
    var vq = VectorQuery{ .field = field, .values = vals.items };
    var rest = std.mem.trim(u8, inner[close_b + 1 ..], " \t,");
    var kv_it = std.mem.tokenizeScalar(u8, rest, ',');
    while (kv_it.next()) |pair| {
        const p = std.mem.trim(u8, pair, " \t");
        const c = std.mem.indexOfScalar(u8, p, ':') orelse continue;
        const k = std.mem.trim(u8, p[0..c], " \t");
        const v = std.mem.trim(u8, p[c + 1 ..], " \t");
        if (eql(u8, k, "k")) {
            vq.k = @max(1, @min(std.fmt.parseInt(usize, v, 10) catch 10, 250));
        } else if (eql(u8, k, "alpha")) {
            vq.alpha = std.math.clamp(std.fmt.parseFloat(f32, v) catch 0.3, 0.0, 1.0);
        } else if (eql(u8, k, "distance_threshold")) {
            vq.distance_threshold = std.fmt.parseFloat(f32, v) catch null;
        } else if (eql(u8, k, "ef")) {
            vq.ef = @max(16, @min(std.fmt.parseInt(usize, v, 10) catch 64, 2048));
        }
    }
    rest = rest;
    return vq;
}

/// What a search by vector finds, or one by vector and by words, as other searches have it.
fn nearest(entry: *Entry, arena: Allocator, q: []const u8, vq: VectorQuery, options: search.query.Options, page_end: usize) !search.collection.Result {
    const farthest: ?f32 = if (vq.distance_threshold) |most| most - distanceOf(entry, vq.field, 0) else null;
    var hits: std.ArrayList(search.collection.Hit) = .empty;
    const unscored = std.mem.zeroes(search.segment.Score);
    const total_docs = entry.collection.stats().documents;
    if (q.len > 0) {
        const found = try entry.collection.hybridFind(arena, q, vq.field, vq.values, .{
            .query = options,
            .ef = vq.ef,
            .max_distance = farthest,
            .candidates = @max(vq.k orelse 0, 100),
            .fusion = .{ .alpha = vq.alpha },
        });
        for (found.hits) |one| try hits.append(arena, .{
            .document = one.document,
            .score = unscored,
            .distance = if (one.vector_distance) |far| distanceOf(entry, vq.field, far) else null,
            .fused = one.score,
        });
        return .{ .hits = hits.items, .found = found.found, .found_exact = found.found_exact, .partial = found.partial, .groups = found.groups, .found_groups = found.found_groups, .facets = found.facets, .total_docs = total_docs };
    }
    const found = try entry.collection.vectorFind(arena, vq.field, vq.values, .{
        .filter = options.filter,
        .k = options.limit,
        .offset = options.offset,
        .most = vq.k orelse @max(page_end, 1),
        .ef = vq.ef,
        .max_distance = farthest,
        .only = options.only,
        .without = options.without,
        .facets = options.facets,
        .group_by_fields = options.group_by_fields,
        .group_limit = options.group_limit,
        .group_missing_values = options.group_missing_values,
        .deadline = options.deadline,
    });
    for (found.hits) |one| try hits.append(arena, .{ .document = one.document, .score = unscored, .distance = distanceOf(entry, vq.field, one.distance) });
    return .{ .hits = hits.items, .found = found.found, .found_exact = found.found_exact, .partial = found.partial, .groups = found.groups, .found_groups = found.found_groups, .facets = found.facets, .total_docs = total_docs };
}

/// `48.85, 2.34, precision: 2 km`: where a sort by distance measures from, and how closely.
const Around = struct {
    from: [2]f64,
    within: f64 = 0,
    step: f64 = 0,

    const Wrong = error{ Syntax, Unit, NotPositive };

    fn parse(inside: []const u8) Wrong!Around {
        var parts = std.mem.splitScalar(u8, inside, ',');
        var self = Around{ .from = undefined };
        for (&self.from) |*slot| {
            slot.* = std.fmt.parseFloat(f64, std.mem.trim(u8, parts.next() orelse "", " ")) catch return error.Syntax;
        }
        const last = std.mem.trim(u8, parts.next() orelse return self, " ");
        if (parts.next() != null) return error.Syntax;
        const colon = std.mem.indexOfScalar(u8, last, ':') orelse return error.Syntax;
        const what = std.mem.trim(u8, last[0..colon], " ");
        const slot = if (eql(u8, what, "exclude_radius")) &self.within else if (eql(u8, what, "precision")) &self.step else return error.Syntax;
        const given = std.mem.trim(u8, last[colon + 1 ..], " ");
        const unit: f64 = if (std.mem.endsWith(u8, given, "km")) 1000 else if (std.mem.endsWith(u8, given, "mi")) 1609.344 else return error.Unit;
        const count = std.fmt.parseFloat(f64, std.mem.trim(u8, given[0 .. given.len - 2], " ")) catch return error.Syntax;
        if (!std.math.isFinite(count) or count * unit < 1) return error.NotPositive;
        slot.* = count * unit;
        return self;
    }
};

/// The filters of `_eval(...)` and what each is worth: one filter, worth 1, or a list of them
/// as `[(brand:nike):3, (brand:puma):2]`, of which the first that a document passes counts.
fn evalCases(arena: Allocator, declared: Declared, given: []const u8, trouble: *Trouble) ![]const search.query.SortBy.Case {
    var list: std.ArrayList(search.query.SortBy.Case) = .empty;
    const whole = std.mem.trim(u8, given, " ");
    if (!std.mem.startsWith(u8, whole, "[")) {
        try list.append(arena, .{ .when = try evalFilter(arena, declared, whole, trouble), .number = 1 });
        return list.items;
    }
    if (!std.mem.endsWith(u8, whole, "]")) return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
    var rest = std.mem.trim(u8, whole[1 .. whole.len - 1], " ");
    while (rest.len > 0) {
        if (rest[0] != '(') return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
        var depth: usize = 0;
        var quoted = false;
        const close = for (rest, 0..) |byte, at| {
            if (byte == '`') quoted = !quoted;
            if (quoted) continue;
            if (byte == '(') depth += 1;
            if (byte == ')') depth -= 1;
            if (depth == 0) break at;
        } else return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
        const when = try evalFilter(arena, declared, rest[1..close], trouble);
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
        if (rest.len == 0 or rest[0] != ':') return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
        const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const number = std.fmt.parseInt(i64, std.mem.trim(u8, rest[1..end], " "), 10) catch return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
        try list.append(arena, .{ .when = when, .number = number });
        rest = std.mem.trimStart(u8, rest[@min(end + 1, rest.len)..], " ");
    }
    if (list.items.len == 0) return problem(trouble, arena, 400, "The eval expression in sort_by is empty.", .{});
    return list.items;
}

fn evalFilter(arena: Allocator, declared: Declared, given: []const u8, trouble: *Trouble) !search.filter.Expr {
    if (std.mem.trim(u8, given, " ").len == 0) return problem(trouble, arena, 400, "The eval expression in sort_by is empty.", .{});
    return search.filter.parse(arena, try translated(arena, declared, given, trouble), null) catch |err| {
        if (err == error.OutOfMemory) return err;
        return problem(trouble, arena, 400, "Error parsing eval expression in sort_by clause.", .{});
    };
}

fn fieldLookup(meta: ?*const Meta, declared: Declared, name: []const u8) ?Field {
    if (meta) |m| return m.field(name);
    return declared.field(name);
}

/// A rule of a curation set that a search is one for, and what of the query it was one for.
const Curated = struct {
    rule: Curation,
    match: CurationMatch = .{},

    const Matched = struct {
        rules: []const Curated,
        /// The query as the rules leave it.
        q: []const u8,
        /// Whether the answer holds until something is changed: what the clock decides does not.
        lasting: bool,
    };

    /// The rules of the collection's curation sets that apply, up to the first that says to
    /// stop there, as they do unless they say otherwise.
    fn of(arena: Allocator, entry: *Entry, declared: Declared, all: *const Extras, q_given: []const u8, filter_given: []const u8, tags_given: []const u8) !Matched {
        var curated: std.ArrayList(Curated) = .empty;
        var q = q_given;
        var lasting = true;
        const given_filter = std.mem.trim(u8, filter_given, " \t");
        const now = nowSeconds(entry.node);
        find: for (declared.curation_sets) |set| {
            for (all.curations.get(set) orelse continue) |rule| {
                if (rule.effective_from_ts != 0 or rule.effective_to_ts != 0) {
                    // What the clock decides is not kept for the next to ask.
                    lasting = false;
                    if (rule.effective_from_ts != 0 and now < rule.effective_from_ts) continue;
                    if (rule.effective_to_ts != 0 and now > rule.effective_to_ts) continue;
                }
                var tagged = rule.rule.tags.len > 0;
                for (rule.rule.tags) |tag| {
                    var given_tags = std.mem.tokenizeAny(u8, tags_given, ", ");
                    const has = while (given_tags.next()) |one| {
                        if (eql(u8, one, tag)) break true;
                    } else false;
                    tagged = tagged and has;
                }
                if (rule.rule.tags.len > 0 and !tagged) continue;
                const want = std.mem.trim(u8, rule.rule.query, " \t");
                const want_filter = std.mem.trim(u8, rule.rule.filter_by, " \t");
                if (want.len == 0 and want_filter.len == 0 and !tagged) continue;
                if (want_filter.len > 0 and !eql(u8, given_filter, want_filter)) continue;
                var matched = CurationMatch{};
                const asked = std.mem.trim(u8, q, " \t");
                if (want.len > 0) {
                    matched = (try matchCurationQuery(arena, entry, declared, asked, want, rule.rule.match)) orelse continue;
                }
                try curated.append(arena, .{ .rule = rule, .match = matched });
                if (rule.replace_query.len > 0) {
                    const replaced = try substitutePlaceholders(arena, rule.replace_query, matched.bindings, false);
                    q = if (eql(u8, std.mem.trim(u8, replaced, " \t"), "*")) "" else replaced;
                } else if (rule.remove_matched_tokens and want.len > 0 and matched.end > matched.start) {
                    const before = std.mem.trim(u8, asked[0..matched.start], " \t");
                    const after = std.mem.trim(u8, asked[matched.end..], " \t");
                    q = if (before.len > 0 and after.len > 0)
                        try std.mem.concat(arena, u8, &.{ before, " ", after })
                    else if (before.len > 0)
                        before
                    else
                        after;
                }
                if (rule.stop_processing) break :find;
            }
        }
        return .{ .rules = curated.items, .q = q, .lasting = lasting };
    }
};

/// The documents that have a place of their own in what is found, whatever is asked, and those
/// that are to be left out.
const Pins = struct {
    list: std.ArrayList(Pin) = .empty,
    /// What the search is to be made without: those left out, and the others, which are put in
    /// afterwards.
    hidden: std.ArrayList([]const u8) = .empty,
    /// Whether one has to pass the search's filter like any other document.
    filtered: bool = false,

    const Pin = struct { id: []const u8, position: usize };

    fn add(self: *Pins, arena: Allocator, id: []const u8, position: usize) !void {
        const dup = for (self.list.items) |prev| {
            if (eql(u8, prev.id, id)) break true;
        } else false;
        if (!dup) try self.list.append(arena, .{ .id = id, .position = position });
        try self.hidden.append(arena, id);
    }

    fn addRules(self: *Pins, arena: Allocator, curated: []const Curated) !void {
        for (curated) |hit| {
            if (hit.rule.filter_curated_hits) self.filtered = true;
            for (hit.rule.excludes) |one| try self.hidden.append(arena, one.id);
            for (hit.rule.includes) |one| try self.add(arena, one.id, one.position);
        }
    }

    /// Puts them in what was found from its first document on, and gives the ids of those that
    /// are there and pass `must_pass`.
    fn place(self: *Pins, arena: Allocator, entry: *Entry, result: *search.collection.Result, grouped: bool, must_pass: ?search.filter.Expr, filter_lists: usize, trouble: *Trouble) ![]const []const u8 {
        if (self.list.items.len == 0) return &.{};
        var list: std.ArrayList(search.collection.Hit) = .empty;
        try list.appendSlice(arena, result.hits);
        // With groups a pin is one by itself, and its place is among those.
        var groups: std.ArrayList(search.query.Group) = .empty;
        try groups.appendSlice(arena, result.groups);
        // Pins go in by place, the earliest place first.
        std.sort.insertion(Pin, self.list.items, {}, struct {
            fn before(_: void, x: Pin, y: Pin) bool {
                return x.position < y.position;
            }
        }.before);
        var placed: std.ArrayList([]const u8) = .empty;
        for (self.list.items) |pin| {
            const document = try entry.collection.get(arena, pin.id) orelse continue;
            if (must_pass != null) {
                const passing = entry.collection.find(arena, "", .{ .filter = must_pass, .filter_lists = filter_lists, .only = &.{pin.id}, .limit = 1 }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return problem(trouble, arena, 400, "{s}", .{@errorName(err)}),
                };
                if (passing.hits.len == 0) continue;
            }
            const hit = search.collection.Hit{ .document = document, .score = std.mem.zeroes(search.segment.Score) };
            if (grouped) {
                try groups.insert(arena, @min(pin.position -| 1, groups.items.len), .{ .first = list.items.len, .len = 1, .total = 1 });
                try list.append(arena, hit);
            } else try list.insert(arena, @min(pin.position -| 1, list.items.len), hit);
            try placed.append(arena, pin.id);
        }
        result.found += placed.items.len;
        result.hits = list.items;
        if (grouped) result.found_groups += placed.items.len;
        result.groups = groups.items;
        return placed.items;
    }
};

/// What the synonym and curation sets of a collection make of a search by the node's own API.
/// They are named by the collection (`synonym_sets` and `curation_sets`, set by the Typesense
/// API), and are the same ones a search by that API goes by.
pub const Rules = struct {
    /// The query as the curations leave it.
    q: []const u8,
    /// What the curations add to the filter and the order, as the node's own API writes them.
    filter: []const u8 = "",
    sort: []const u8 = "",
    same: ?*Same = null,
    variants: []const []const u8 = &.{},
    pins: Pins = .{},
    lasting: bool = true,

    /// Null when the collection names no set, or none that is asked for.
    pub fn of(call: *Call, entry: *Entry, extras: ?*const Extras, q: []const u8, filter: []const u8, synonyms: bool, curations: bool) !?Rules {
        const all = extras orelse return null;
        const meta = entry.ts.load(.acquire) orelse return null;
        const declared = meta.declared;
        const alike = synonyms and declared.synonym_sets.len > 0;
        const curate = curations and declared.curation_sets.len > 0;
        if (!alike and !curate) return null;
        const arena = call.arena;
        var self = Rules{ .q = q };
        if (curate) {
            const matched = try Curated.of(arena, entry, declared, all, q, filter, "");
            self.q = matched.q;
            self.lasting = matched.lasting;
            try self.pins.addRules(arena, matched.rules);
            var trouble = Trouble{};
            for (matched.rules) |hit| {
                if (hit.rule.filter_by.len > 0) {
                    const own = translated(arena, declared, try substitutePlaceholders(arena, hit.rule.filter_by, hit.match.bindings, true), &trouble) catch |err| return told(call, err, trouble);
                    self.filter = if (self.filter.len == 0) own else try std.fmt.allocPrint(arena, "({s}) AND ({s})", .{ own, self.filter });
                }
                if (self.sort.len == 0 and hit.rule.sort_by.len > 0) {
                    self.sort = try sortOf(arena, try substitutePlaceholders(arena, hit.rule.sort_by, hit.match.bindings, false)) orelse "";
                }
            }
        }
        if (alike) {
            const same = try arena.create(Same);
            same.* = .{ .extras = all, .sets = declared.synonym_sets, .arena = arena, .stem = entry.collection.schema.text.stem };
            self.same = same;
            if (self.q.len > 0) self.variants = try all.variantsOf(arena, declared.synonym_sets, self.q);
        }
        return self;
    }

    /// `price:desc,_text_match:desc` as `-price,relevance`. Null for an order that has no such
    /// words, as those with parentheses have none: the search then keeps its own.
    fn sortOf(arena: Allocator, text: []const u8) !?[]const u8 {
        var out_text: std.ArrayList(u8) = .empty;
        var parts = std.mem.tokenizeAny(u8, text, ", ");
        while (parts.next()) |part| {
            const colon = std.mem.lastIndexOfScalar(u8, part, ':') orelse return null;
            const name = part[0..colon];
            const descending = std.ascii.eqlIgnoreCase(part[colon + 1 ..], "desc");
            if (!descending and !std.ascii.eqlIgnoreCase(part[colon + 1 ..], "asc")) return null;
            if (name.len == 0 or std.mem.indexOfAny(u8, name, "()@") != null) return null;
            if (out_text.items.len > 0) try out_text.append(arena, ',');
            if (eql(u8, name, "_text_match")) {
                if (!descending) return null;
                try out_text.appendSlice(arena, "relevance");
                continue;
            }
            if (name[0] == '_' or name[0] == '-') return null;
            if (descending) try out_text.append(arena, '-');
            try out_text.appendSlice(arena, name);
        }
        return out_text.items;
    }

    /// Sets of a search what these rules say of it, all but the filter and the order.
    pub fn apply(self: *const Rules, options: *search.query.Options) void {
        if (self.same) |same| options.search.synonyms = .{ .context = same, .of = Same.of };
        options.alternatives = self.variants;
        options.without = self.pins.hidden.items;
        if (self.pins.list.items.len > 0) {
            // The page is cut once they are in their places.
            options.limit +|= options.offset;
            options.offset = 0;
        }
    }

    /// Puts the documents that have a place in it and cuts the page out of what was found.
    /// `must_pass` is what a scoped key fixes. Gives the ids of those that were put in.
    pub fn finish(self: *Rules, call: *Call, entry: *Entry, options: search.query.Options, offset: usize, limit: usize, must_pass: ?search.filter.Expr, result: *search.collection.Result) ![]const []const u8 {
        if (self.pins.list.items.len == 0) return &.{};
        const grouped = search.query.hasGroup(options);
        var trouble = Trouble{};
        const placed = self.pins.place(call.arena, entry, result, grouped, if (self.pins.filtered) options.filter else must_pass, options.filter_lists, &trouble) catch |err| return told(call, err, trouble);
        if (grouped) {
            const from = @min(offset, result.groups.len);
            result.groups = result.groups[from..@min(from +| limit, result.groups.len)];
            // The hits are those of the page's groups, which say where theirs are.
            var hits: std.ArrayList(search.collection.Hit) = .empty;
            const groups = try call.arena.dupe(search.query.Group, result.groups);
            for (groups) |*group| {
                const first = hits.items.len;
                try hits.appendSlice(call.arena, result.hits[group.first..][0..group.len]);
                group.first = first;
            }
            result.groups = groups;
            result.hits = hits.items;
        } else {
            const from = @min(offset, result.hits.len);
            result.hits = result.hits[from..@min(from +| limit, result.hits.len)];
        }
        return placed;
    }

    fn told(call: *Call, err: anyerror, trouble: Trouble) anyerror {
        if (trouble.message.len > 0) call.detail = std.fmt.allocPrint(call.arena, "In a curation of this collection: {s}", .{trouble.message}) catch return error.OutOfMemory;
        return err;
    }
};

fn run(call: *Call, entry: *Entry, params: *const Params, buf: *std.ArrayList(u8), trouble: *Trouble, extras: ?*const Extras) !bool {
    const arena = call.arena;
    const node = call.node;
    const started = http.io.monotonicNs();
    const meta_ptr = entry.ts.load(.acquire);
    const declared = if (meta_ptr) |m| m.declared else try declaredOf(arena, entry);
    const sp = SearchParams.from(params);
    const q_given = sp.q orelse "*";
    if (q_given.len > 4096) return problem(trouble, arena, 400, "Parameter `q` exceeds maximum length of 4096 bytes.", .{});
    var q: []const u8 = if (eql(u8, q_given, "*")) "" else q_given;
    var options = search.query.Options{};

    var curated: []const Curated = &.{};
    var lasting = true;
    if (extras) |all| if (SearchParams.flagVal(sp.enable_overrides, true)) {
        const matched = try Curated.of(arena, entry, declared, all, q, sp.filter_by orelse "", sp.curation_tags orelse sp.override_tags orelse "");
        curated = matched.rules;
        q = matched.q;
        lasting = matched.lasting;
    };
    if (sp.stopwords) |set_name| if (extras) |all| if (all.stops.get(set_name)) |stops| {
        var kept: std.ArrayList(u8) = .empty;
        var pieces = std.mem.tokenizeAny(u8, q, " \t");
        while (pieces.next()) |piece| {
            const words = try Extras.wordsOf(arena, piece);
            const left_out = words.len > 0 and for (words) |word| {
                if (!stops.contains(word)) break false;
            } else true;
            if (left_out) continue;
            if (kept.items.len > 0) try kept.append(arena, ' ');
            try kept.appendSlice(arena, piece);
        }
        // A query of nothing but such words is asked as it is.
        if (kept.items.len > 0) q = kept.items;
    };
    var same: Same = undefined;
    var with_synonyms = false;
    if (extras) |all| if ((declared.synonym_sets.len > 0 or sp.synonym_sets != null) and SearchParams.flagVal(sp.enable_synonyms, true)) {
        with_synonyms = true;
        // Those of the collection, and those the search names.
        var sets: std.ArrayList([]const u8) = .empty;
        try sets.appendSlice(arena, declared.synonym_sets);
        var named = std.mem.tokenizeAny(u8, sp.synonym_sets orelse "", ", ");
        while (named.next()) |one| {
            for (declared.synonym_sets) |have| {
                if (eql(u8, have, one)) break;
            } else try sets.append(arena, one);
        }
        same = .{ .extras = all, .sets = sets.items, .arena = arena, .stem = entry.collection.schema.text.stem };
        options.search.synonyms = .{ .context = &same, .of = Same.of };
    };

    // Which fields, most important first: with weights, the heaviest first.
    var fields: std.ArrayList([]const u8) = .empty;
    var infix_modes: std.ArrayList(search.segment.Infix) = .empty;
    var any_infix = false;
    // Which place each field had in `query_by`, where the other lists have theirs.
    var given_at: std.ArrayList(usize) = .empty;
    if (sp.query_by) |list| {
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |name| {
            const field = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema.", .{name});
            if (!field.isText()) return problem(trouble, arena, 400, "Field `{s}` should be a string or a string array.", .{name});
            try fields.append(arena, name);
            try infix_modes.append(arena, .off);
            try given_at.append(arena, given_at.items.len);
        }
        if (sp.infix) |infix_list| if (infix_list.len > 0) {
            var modes: std.ArrayList(search.segment.Infix) = .empty;
            var iparts = std.mem.tokenizeAny(u8, infix_list, ", ");
            while (iparts.next()) |raw_mode| {
                const mode: search.segment.Infix = if (std.ascii.eqlIgnoreCase(raw_mode, "off"))
                    .off
                else if (std.ascii.eqlIgnoreCase(raw_mode, "always"))
                    .always
                else if (std.ascii.eqlIgnoreCase(raw_mode, "fallback"))
                    .fallback
                else
                    return problem(trouble, arena, 400, "Parameter `infix` must be one of `off`, `always`, or `fallback`.", .{});
                try modes.append(arena, mode);
            }
            if (modes.items.len > 1 and modes.items.len != fields.items.len) {
                return problem(trouble, arena, 400, "Number of values in `infix` does not match number of `query_by` fields.", .{});
            }
            if (modes.items.len > 0) {
                for (fields.items, infix_modes.items, 0..) |fname, *slot, idx| {
                    const asked_mode = if (modes.items.len == 1) modes.items[0] else modes.items[idx];
                    if (asked_mode != .off) {
                        const field = fieldLookup(meta_ptr, declared, fname).?;
                        if (!field.infix) {
                            return problem(trouble, arena, 400, "Could not find `{s}` in the infix index. Make sure to enable infix search on this field.", .{fname});
                        }
                        slot.* = asked_mode;
                        any_infix = true;
                    }
                }
            }
        };
        if (sp.query_by_weights) |weights_text| {
            var weights: std.ArrayList(i64) = .empty;
            var weight_parts = std.mem.tokenizeAny(u8, weights_text, ", ");
            while (weight_parts.next()) |one| try weights.append(arena, std.fmt.parseInt(i64, one, 10) catch 0);
            if (weights.items.len != fields.items.len) return problem(trouble, arena, 400, "Number of weights in `query_by_weights` does not match number of `query_by` fields.", .{});
            // A stable sort, heaviest first, plus numeric `field_weights` for BM25F scoring.
            for (1..fields.items.len) |i| {
                var j = i;
                while (j > 0 and weights.items[j - 1] < weights.items[j]) : (j -= 1) {
                    std.mem.swap(i64, &weights.items[j - 1], &weights.items[j]);
                    std.mem.swap([]const u8, &fields.items[j - 1], &fields.items[j]);
                    std.mem.swap(search.segment.Infix, &infix_modes.items[j - 1], &infix_modes.items[j]);
                    std.mem.swap(usize, &given_at.items[j - 1], &given_at.items[j]);
                }
            }
            const fweights = try arena.alloc(f32, weights.items.len);
            for (weights.items, fweights) |w, *slot| {
                slot.* = @floatFromInt(@max(w, 1));
            }
            options.search.field_weights = fweights;
        }
    }
    if (q.len > 0 and fields.items.len == 0) return problem(trouble, arena, 400, "No search fields specified for the query.", .{});
    options.search.fields = fields.items;
    if (any_infix) options.search.infix_modes = infix_modes.items;

    // The page.
    const limit = if (sp.limit != null)
        SearchParams.numVal(sp.limit, 10) catch return problem(trouble, arena, 400, "Parameter `limit` must be an unsigned integer.", .{})
    else
        SearchParams.numVal(sp.per_page, 10) catch return problem(trouble, arena, 400, "Parameter `per_page` must be an unsigned integer.", .{});
    if (limit > 250) return problem(trouble, arena, 422, "Only upto 250 hits can be fetched per page.", .{});
    const page = SearchParams.numVal(sp.page, 0) catch return problem(trouble, arena, 400, "Parameter `page` must be an unsigned integer.", .{});
    var offset: usize = if (page > 0) (page - 1) *| limit else 0;
    if (sp.offset != null and page == 0) offset = SearchParams.numVal(sp.offset, 0) catch return problem(trouble, arena, 400, "Parameter `offset` must be an unsigned integer.", .{});
    if (offset > node.options.max_offset) return problem(trouble, arena, 422, "Only upto {d} hits can be fetched.", .{node.options.max_offset});
    options.limit = limit;
    options.offset = offset;
    options.count = SearchParams.flagVal(sp.count, true);

    // Typos, prefixes and words left out.
    if (sp.min_len_1typo != null) options.search.min_len_one_typo = @intCast(@min(SearchParams.numVal(sp.min_len_1typo, 0) catch return problem(trouble, arena, 400, "Parameter `min_len_1typo` must be an unsigned integer.", .{}), 255));
    if (sp.min_len_2typo != null) options.search.min_len_two_typos = @intCast(@min(SearchParams.numVal(sp.min_len_2typo, 0) catch return problem(trouble, arena, 400, "Parameter `min_len_2typo` must be an unsigned integer.", .{}), 255));
    if (sp.num_typos) |list| {
        var each: std.ArrayList(u8) = .empty;
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |one| try each.append(arena, @min(std.fmt.parseInt(u8, one, 10) catch return problem(trouble, arena, 400, "Parameter `num_typos` must be an unsigned integer.", .{}), 2));
        if (each.items.len > 0) options.search.typos = std.mem.max(u8, each.items);
        if (each.items.len > 1 and fields.items.len > 0) {
            if (each.items.len != fields.items.len) return problem(trouble, arena, 400, "Number of values in `num_typos` does not match number of `query_by` fields.", .{});
            const by_field = try arena.alloc(u8, fields.items.len);
            for (by_field, given_at.items) |*slot, at| slot.* = each.items[at];
            options.search.field_typos = by_field;
        }
    }
    if (sp.prefix) |list| {
        var each: std.ArrayList(bool) = .empty;
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |one| try each.append(arena, eql(u8, one, "true"));
        options.search.prefix = std.mem.indexOfScalar(bool, each.items, true) != null;
        if (each.items.len > 1 and fields.items.len > 0) {
            if (each.items.len != fields.items.len) return problem(trouble, arena, 400, "Number of prefix values in `prefix` does not match number of `query_by` fields.", .{});
            const by_field = try arena.alloc(bool, fields.items.len);
            for (by_field, given_at.items) |*slot, at| slot.* = each.items[at];
            options.search.field_prefix = by_field;
        }
    }
    if (sp.split_join_tokens) |given| options.search.split_join = !eql(u8, given, "off") and !eql(u8, given, "false");
    if (sp.drop_tokens_threshold) |given| {
        options.search.drop_words = (std.fmt.parseInt(usize, given, 10) catch 1) > 0;
    }
    if (sp.typo_tokens_threshold) |given| {
        options.search.typos_below = @max(std.fmt.parseInt(usize, given, 10) catch 1, 1);
    }

    // The filter, with a curation's and a scoped key's own before it.
    var filter_text: []const u8 = "";
    if (sp.filter_by) |asked| if (asked.len > 0) {
        filter_text = try translated(arena, declared, asked, trouble);
    };
    for (curated) |hit| if (hit.rule.filter_by.len > 0) {
        const eff_filter = try translated(arena, declared, try substitutePlaceholders(arena, hit.rule.filter_by, hit.match.bindings, true), trouble);
        filter_text = if (filter_text.len == 0) eff_filter else try std.fmt.allocPrint(arena, "({s}) AND ({s})", .{ eff_filter, filter_text });
    };
    // What a scoped key fixes, which nothing in the search or a curation widens: a document
    // it leaves out is not shown for being pinned either.
    var fixed_filter: ?search.filter.Expr = null;
    if (try scopeFilter(call)) |fixed| {
        const own = try translated(arena, declared, fixed, trouble);
        filter_text = if (filter_text.len == 0) own else try std.fmt.allocPrint(arena, "({s}) AND ({s})", .{ own, filter_text });
        fixed_filter = search.filter.parse(arena, own, null) catch |err| {
            if (err == error.OutOfMemory) return err;
            return problem(trouble, arena, 400, "Could not parse the filter query.", .{});
        };
    }
    if (filter_text.len > 0) {
        options.filter = search.filter.parse(arena, filter_text, null) catch |err| {
            if (err == error.OutOfMemory) return err;
            return problem(trouble, arena, 400, "Could not parse the filter query.", .{});
        };
    }

    // The order.
    var sorts: std.ArrayList(search.query.SortBy) = .empty;
    // How many sorts were asked for: some take two.
    var sorts_given: usize = 0;
    // `_text_match(buckets: 10)`: into how many parts what is found is put, or how many are in
    // each part.
    var buckets: ?union(enum) { count: usize, size: usize } = null;
    var from_point: ?struct { name: []const u8, point: [2]f64 } = null;
    const sort_given = given: {
        const asked = sp.sort_by orelse "";
        if (asked.len > 0) break :given asked;
        for (curated) |hit| {
            if (hit.rule.sort_by.len > 0) break :given try substitutePlaceholders(arena, hit.rule.sort_by, hit.match.bindings, false);
        }
        break :given "";
    };
    if (sort_given.len > 0) {
        const list = sort_given;
        var depth: usize = 0;
        var start: usize = 0;
        for (list, 0..) |byte, i| {
            if (byte == '(') depth += 1;
            if (byte == ')') depth -|= 1;
            const last = i + 1 == list.len;
            if ((byte != ',' or depth != 0) and !last) continue;
            const part = std.mem.trim(u8, list[start..if (byte == ',' and depth == 0) i else i + 1], " ");
            start = i + 1;
            if (part.len == 0) continue;
            const colon = std.mem.lastIndexOfScalar(u8, part, ':') orelse return problem(trouble, arena, 400, "Parameter `sort_by` is malformed.", .{});
            const direction = part[colon + 1 ..];
            const descending = std.ascii.eqlIgnoreCase(direction, "desc");
            if (!descending and !std.ascii.eqlIgnoreCase(direction, "asc")) return problem(trouble, arena, 400, "Order for field` {s}` should be either ASC or DESC.", .{part[0..colon]});
            var name = part[0..colon];
            sorts_given += 1;
            if (eql(u8, name, "_text_match")) {
                try sorts.append(arena, .relevance);
                continue;
            }
            if (std.mem.startsWith(u8, name, "_text_match(")) {
                const inner = std.mem.trim(u8, name["_text_match(".len..], " )");
                const at = std.mem.indexOfScalar(u8, inner, ':') orelse return problem(trouble, arena, 400, "Invalid sorting parameter passed for _text_match.", .{});
                const number = std.fmt.parseInt(usize, std.mem.trim(u8, inner[at + 1 ..], " "), 10) catch return problem(trouble, arena, 400, "Invalid value passed for _text_match `{s}` configuration.", .{std.mem.trim(u8, inner[0..at], " ")});
                const what = std.mem.trim(u8, inner[0..at], " ");
                if (sorts.items.len == 0 and number > 0) {
                    if (eql(u8, what, "buckets")) {
                        buckets = .{ .count = number };
                    } else if (eql(u8, what, "bucket_size")) {
                        buckets = .{ .size = number };
                    } else return problem(trouble, arena, 400, "Invalid sorting parameter passed for _text_match.", .{});
                }
                try sorts.append(arena, .relevance);
                continue;
            }
            if (eql(u8, name, "_rand") or (std.mem.startsWith(u8, name, "_rand(") and std.mem.endsWith(u8, name, ")"))) {
                const seed = std.mem.trim(u8, name["_rand".len..], "() ");
                if (seed.len == 0) call.never_same = true;
                try sorts.append(arena, .{ .random = .{
                    .descending = descending,
                    .seed = if (seed.len == 0) http.io.monotonicNs() else std.fmt.parseInt(u32, seed, 10) catch return problem(trouble, arena, 400, "Only positive integer seed value is allowed.", .{}),
                } });
                continue;
            }
            // The order a search by vector has anyway.
            if (sp.vector_query != null and (eql(u8, name, "_vector_distance") or std.mem.startsWith(u8, name, "_vector_distance(") or eql(u8, name, "_vector_query"))) {
                if (descending) return problem(trouble, arena, 400, "Sorting by `_vector_distance` can only be ascending.", .{});
                continue;
            }
            if (std.mem.startsWith(u8, name, "_eval(") and std.mem.endsWith(u8, name, ")")) {
                try sorts.append(arena, .{ .cases = .{ .list = try evalCases(arena, declared, name["_eval(".len .. name.len - 1], trouble), .descending = descending } });
                continue;
            }
            if (std.mem.indexOfScalar(u8, name, '(')) |open| if (std.mem.indexOf(u8, name[open..], "missing_values")) |_| {
                const inner = std.mem.trim(u8, name[open + 1 ..], " )");
                const at = std.mem.indexOfScalar(u8, inner, ':') orelse return problem(trouble, arena, 400, "Parameter `sort_by` is malformed.", .{});
                const where = std.mem.trim(u8, inner[at + 1 ..], " ");
                name = std.mem.trim(u8, name[0..open], " ");
                if (!eql(u8, where, "first") and !eql(u8, where, "last") and !eql(u8, where, "normal")) return problem(trouble, arena, 400, "Invalid value for sort_by parameter `missing_values`.", .{});
                // Last is where they are.
                if (eql(u8, where, "first") and if (fieldLookup(meta_ptr, declared, name)) |field| field.kind() != null and field.kind() != .geo else false) {
                    try sorts.append(arena, try .missingFirst(arena, name));
                }
            };
            if (std.mem.indexOfScalar(u8, name, '(')) |open| {
                const close = std.mem.indexOfScalar(u8, name, ')') orelse return problem(trouble, arena, 400, "Parameter `sort_by` is malformed.", .{});
                const around = Around.parse(name[open + 1 .. close]) catch |err| return switch (err) {
                    error.Syntax => problem(trouble, arena, 400, "Bad syntax for geopoint sorting field `{s}`", .{name[0..open]}),
                    error.Unit => problem(trouble, arena, 400, "Sort field's parameter unit must be either `km` or `mi`.", .{}),
                    error.NotPositive => problem(trouble, arena, 400, "Sort field's parameter must be a positive number.", .{}),
                };
                name = name[0..open];
                const field = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema for sorting.", .{name});
                if (field.kind() != .geo) return problem(trouble, arena, 400, "Field `{s}` is not a geopoint.", .{name});
                try sorts.append(arena, .{ .distance = .{ .column = name, .from = around.from, .descending = descending, .within = around.within, .step = around.step } });
                if (from_point == null) from_point = .{ .name = name, .point = around.from };
                continue;
            }
            const field = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema for sorting.", .{name});
            const kind = field.kind() orelse return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema for sorting.", .{name});
            if (kind == .keyword and field.sort != true) return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema for sorting.", .{name});
            if (kind == .geo) return problem(trouble, arena, 400, "Bad syntax for geopoint sorting field `{s}`", .{name});
            try sorts.append(arena, .{ .column = .{ .name = name, .descending = descending } });
        }
        if (sorts_given > 3) return problem(trouble, arena, 422, "Only upto 3 sort_by fields can be specified.", .{});
    }
    if (sorts.items.len == 0 and declared.default_sorting_field.len > 0) {
        if (q.len > 0) try sorts.append(arena, .relevance);
        try sorts.append(arena, .{ .column = .{ .name = declared.default_sorting_field, .descending = true } });
    }
    options.sort = sorts.items;
    options.newest_first = sorts.items.len == 0;

    // Facets and groups.
    var facets: std.ArrayList(search.query.FacetRequest) = .empty;
    const most_values = @min(SearchParams.numVal(sp.max_facet_values, 10) catch 10, 10_000);
    // `facet_query=field:text` keeps the values of one facet that have words starting so.
    var among: ?struct { field: []const u8, words: []const []const u8 } = null;
    if (sp.facet_query) |given| if (std.mem.indexOfScalar(u8, given, ':')) |colon| {
        const words = try Extras.wordsOf(arena, given[colon + 1 ..]);
        if (words.len > 0) among = .{ .field = std.mem.trim(u8, given[0..colon], " "), .words = words };
    };
    // `field(label:[from, to], ...)` counts a number by ranges, each from its first bound up
    // to and not including its second.
    const Range = struct { label: []const u8, low: []const u8, high: []const u8 };
    const Ranged = struct { field: []const u8, ranges: []const Range, stats_at: usize };
    var ranged: std.ArrayList(Ranged) = .empty;
    // The facets in the order asked for: one counted by ranges, or one of `facets`.
    const Asked = struct { ranged: ?usize, plain: usize };
    var asked_facets: std.ArrayList(Asked) = .empty;
    if (sp.facet_by) |list| {
        var depth: usize = 0;
        var start: usize = 0;
        var at: usize = 0;
        while (at <= list.len) : (at += 1) {
            if (at < list.len) {
                const byte = list[at];
                if (byte == '(' or byte == '[') depth += 1;
                if (byte == ')' or byte == ']') depth -|= 1;
                if (byte != ',' or depth != 0) continue;
            }
            const part = std.mem.trim(u8, list[start..at], " ");
            start = at + 1;
            if (part.len == 0) continue;
            var name = part;
            if (std.mem.indexOfScalar(u8, part, '(')) |open| {
                name = std.mem.trim(u8, part[0..open], " ");
                const numeric = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a facet field named `{s}` in the schema.", .{name});
                if (!numeric.facet or !numeric.index) return problem(trouble, arena, 404, "Could not find a facet field named `{s}` in the schema.", .{name});
                if (!numeric.isNumber() or !std.mem.endsWith(u8, part, ")")) return problem(trouble, arena, 400, "Range facet is restricted to only integer and float fields.", .{});
                var ranges: std.ArrayList(Range) = .empty;
                var rest = part[open + 1 .. part.len - 1];
                while (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
                    const label = std.mem.trim(u8, rest[0..colon], " ,");
                    const from = std.mem.indexOfScalarPos(u8, rest, colon, '[') orelse return problem(trouble, arena, 400, "Error splitting the facet range values.", .{});
                    const to = std.mem.indexOfScalarPos(u8, rest, from, ']') orelse return problem(trouble, arena, 400, "Error splitting the facet range values.", .{});
                    const comma = std.mem.indexOfScalarPos(u8, rest[0..to], from, ',') orelse return problem(trouble, arena, 400, "Error splitting the facet range values.", .{});
                    const low = std.mem.trim(u8, rest[from + 1 .. comma], " ");
                    const high = std.mem.trim(u8, rest[comma + 1 .. to], " ");
                    for ([_][]const u8{ low, high }) |bound| {
                        if (bound.len > 0) _ = std.fmt.parseFloat(f64, bound) catch return problem(trouble, arena, 400, "Facet range value is not valid.", .{});
                    }
                    if (ranges.items.len >= 64) return problem(trouble, arena, 400, "Too many facet range buckets (max 64).", .{});
                    try ranges.append(arena, .{ .label = label, .low = low, .high = high });
                    rest = rest[to + 1 ..];
                }
                if (ranges.items.len == 0) return problem(trouble, arena, 400, "Error splitting the facet range values.", .{});
                // The field's numbers over everything found come from the field as a facet.
                try facets.append(arena, .{ .column = name, .limit = if (sp.vector_query != null) std.math.maxInt(usize) else 1 });
                try asked_facets.append(arena, .{ .ranged = ranged.items.len, .plain = facets.items.len - 1 });
                try ranged.append(arena, .{ .field = name, .ranges = ranges.items, .stats_at = facets.items.len - 1 });
                continue;
            }
            const field = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a facet field named `{s}` in the schema.", .{name});
            if (!field.facet or field.kind() == null or field.kind() == .geo) return problem(trouble, arena, 404, "Could not find a facet field named `{s}` in the schema.", .{name});
            const searched = if (among) |it| eql(u8, it.field, name) else false;
            try asked_facets.append(arena, .{ .ranged = null, .plain = facets.items.len });
            try facets.append(arena, .{ .column = name, .limit = if (searched) most_facet_values_searched else most_values });
        }
    }
    if (among) |it| {
        const listed = for (facets.items) |facet| {
            if (eql(u8, facet.column, it.field)) break true;
        } else false;
        if (!listed) return problem(trouble, arena, 400, "Facet query refers to a facet field `{s}` that is not part of `facet_by` parameter.", .{it.field});
    }
    options.facets = facets.items;
    var group_fields: std.ArrayList([]const u8) = .empty;
    if (sp.group_by) |list| if (list.len > 0) {
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |name| {
            const field = fieldLookup(meta_ptr, declared, name) orelse return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema.", .{name});
            if (!field.facet or field.kind() == null or field.kind() == .geo) return problem(trouble, arena, 400, "Group by field `{s}` should be a facet field.", .{name});
            try group_fields.append(arena, name);
        }
        if (group_fields.items.len > 0) {
            options.group_by_fields = group_fields.items;
            options.group_limit = @max(SearchParams.numVal(sp.group_limit, 3) catch 3, 1);
            options.group_missing_values = SearchParams.flagVal(sp.group_missing_values, true);
        }
    };

    const timeout = @min(SearchParams.numVal(sp.search_cutoff_ms, node.options.search_timeout_ms) catch node.options.search_timeout_ms, node.options.max_search_timeout_ms);
    var throttled = server.Call.ThrottledDeadline{ .deadline = .{ .at_ns = started +| timeout *| std.time.ns_per_ms } };
    options.deadline = .{ .context = &throttled, .expired = server.Call.ThrottledDeadline.expired };

    // Documents a curation or query param (`pinned_hits` / `hidden_hits`) puts in a place or leaves out.
    var pins = Pins{};
    if (sp.hidden_hits) |h_csv| {
        var h_it = std.mem.tokenizeAny(u8, h_csv, ", ");
        while (h_it.next()) |hid| try pins.hidden.append(arena, hid);
    }
    if (sp.pinned_hits) |p_csv| {
        var p_it = std.mem.tokenizeAny(u8, p_csv, ", ");
        while (p_it.next()) |entry_str| {
            const colon = std.mem.lastIndexOfScalar(u8, entry_str, ':') orelse continue;
            const pid = entry_str[0..colon];
            const pos = std.fmt.parseInt(usize, entry_str[colon + 1 ..], 10) catch continue;
            if (pid.len > 0 and pos > 0) try pins.add(arena, pid, pos);
        }
    }
    try pins.addRules(arena, curated);
    // The query again with words that mean the same, where those are more than one word.
    // Passed straight to the engine so counts, facets, sorting, and `group_by` are exact
    // over the deduplicated union of every wording.
    const variants: []const []const u8 = if (with_synonyms and q.len > 0) try extras.?.variantsOf(arena, same.sets, q) else &.{};
    options.alternatives = variants;
    // What is put in a place or left out is not there for the search, which then counts
    // without it. With pins, the page is cut here after placing pinned documents.
    options.without = pins.hidden.items;
    const from_start = pins.list.items.len > 0;
    if (from_start) {
        options.offset = 0;
        options.limit = offset + limit;
    }
    const vector_query: ?VectorQuery = if (sp.vector_query) |raw| (if (raw.len == 0) null else (try parseVectorQuery(arena, raw)) orelse return problem(trouble, arena, 400, "Parameter `vector_query` is malformed.", .{})) else null;
    // In parts by how well they match, and in each part by the rest of the order: that takes
    // the best of them all, not those of a page.
    const most_bucketed = 250;
    const bucketed = buckets != null and vector_query == null and q.len > 0 and sorts.items.len > 1 and group_fields.items.len == 0;
    if (bucketed) {
        options.sort = sorts.items[0..1];
        options.newest_first = true;
        options.offset = 0;
        options.limit = @max(offset + limit, most_bucketed);
    }
    var result = (if (vector_query) |vq|
        nearest(entry, arena, q, vq, options, offset + limit)
    else
        entry.collection.find(arena, q, options)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.DimensionMismatch => return problem(trouble, arena, 400, "Field `{s}` must have {d} dimensions.", .{ vector_query.?.field, if (fieldLookup(meta_ptr, declared, vector_query.?.field)) |field| field.num_dim else 0 }),
        error.UnknownColumn => return problem(trouble, arena, 404, "Could not find a field named `{s}` in the schema.", .{if (vector_query) |vq| vq.field else "?"}),
        else => return problem(trouble, arena, 400, "{s}", .{@errorName(err)}),
    };
    if (bucketed) {
        const best = try arena.dupe(search.collection.Hit, result.hits);
        const first = best[0..@min(best.len, most_bucketed)];
        const size = switch (buckets.?) {
            .count => |count| @max(1, std.math.divCeil(usize, first.len, count) catch unreachable),
            .size => |size| size,
        };
        const ids = try arena.alloc([]const u8, first.len);
        for (ids, first) |*id, hit| id.* = try idOf(arena, hit.document) orelse "";
        const rest = entry.collection.find(arena, "", .{ .only = ids, .sort = sorts.items[1..], .limit = first.len, .newest_first = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return problem(trouble, arena, 400, "{s}", .{@errorName(err)}),
        };
        var place: std.StringHashMapUnmanaged(usize) = .empty;
        for (rest.hits, 0..) |hit, at| try place.put(arena, try idOf(arena, hit.document) orelse "", at);
        const Placed = struct { hit: search.collection.Hit, part: usize, at: usize };
        const parts = try arena.alloc(Placed, first.len);
        for (parts, first, ids, 0..) |*slot, hit, id, at| slot.* = .{ .hit = hit, .part = at / size, .at = place.get(id) orelse at };
        std.sort.pdq(Placed, parts, {}, struct {
            fn before(_: void, x: Placed, y: Placed) bool {
                return if (x.part != y.part) x.part < y.part else x.at < y.at;
            }
        }.before);
        for (first, parts) |*slot, one| slot.* = one.hit;
        result.hits = best;
    }
    if (result.partial) server.add(&node.metrics.partial, 1);
    var pinned_ids: []const []const u8 = &.{};
    if (from_start) {
        // With `filter_curated_hits` a pin has to pass the filter like any other. It always has
        // to pass a scoped key's.
        const must_pass = if (SearchParams.flagVal(sp.filter_curated_hits, pins.filtered)) options.filter else fixed_filter;
        pinned_ids = try pins.place(arena, entry, &result, group_fields.items.len > 0, must_pass, options.filter_lists, trouble);
    }
    if (from_start and group_fields.items.len > 0) {
        const from = @min(offset, result.groups.len);
        result.groups = result.groups[from..@min(from +| limit, result.groups.len)];
    } else if (from_start or bucketed) {
        const from = @min(offset, result.hits.len);
        result.hits = result.hits[from..@min(from +| limit, result.hits.len)];
    }

    // How the words asked for are shown in what was found.
    const highlight_v1 = SearchParams.flagVal(sp.enable_highlight_v1, true);
    var marks: ?Marks = null;
    if (q.len > 0 and SearchParams.flagVal(sp.enable_highlight, true)) {
        const config = entry.collection.schema.text;
        var any_typos = false;
        for (result.hits) |h| {
            if (h.score.typos > 0) {
                any_typos = true;
                break;
            }
        }
        const asked = try Marks.wordsOf(arena, q, config, options.search, any_typos, if (with_synonyms) &same else null, variants);
        var shown: std.ArrayList([]const u8) = .empty;
        if (sp.highlight_fields) |list| {
            var parts = std.mem.tokenizeAny(u8, list, ", ");
            while (parts.next()) |name| try shown.append(arena, name);
        } else try shown.appendSlice(arena, fields.items);
        var full: std.ArrayList([]const u8) = .empty;
        if (sp.highlight_full_fields) |list| {
            var parts = std.mem.tokenizeAny(u8, list, ", ");
            while (parts.next()) |name| try full.append(arena, name);
        }
        marks = .{
            .words = asked,
            .fields = shown.items,
            .full = full.items,
            .open = sp.highlight_start_tag orelse "<mark>",
            .close = sp.highlight_end_tag orelse "</mark>",
            .affix = SearchParams.numVal(sp.highlight_affix_num_tokens, 4) catch 4,
            .threshold = SearchParams.numVal(sp.snippet_threshold, 30) catch 30,
            .config = config,
            .same = if (with_synonyms) &same else null,
            .infix = any_infix,
            .v1 = highlight_v1,
        };
    }
    const marks_ptr: ?*const Marks = if (marks) |*it| it else null;
    var marks_scratch = Marks.Scratch{};
    const query_token_count: usize = if (marks) |m| m.words.len else blk: {
        if (q.len == 0) break :blk 0;
        var count_toks: usize = 0;
        var tok_it = search.analysis.Tokenizer.init(q, entry.collection.schema.text);
        var tbuf: [search.analysis.max_token_len]u8 = undefined;
        while (tok_it.next(&tbuf)) |_| count_toks += 1;
        break :blk count_toks;
    };

    const shape = try Shape.with(arena, declared, sp.include_fields, sp.exclude_fields);
    const Writer = struct {
        fn hit(a: Allocator, to: *std.ArrayList(u8), one: search.collection.Hit, as: Shape, point: anytype, pinned: []const []const u8, shown: ?*const Marks, scratch: *Marks.Scratch, v1: bool, q_toks: usize) !void {
            try to.appendSlice(a, "{");
            if (pinned.len > 0) {
                const id = try idOf(a, one.document) orelse "";
                for (pinned) |pin| {
                    if (eql(u8, pin, id)) {
                        try to.appendSlice(a, "\"curated\":true,");
                        break;
                    }
                }
            }
            try to.appendSlice(a, "\"document\":");
            try to.appendSlice(a, try as.of(a, one.document));
            // Zero-DOM fast path for plain string highlight fields and geo distance.
            const need_doc = point != null or shown != null;
            var used_fast = false;
            if (need_doc) {
                const want_fields: []const []const u8 = if (shown) |it| it.fields else &.{};
                if (want_fields.len <= 16) {
                    var plain_vals: [16]?[]const u8 = @splat(null);
                    var fast_geo: ?[2]f64 = null;
                    const geo_name: ?[]const u8 = if (point) |from| from.name else null;
                    if (Marks.scanPlainDoc(one.document, want_fields, plain_vals[0..want_fields.len], geo_name, &fast_geo)) {
                        used_fast = true;
                        if (point) |from| {
                            if (fast_geo) |pt| {
                                try to.appendSlice(a, ",\"geo_distance_meters\":{");
                                try server.appendJsonString(a, to, from.name);
                                try to.print(a, ":{d}}}", .{std.math.lossyCast(i64, @round(distance(from.point, pt)))});
                            }
                        }
                        if (shown) |it| {
                            try it.ofPlain(a, to, plain_vals[0..want_fields.len], scratch);
                        } else {
                            try to.appendSlice(a, if (v1) ",\"highlight\":{},\"highlights\":[]" else ",\"highlight\":{}");
                        }
                    }
                }
            } else {
                used_fast = true;
                try to.appendSlice(a, if (v1) ",\"highlight\":{},\"highlights\":[]" else ",\"highlight\":{}");
            }
            if (!used_fast) {
                const parsed_doc: ?Value = std.json.parseFromSliceLeaky(Value, a, one.document, .{}) catch null;
                if (point) |from| {
                    // How far the document's own point is, which is read from the document.
                    if (parsed_doc) |doc| if (doc == .object) if (doc.object.get(from.name)) |at| {
                        if (at == .array and at.array.items.len == 2) {
                            const lat: ?f64 = switch (at.array.items[0]) {
                                .float => |n| n,
                                .integer => |n| @floatFromInt(n),
                                else => null,
                            };
                            const lng: ?f64 = switch (at.array.items[1]) {
                                .float => |n| n,
                                .integer => |n| @floatFromInt(n),
                                else => null,
                            };
                            if (lat != null and lng != null) {
                                try to.appendSlice(a, ",\"geo_distance_meters\":{");
                                try server.appendJsonString(a, to, from.name);
                                try to.print(a, ":{d}}}", .{std.math.lossyCast(i64, @round(distance(from.point, .{ lat.?, lng.? })))});
                            }
                        }
                    };
                }
                written: {
                    if (shown) |it| {
                        if (parsed_doc) |doc| if (doc == .object) {
                            try it.of(a, to, doc.object);
                            break :written;
                        };
                    }
                    try to.appendSlice(a, if (v1) ",\"highlight\":{},\"highlights\":[]" else ",\"highlight\":{}");
                }
            }
            if (one.fused) |score| try to.print(a, ",\"hybrid_search_info\":{{\"rank_fusion_score\":{d:.6}}}", .{score});
            if (one.distance) |far| try to.print(a, ",\"vector_distance\":{d:.6}", .{far});
            if (one.fused != null or one.distance != null) return to.append(a, '}');
            const match = textMatch(one.score);
            const tokens_matched: usize = if (q_toks > 0) q_toks -| one.score.missing else 0;
            const fields_matched: usize = if (q_toks > 0 and tokens_matched > 0) 1 else 0;
            try to.appendSlice(a, ",\"text_match\":");
            try server.appendU64(a, to, match);
            try to.appendSlice(a, ",\"text_match_info\":{\"best_field_score\":\"");
            try server.appendU64(a, to, match);
            try to.appendSlice(a, "\",\"best_field_weight\":15,\"fields_matched\":");
            try server.appendU64(a, to, fields_matched);
            try to.appendSlice(a, ",\"num_tokens_dropped\":");
            try server.appendU64(a, to, one.score.missing);
            try to.appendSlice(a, ",\"score\":\"");
            try server.appendU64(a, to, match);
            try to.appendSlice(a, "\",\"tokens_matched\":");
            try server.appendU64(a, to, tokens_matched);
            try to.appendSlice(a, ",\"typo_prefix_score\":");
            try server.appendU64(a, to, one.score.typos);
            try to.appendSlice(a, "}}");
        }
    };

    // Each range is counted by asking again with the range as one more filter.
    const range_parts = try arena.alloc([]const u8, ranged.items.len);
    for (ranged.items, range_parts) |one, *range_part| {
        var range_counts: std.ArrayList(u8) = .empty;
        const Counted = struct { label: []const u8, count: usize };
        var counted: std.ArrayList(Counted) = .empty;
        if (vector_query != null) {
            for (one.ranges) |range| {
                // Of what was found and nothing else, from how many have each number.
                var count: usize = 0;
                if (one.stats_at < result.facets.len) for (result.facets[one.stats_at].values) |value| {
                    const number: f64 = switch (value.value) {
                        .int => |it| @floatFromInt(it),
                        .float => |it| it,
                        .keyword => continue,
                    };
                    if (range.low.len > 0 and number < std.fmt.parseFloat(f64, range.low) catch unreachable) continue;
                    if (range.high.len > 0 and number >= std.fmt.parseFloat(f64, range.high) catch unreachable) continue;
                    count += value.count;
                };
                if (count > 0) try counted.append(arena, .{ .label = range.label, .count = count });
            }
        } else for (one.ranges) |range| {
            var within: std.ArrayList(u8) = .empty;
            if (filter_text.len > 0) try within.print(arena, "({s}) AND ", .{filter_text});
            try within.append(arena, '(');
            if (range.low.len > 0) try within.print(arena, "{s} >= {s}", .{ one.field, range.low });
            if (range.low.len > 0 and range.high.len > 0) try within.appendSlice(arena, " AND ");
            if (range.high.len > 0) try within.print(arena, "{s} < {s}", .{ one.field, range.high });
            if (range.low.len == 0 and range.high.len == 0) try within.print(arena, "{s} EXISTS", .{one.field});
            try within.append(arena, ')');
            var counting = options;
            counting.filter = search.filter.parse(arena, within.items, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return problem(trouble, arena, 400, "Facet range value is not valid.", .{}),
            };
            counting.facets = &.{};
            counting.sort = &.{};
            counting.group_by = null;
            counting.group_by_fields = &.{};
            counting.offset = 0;
            counting.limit = 1;
            counting.count = true;
            const part = entry.collection.find(arena, q, counting) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return problem(trouble, arena, 400, "{s}", .{@errorName(err)}),
            };
            if (part.found > 0) try counted.append(arena, .{ .label = range.label, .count = part.found });
        }
        std.sort.pdq(Counted, counted.items, {}, struct {
            fn before(_: void, a: Counted, b: Counted) bool {
                return a.count > b.count;
            }
        }.before);
        try range_counts.appendSlice(arena, "{\"counts\":[");
        for (counted.items, 0..) |it, i| {
            if (i > 0) try range_counts.append(arena, ',');
            try range_counts.print(arena, "{{\"count\":{d},\"highlighted\":\"\",\"value\":{s}}}", .{ it.count, try std.json.Stringify.valueAlloc(arena, it.label, .{}) });
        }
        try range_counts.print(arena, "],\"field_name\":{s},\"sampled\":false,\"stats\":{{", .{try std.json.Stringify.valueAlloc(arena, one.field, .{})});
        if (one.stats_at < result.facets.len) if (result.facets[one.stats_at].stats) |stats| if (stats.count > 0) {
            try range_counts.print(arena, "\"avg\":{d},\"max\":{d},\"min\":{d},\"sum\":{d},", .{ stats.sum / @as(f64, @floatFromInt(stats.count)), stats.max, stats.min, stats.sum });
        };
        try range_counts.print(arena, "\"total_values\":{d}}}}}", .{counted.items.len});
        range_part.* = range_counts.items;
    }

    try buf.appendSlice(arena, "{\"facet_counts\":[");
    const FacetSort = enum { none, alpha_asc, alpha_desc, count_asc, count_desc };
    const facet_sort: FacetSort = blk: {
        const s = sp.sort_facet_values_by orelse break :blk .none;
        const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse break :blk .none;
        const field_or_key = std.mem.trim(u8, s[0..colon], " \t");
        const dir = std.mem.trim(u8, s[colon + 1 ..], " \t");
        const asc = std.ascii.eqlIgnoreCase(dir, "asc");
        if (eql(u8, field_or_key, "_alpha")) break :blk if (asc) .alpha_asc else .alpha_desc;
        if (eql(u8, field_or_key, "_count")) break :blk if (asc) .count_asc else .count_desc;
        break :blk .none;
    };
    // Each is written and taken out again, to be put in the order asked for.
    const plain_parts = try arena.alloc([]const u8, result.facets.len);
    for (result.facets, plain_parts) |facet, *plain_part| {
        const part_start = buf.items.len;
        defer buf.shrinkRetainingCapacity(part_start);
        try buf.appendSlice(arena, "{\"counts\":[");
        const is_bool = if (fieldLookup(meta_ptr, declared, facet.column)) |field| eql(u8, field.type, "bool") else false;
        const wanted: ?[]const []const u8 = if (among) |it| (if (eql(u8, it.field, facet.column)) it.words else null) else null;
        const FacetOut = struct { count: u64, highlighted: []const u8, value: []const u8 };
        var emitted_vals: std.ArrayList(FacetOut) = .empty;
        for (facet.values) |value| {
            const shown = switch (value.value) {
                .keyword => |text| text,
                .int => |number| if (is_bool) (if (number != 0) "true" else "false") else try std.fmt.allocPrint(arena, "{d}", .{number}),
                .float => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
            };
            var highlighted = shown;
            if (wanted) |words| {
                if (emitted_vals.items.len == most_values) break;
                // Every word asked for starts a word of the value.
                var starts: std.ArrayList(Marks.Asked) = .empty;
                for (words) |word| try starts.append(arena, .{
                    .text = word,
                    .chars = std.unicode.utf8CountCodepoints(word) catch word.len,
                    .prefix = true,
                });
                const finder = Marks{ .words = starts.items, .fields = &.{}, .full = &.{}, .open = "<mark>", .close = "</mark>", .affix = 0, .threshold = std.math.maxInt(usize), .config = .{}, .same = null };
                const have = try Extras.wordsOf(arena, shown);
                const all_there = for (words) |word| {
                    const there = for (have) |one| {
                        if (std.mem.startsWith(u8, one, word)) break true;
                    } else false;
                    if (!there) break false;
                } else true;
                if (!all_there) continue;
                highlighted = (try finder.mark(arena, shown)).value;
            }
            try emitted_vals.append(arena, .{ .count = value.count, .highlighted = highlighted, .value = shown });
        }
        if (facet_sort != .none and emitted_vals.items.len > 1) {
            std.sort.pdq(FacetOut, emitted_vals.items, facet_sort, struct {
                fn lt(mode: FacetSort, a: FacetOut, b: FacetOut) bool {
                    return switch (mode) {
                        .alpha_asc => std.mem.lessThan(u8, a.value, b.value),
                        .alpha_desc => std.mem.lessThan(u8, b.value, a.value),
                        .count_asc => if (a.count != b.count) a.count < b.count else std.mem.lessThan(u8, a.value, b.value),
                        .count_desc => if (a.count != b.count) a.count > b.count else std.mem.lessThan(u8, a.value, b.value),
                        .none => false,
                    };
                }
            }.lt);
        }
        for (emitted_vals.items, 0..) |fv, written| {
            if (written > 0) try buf.append(arena, ',');
            try buf.appendSlice(arena, "{\"count\":");
            try server.appendU64(arena, buf, fv.count);
            try buf.appendSlice(arena, ",\"highlighted\":");
            try server.appendJsonString(arena, buf, fv.highlighted);
            try buf.appendSlice(arena, ",\"value\":");
            try server.appendJsonString(arena, buf, fv.value);
            try buf.append(arena, '}');
        }
        try buf.appendSlice(arena, "],\"field_name\":");
        try server.appendJsonString(arena, buf, facet.column);
        try buf.appendSlice(arena, ",\"sampled\":false,\"stats\":{");
        if (facet.stats) |stats| if (stats.count > 0) {
            try buf.print(arena, "\"avg\":{d},\"max\":{d},\"min\":{d},\"sum\":{d},", .{ stats.sum / @as(f64, @floatFromInt(stats.count)), stats.max, stats.min, stats.sum });
        };
        try buf.appendSlice(arena, "\"total_values\":");
        try server.appendU64(arena, buf, facet.distinct);
        try buf.appendSlice(arena, "}}");
        plain_part.* = try arena.dupe(u8, buf.items[part_start..]);
    }
    for (asked_facets.items, 0..) |one, at| {
        if (at > 0) try buf.append(arena, ',');
        try buf.appendSlice(arena, if (one.ranged) |range_at| range_parts[range_at] else plain_parts[one.plain]);
    }
    const documents = result.total_docs;
    try buf.ensureUnusedCapacity(arena, result.hits.len * 320 + 256);
    if (group_fields.items.len > 0) {
        try buf.print(arena, "],\"found\":{d},\"found_docs\":{d},\"grouped_hits\":[", .{ result.found_groups, result.found });
        for (result.groups, 0..) |group, at| {
            if (at > 0) try buf.append(arena, ',');
            const members = result.hits[group.first..][0..group.len];
            // The group's values are read from its first document, in `group_by` field order.
            var key_buf: std.ArrayList(u8) = .empty;
            try key_buf.append(arena, '[');
            const parsed = std.json.parseFromSliceLeaky(Value, arena, members[0].document, .{}) catch null;
            if (parsed) |doc| if (doc == .object) {
                var wrote_any = false;
                for (group_fields.items) |gname| {
                    if (try search.document.getPath(arena, doc, gname)) |value| {
                        if (wrote_any) try key_buf.append(arena, ',');
                        wrote_any = true;
                        try key_buf.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, value, .{}));
                    }
                }
            };
            try key_buf.append(arena, ']');
            const group_found = if (group.total > 0) group.total else group.len;
            try buf.print(arena, "{{\"found\":{d},\"group_key\":{s},\"hits\":[", .{ group_found, key_buf.items });
            for (members, 0..) |one, i| {
                if (i > 0) try buf.append(arena, ',');
                try Writer.hit(arena, buf, one, shape, from_point, pinned_ids, marks_ptr, &marks_scratch, highlight_v1, query_token_count);
            }
            try buf.appendSlice(arena, "]}");
        }
    } else {
        try buf.print(arena, "],\"found\":{d},\"hits\":[", .{result.found});
        for (result.hits, 0..) |one, at| {
            if (at > 0) try buf.append(arena, ',');
            try Writer.hit(arena, buf, one, shape, from_point, pinned_ids, marks_ptr, &marks_scratch, highlight_v1, query_token_count);
        }
    }
    const took = http.io.monotonicNs() - started;
    node.metrics.searched(call.ctx.worker_id, took);
    if (extras) |all| if (all.analytics_rules.len > 0 and q.len > 0 and SearchParams.flagVal(sp.enable_analytics, true)) {
        const trimmed_q = std.mem.trim(u8, q, " \t");
        if (trimmed_q.len > 0) {
            for (all.analytics_rules) |arule| {
                const wants = switch (arule.kind) {
                    .popular_queries => true,
                    .nohits_queries => result.found == 0,
                    .counter => false,
                };
                if (!wants or !arule.capture_search_requests or arule.destination_collection.len == 0) continue;
                const watches = for (arule.source_collections) |sc| {
                    if (eql(u8, sc, "*") or eql(u8, sc, entry.name)) break true;
                } else false;
                if (!watches) continue;
                lasting = false;
                enqueueAnalytics(node, entry.namespace, arule.destination_collection, trimmed_q, 1);
            }
        }
    };
    try buf.appendSlice(arena, "],");
    // Include custom curation `metadata` from the first matched curation rule that provides it (matching Typesense 30.2).
    var first_meta: ?Value = null;
    for (curated) |hit| {
        const meta = hit.rule.metadata orelse continue;
        if (meta == .null) continue;
        first_meta = meta;
        break;
    }
    if (first_meta) |meta| {
        try buf.appendSlice(arena, "\"metadata\":");
        try buf.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, meta, .{}));
        try buf.append(arena, ',');
    }
    try buf.appendSlice(arena, "\"out_of\":");
    try server.appendU64(arena, buf, documents);
    try buf.appendSlice(arena, ",\"page\":");
    try server.appendU64(arena, buf, if (limit > 0) offset / limit + 1 else 1);
    try buf.appendSlice(arena, ",\"request_params\":{\"collection_name\":");
    try server.appendJsonString(arena, buf, entry.name);
    try buf.appendSlice(arena, ",\"first_q\":");
    try server.appendJsonString(arena, buf, q_given);
    try buf.appendSlice(arena, ",\"per_page\":");
    try server.appendU64(arena, buf, limit);
    try buf.appendSlice(arena, ",\"q\":");
    try server.appendJsonString(arena, buf, q_given);
    try buf.appendSlice(arena, if (result.partial) "},\"search_cutoff\":true,\"search_time_ms\":" else "},\"search_cutoff\":false,\"search_time_ms\":");
    try server.appendU64(arena, buf, took / std.time.ns_per_ms);
    try buf.append(arena, '}');
    return lasting and !result.partial;
}

/// A facet whose values are searched is asked for this many of them, the most frequent.
const most_facet_values_searched = 10_000;

/// One search by its parameters, with what the node kept of the same question before.
/// The `filter_by` a scoped key fixes, if it fixes one.
fn scopeFilter(call: *Call) !?[]const u8 {
    const scope = call.scope orelse return null;
    if (scope.embedded.len == 0) return null;
    const fixed = std.json.parseFromSliceLeaky(Value, call.arena, scope.embedded, .{}) catch return error.Unauthorized;
    if (fixed != .object) return error.Unauthorized;
    const text = fixed.object.get("filter_by") orelse return null;
    // One that is there and is not text is no filter to go on without.
    if (text != .string) return error.Unauthorized;
    return if (std.mem.trim(u8, text.string, &std.ascii.whitespace).len == 0) null else text.string;
}

/// Lays the members of an object over the parameters. With `fixed`, which is for what a scoped
/// key says, a `filter_by` is left out: `run` adds it to the search's own. So is the name of
/// its key, which is nothing of the search's.
fn layOver(arena: Allocator, params: *Params, object: std.json.ObjectMap, fixed: bool) !void {
    var members = object.iterator();
    while (members.next()) |member| {
        const name = member.key_ptr.*;
        if (eql(u8, name, "expires_at") or eql(u8, name, "limit_multi_searches")) continue;
        if (fixed and (eql(u8, name, "filter_by") or eql(u8, name, key_id_param))) continue;
        const text: []const u8 = switch (member.value_ptr.*) {
            .string => |bytes| bytes,
            .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
            .float => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
            .bool => |yes| if (yes) "true" else "false",
            .number_string => |bytes| bytes,
            else => continue,
        };
        try params.set(arena, name, text);
    }
}

fn answer(call: *Call, name: []const u8, given: *const Params, buf: *std.ArrayList(u8), trouble: *Trouble) !void {
    var extras: ?*Extras = null;
    const entry = call.enterWithExtras(name, .search, null, &extras) catch |err| switch (err) {
        error.NotFound => {
            trouble.* = .{ .status = 404, .message = try std.fmt.allocPrint(call.arena, "Not found: collection `{s}`.", .{name}) };
            return error.InvalidParameter;
        },
        else => return err,
    };
    defer entry.release();
    defer if (extras) |all| all.release();
    const node = call.node;
    const arena = call.arena;

    // A preset is what the search says unless the search says otherwise; what a scoped key
    // fixes is what the search says whatever it says. Skip copying `given` when neither is present.
    var all = Params{};
    const has_preset = given.get("preset") != null;
    const has_embedded = if (call.scope) |scope| scope.embedded.len > 0 else false;
    const params: *const Params = if (!has_preset and !has_embedded) given else blk: {
        if (given.get("preset")) |preset_name| preset: {
            const presets = (if (extras) |it| it.section(.presets) else null) orelse break :preset;
            const value = presets.get(preset_name) orelse break :preset;
            if (value == .object) try layOver(arena, &all, value.object, false);
        }
        for (given.base) |one| try all.set(arena, one.key, one.value);
        for (given.names.items, given.values.items) |key, value| try all.set(arena, key, value);
        if (call.scope) |scope| if (scope.embedded.len > 0) {
            const fixed = std.json.parseFromSliceLeaky(Value, arena, scope.embedded, .{}) catch return error.Unauthorized;
            if (fixed != .object) return error.Unauthorized;
            try layOver(arena, &all, fixed.object, true);
        };
        break :blk &all;
    };

    flushDestAnalytics(node, entry.namespace, entry.name);

    const use_cache = node.options.cache_bytes > 0 and params.flag("use_cache", true);
    const generation = if (use_cache) call.entered else 0;
    var question: std.ArrayList(u8) = .empty;
    var hash: u64 = 0;
    if (use_cache) {
        try question.appendSlice(arena, "typesense\x00");
        // What a scoped key leaves of the answer is not what the same words are answered with
        // for its key.
        if (try scopeFilter(call)) |fixed| try question.appendSlice(arena, fixed);
        for (params.base) |one| try question.print(arena, "\x00{s}={s}", .{ one.key, one.value });
        for (params.names.items, params.values.items) |key, value| try question.print(arena, "\x00{s}={s}", .{ key, value });
        hash = std.hash.Wyhash.hash(7, question.items);
        if (try entry.cache.getInto(node.io, call.arena, buf, hash, question.items, generation)) {
            node.metrics.recordCacheHit(call.ctx.worker_id);
            return call.countSearch(entry);
        }
    }
    const start = buf.items.len;
    call.never_same = false;
    if (try run(call, entry, params, buf, trouble, extras)) {
        if (use_cache and !call.never_same) entry.cache.put(node, hash, question.items, generation, buf.items[start..]);
    }
    try call.countSearch(entry);
}

/// A distance as Typesense says it: that of `ip` is one less the product, where ours is the
/// product's negative.
fn distanceOf(entry: *Entry, name: []const u8, given: f32) f32 {
    for (entry.collection.schema.vectors) |field| {
        if (eql(u8, field.name, name)) return if (field.metric == .dot) 1 + given else given;
    }
    return given;
}

fn fail(call: *Call, trouble: Trouble) !void {
    call.res.status = trouble.status;
    try server.text(call.res, "{\"message\":");
    try server.string(call.res, trouble.message);
    try server.text(call.res, "}");
}

fn searchOne(call: *Call, name: []const u8) !void {
    const params = Params{ .base = call.req.query };
    var trouble = Trouble{};
    answer(call, name, &params, &call.res.body, &trouble) catch |err| {
        call.res.body.clearRetainingCapacity();
        if (err == error.InvalidParameter and trouble.message.len > 0) return fail(call, trouble);
        return err;
    };
}

fn multiSearch(call: *Call) !void {
    // With no key, each search has to have its own.
    if (call.hasKey()) {
        call.node.lock.lockSharedUncancelable(call.node.io);
        defer call.node.lock.unlockShared(call.node.io);
        _ = try call.accessLocked(null);
    }
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
    };
    const searches = if (parsed == .object) parsed.object.get("searches") else null;
    if (searches == null or searches.? != .array) return refuse(call, error.InvalidBody, "Missing `searches` array.", .{});
    const max_multi_searches: usize = 50;
    if (searches.?.array.items.len > max_multi_searches) {
        return refuse(call, error.InvalidParameter, "Too many searches in multi_search (max 50).", .{});
    }
    if (!call.hasKey() and searches.?.array.items.len == 0) return error.Unauthorized;
    if (!call.hasKey()) for (searches.?.array.items) |one| {
        const own = if (one == .object) one.object.get(key_param) else null;
        if (own == null or own.? != .string) return error.Unauthorized;
    };
    call.in_parts = true;
    if (parsed.object.get("union")) |together| {
        if (together == .bool and together.bool) return unionOf(call, searches.?.array.items, parsed.object);
    }
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(call.arena, "{\"results\":[");
    for (searches.?.array.items, 0..) |one, at| {
        if (at > 0) try buf.append(call.arena, ',');
        var trouble = Trouble{};
        const start = buf.items.len;
        if (one != .object) {
            try buf.appendSlice(call.arena, "{\"code\":400,\"error\":\"Bad JSON.\"}");
            continue;
        }
        var params = Params{};
        const collection = try askedOf(call, one.object, &params);
        answer(call, collection, &params, &buf, &trouble) catch |err| {
            if (err == error.OutOfMemory) return err;
            buf.items.len = start;
            try writeFailure(call.arena, &buf, failureOf(err, trouble));
        };
    }
    try buf.appendSlice(call.arena, "]}");
    try server.text(call.res, buf.items);
    call.countParts();
}

// ---- Analytics rules and events ----

fn analytics(call: *Call, rest: []const []const u8) !void {
    if (rest.len == 0) return error.NotFound;
    if (eql(u8, rest[0], "rules")) return analyticsRules(call, rest[1..]);
    if (eql(u8, rest[0], "events") and rest.len == 1) {
        return if (call.req.method == .POST) analyticsEvents(call) else error.MethodNotAllowed;
    }
    if (eql(u8, rest[0], "flush") and rest.len == 1) {
        if (call.req.method != .POST) return error.MethodNotAllowed;
        const ns_name = blk: {
            call.node.lock.lockSharedUncancelable(call.node.io);
            defer call.node.lock.unlockShared(call.node.io);
            const access = try call.accessLocked(null);
            if (access.role != .admin) return error.Forbidden;
            break :blk access.namespace;
        };
        flushNamespaceAnalytics(call.node, ns_name);
        return server.text(call.res, "{\"ok\":true}");
    }
    return error.NotFound;
}

fn analyticsRules(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const method = call.req.method;
    if (rest.len > 1) return error.NotFound;
    if (method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        const section: ?std.json.ObjectMap = if (namespace.extras) |extras| extras.section(.analytics_rules) else null;
        if (rest.len == 1) {
            const found = (if (section) |all| all.get(rest[0]) else null) orelse return refuse(call, error.NotFound, "Rule not found.", .{});
            return writeValue(call, found);
        }
        const params = Params{ .base = call.req.query };
        const want_tag = params.get("rule_tag") orelse "";
        try server.text(call.res, "[");
        if (section) |all| {
            var each = all.iterator();
            var first = true;
            while (each.next()) |one| {
                if (want_tag.len > 0) {
                    const tag = if (one.value_ptr.* == .object) (if (one.value_ptr.object.get("rule_tag")) |tv| (if (tv == .string) tv.string else "") else "") else "";
                    if (!eql(u8, tag, want_tag)) continue;
                }
                if (!first) try server.text(call.res, ",");
                first = false;
                try writeValue(call, one.value_ptr.*);
            }
        }
        return server.text(call.res, "]");
    }

    const a = call.arena;
    var given: Value = .null;
    var rule_name: []const u8 = if (rest.len == 1) rest[0] else "";
    if (method == .POST or method == .PUT) {
        if ((method == .POST and rest.len != 0) or (method == .PUT and rest.len != 1)) return error.MethodNotAllowed;
        given = std.json.parseFromSliceLeaky(Value, a, call.req.body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
        };
        if (given != .object) return refuse(call, error.InvalidBody, "Bad JSON.", .{});
        if (rule_name.len == 0) {
            const n = given.object.get("name") orelse return refuse(call, error.InvalidBody, "Parameter `name` is required.", .{});
            if (n != .string or n.string.len == 0) return refuse(call, error.InvalidBody, "Parameter `name` is required.", .{});
            rule_name = n.string;
        } else {
            try given.object.put(a, "name", .{ .string = rule_name });
        }
        if (!server.validName(rule_name)) return error.InvalidName;
        const parsed = Extras.parseAnalyticsRule(a, rule_name, given) orelse return refuse(call, error.InvalidBody, "Invalid analytics rule: expected `type` (`popular_queries`, `nohits_queries`, or `counter`) and `params`.", .{});
        if (parsed.destination_collection.len == 0) return refuse(call, error.InvalidBody, "Parameter `params.destination.collection` is required.", .{});
        if (parsed.kind == .counter and parsed.counter_field.len == 0) return refuse(call, error.InvalidBody, "Parameter `params.destination.counter_field` is required for counter rules.", .{});
    } else if (method == .DELETE) {
        if (rest.len != 1) return error.MethodNotAllowed;
    } else return error.MethodNotAllowed;

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    var tree = std.json.parseFromSliceLeaky(Value, a, if (namespace.extras) |extras| extras.json else Extras.empty_json, .{}) catch return error.OutOfMemory;
    if (!tree.object.contains("analytics_rules")) {
        try tree.object.put(a, "analytics_rules", .{ .object = .empty });
    }
    const section = &tree.object.getPtr("analytics_rules").?.object;
    if (method == .POST) {
        if (section.contains(rule_name)) return refuse(call, error.Exists, "Analytics rule `{s}` already exists.", .{rule_name});
        try section.put(a, rule_name, given);
        try keepExtras(node, namespace, a, tree);
        return writeValue(call, given);
    }
    if (method == .PUT) {
        try section.put(a, rule_name, given);
        try keepExtras(node, namespace, a, tree);
        return writeValue(call, given);
    }
    if (!section.orderedRemove(rule_name)) return refuse(call, error.NotFound, "Rule not found.", .{});
    try keepExtras(node, namespace, a, tree);
    try server.text(call.res, "{\"name\":");
    try server.string(call.res, rule_name);
    try server.text(call.res, "}");
}

fn analyticsEvents(call: *Call) !void {
    const a = call.arena;
    const node = call.node;
    const io = node.io;
    const body = std.json.parseFromSliceLeaky(Value, a, call.req.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "Bad JSON.", .{}),
    };
    if (body != .object) return refuse(call, error.InvalidBody, "Bad JSON.", .{});
    const ev_type = blk: {
        if (body.object.get("event_type")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
        if (body.object.get("type")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
        break :blk "";
    };
    const ev_name = if (body.object.get("name")) |v| (if (v == .string) v.string else "") else "";
    const data_val = body.object.get("data") orelse return refuse(call, error.InvalidBody, "Parameter `data` is required.", .{});
    if (ev_type.len == 0 or ev_name.len == 0 or data_val != .object) return refuse(call, error.InvalidBody, "Parameters `type`/`event_type`, `name`, and `data` are required.", .{});

    var extras: ?*Extras = null;
    {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        if (namespace.extras) |have| extras = have.retain();
    }
    defer if (extras) |have| have.release();
    const rules = if (extras) |have| have.analytics_rules else return refuse(call, error.NotFound, "No analytics rule found for event `{s}`.", .{ev_name});

    var doc_ids: std.ArrayList([]const u8) = .empty;
    if (data_val.object.get("doc_id")) |v| {
        if (v == .string and v.string.len > 0) try doc_ids.append(a, v.string);
    }
    if (data_val.object.get("doc_ids")) |v| {
        if (v == .array) {
            for (v.array.items) |item| {
                if (item == .string and item.string.len > 0) try doc_ids.append(a, item.string);
            }
        }
    }

    var matched = false;
    for (rules) |rule| {
        if (rule.kind == .counter) {
            if (rule.events.len > 0) {
                for (rule.events) |spec| {
                    if (!eql(u8, spec.name, ev_name)) continue;
                    if (spec.type.len > 0 and !eql(u8, spec.type, ev_type)) continue;
                    if (doc_ids.items.len == 0) return refuse(call, error.InvalidBody, "Counter event requires `data.doc_id` or `data.doc_ids`.", .{});
                    for (doc_ids.items) |doc_id| try recordCounterEvent(call, rule.destination_collection, doc_id, rule.counter_field, spec.weight);
                    matched = true;
                }
            } else if (eql(u8, rule.name, ev_name) and (rule.event_type.len == 0 or eql(u8, rule.event_type, ev_type))) {
                if (doc_ids.items.len == 0) return refuse(call, error.InvalidBody, "Counter event requires `data.doc_id` or `data.doc_ids`.", .{});
                for (doc_ids.items) |doc_id| try recordCounterEvent(call, rule.destination_collection, doc_id, rule.counter_field, rule.weight);
                matched = true;
            }
        } else if (eql(u8, ev_type, "search") or eql(u8, ev_type, "query")) {
            const event_matches = eql(u8, rule.name, ev_name) or for (rule.events) |spec| {
                if (eql(u8, spec.name, ev_name)) break true;
            } else false;
            if (!event_matches) continue;
            const q_text = if (data_val.object.get("q")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t") else "") else "";
            if (q_text.len == 0) return refuse(call, error.InvalidBody, "Search event requires `data.q`.", .{});
            try recordQueryHit(call, rule.destination_collection, q_text, 1);
            matched = true;
        }
    }
    if (!matched) return refuse(call, error.NotFound, "No analytics rule found for event `{s}`.", .{ev_name});
    try server.text(call.res, "{\"ok\":true}");
}

fn recordQueryHit(call: *Call, dest_name: []const u8, raw_q: []const u8, delta: i64) !void {
    // A query is the id of its document.
    if (!search.document.addressable(raw_q)) return;
    const a = call.arena;
    const entry = call.enter(dest_name, .write, null) catch return;
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return;

    // Lowercase ASCII for stable aggregation key.
    const norm = try a.alloc(u8, raw_q.len);
    for (raw_q, norm) |b, *slot| slot.* = std.ascii.toLower(b);

    var count: i64 = delta;
    if (try entry.collection.get(a, norm)) |existing| {
        if (std.json.parseFromSliceLeaky(Value, a, existing, .{}) catch null) |val| {
            if (val == .object) if (val.object.get("count")) |cv| switch (cv) {
                .integer => |n| count = n +| delta,
                .float => |f| count = std.math.lossyCast(i64, f) +| delta,
                else => {},
            };
        }
    }
    var doc_buf: std.ArrayList(u8) = .empty;
    try doc_buf.appendSlice(a, "{\"id\":");
    try server.appendJsonString(a, &doc_buf, norm);
    try doc_buf.appendSlice(a, ",\"q\":");
    try server.appendJsonString(a, &doc_buf, norm);
    try doc_buf.print(a, ",\"count\":{d}}}", .{count});
    try entry.collection.put(doc_buf.items);
    try entry.collection.commit();
    try entry.collection.refresh();
    server.add(&entry.generation, 1);
}

fn recordCounterEvent(call: *Call, dest_name: []const u8, doc_id: []const u8, counter_field: []const u8, weight: i64) !void {
    const a = call.arena;
    const entry = call.enter(dest_name, .write, null) catch |err| return noCollection(call, dest_name, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noCollection(call, dest_name, error.NotFound);

    const existing = try entry.collection.get(a, doc_id) orelse return refuse(call, error.NotFound, "Could not find a document with id: {s}", .{doc_id});
    var parsed = std.json.parseFromSliceLeaky(Value, a, existing, .{}) catch return error.OutOfMemory;
    if (parsed != .object) return error.InvalidBody;
    var next_val: i64 = weight;
    if (parsed.object.get(counter_field)) |prev| switch (prev) {
        .integer => |n| next_val = n +| weight,
        .float => |f| next_val = std.math.lossyCast(i64, f) +| weight,
        else => {},
    };
    try parsed.object.put(a, counter_field, .{ .integer = next_val });
    const updated = try writeObject(a, parsed.object, doc_id);
    try entry.collection.put(updated);
    try entry.collection.commit();
    try entry.collection.refresh();
    server.add(&entry.generation, 1);
}

/// The name of a key in an address, or in one search of a multi-search.
pub const key_param = "x-typesense-api-key";

/// What one search of a multi-search asks, and of which collection: what the address says
/// is for every search, and each search says the rest.
fn askedOf(call: *Call, one: std.json.ObjectMap, params: *Params) ![]const u8 {
    // A key of its own is that search's alone, and what the last one's key fixed goes with it.
    call.scope = null;
    const own = one.get(key_param);
    call.own_key = if (own != null and own.? == .string) own.?.string else null;
    for (call.req.query) |common| {
        if (!eql(u8, common.key, key_param)) try params.set(call.arena, common.key, common.value);
    }
    var collection: []const u8 = "";
    var members = one.iterator();
    while (members.next()) |member| {
        const text: []const u8 = switch (member.value_ptr.*) {
            .string => |bytes| bytes,
            .integer => |number| try std.fmt.allocPrint(call.arena, "{d}", .{number}),
            .float => |number| try std.fmt.allocPrint(call.arena, "{d}", .{number}),
            .bool => |yes| if (yes) "true" else "false",
            .number_string => |bytes| bytes,
            else => continue,
        };
        if (eql(u8, member.key_ptr.*, key_param)) continue;
        if (eql(u8, member.key_ptr.*, "collection")) collection = text else try params.set(call.arena, member.key_ptr.*, text);
    }
    if (collection.len == 0) collection = params.get("collection") orelse "";
    return collection;
}

/// A search of a multi-search that failed, as Typesense says it among the others.
fn failureOf(err: anyerror, trouble: Trouble) Trouble {
    if (err == error.InvalidParameter and trouble.message.len > 0) return trouble;
    return .{
        .status = switch (err) {
            error.Unauthorized => 401,
            error.Forbidden => 403,
            error.RateLimited => 429,
            error.Unavailable => 503,
            else => 400,
        },
        .message = @errorName(err),
    };
}

fn writeFailure(arena: Allocator, buf: *std.ArrayList(u8), failure: Trouble) !void {
    try buf.print(arena, "{{\"code\":{d},\"error\":{s}}}", .{ failure.status, try std.json.Stringify.valueAlloc(arena, failure.message, .{}) });
}

// ---- A union of searches ----
//
// `"union": true` asks a multi-search for one list: the hits of every search, in the one
// order they all ask for. Typesense 30.2 was asked what it does, and this does the same:
// the page is read from the address alone (a search's own `page` and `per_page` are not);
// a document two searches of one collection both find is kept once, as the earlier search
// found it, unless `remove_duplicates` is false; hits that are equal in the order stay in
// the order of their searches; and a search that fails is the whole answer. Each search is
// asked for the first `offset + per_page` of its hits (250 at the most, as any search),
// so a page deeper than that is short. Grouped searches are not put together.

const UnionSort = struct {
    name: []const u8,
    kind: enum { text_match, distance, field },
    descending: bool,
    /// Of a distance: see `Around`.
    around: ?Around = null,
};

const UnionHit = struct {
    search: usize,
    place: usize,
    collection: []const u8,
    written: []const u8,
    value: Value,
};

/// The order a search asks for, as its parts.
fn unionSorts(arena: Allocator, sort_by: []const u8) ![]const UnionSort {
    var made: std.ArrayList(UnionSort) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    var at: usize = 0;
    while (at <= sort_by.len) : (at += 1) {
        if (at < sort_by.len) {
            switch (sort_by[at]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                else => {},
            }
            if (sort_by[at] != ',' or depth > 0) continue;
        }
        const part = std.mem.trim(u8, sort_by[start..at], " ");
        start = at + 1;
        if (part.len == 0) continue;
        const colon = std.mem.lastIndexOfScalar(u8, part, ':') orelse part.len;
        const whole = std.mem.trim(u8, part[0..colon], " ");
        const direction = std.mem.trim(u8, part[@min(colon + 1, part.len)..], " ");
        const open = std.mem.indexOfScalar(u8, whole, '(');
        const name = std.mem.trim(u8, whole[0 .. open orelse whole.len], " ");
        try made.append(arena, .{
            .name = name,
            .kind = if (eql(u8, name, "_text_match")) .text_match else if (open != null) .distance else .field,
            .descending = std.ascii.eqlIgnoreCase(direction, "desc"),
            .around = if (open) |at_open| Around.parse(std.mem.trimEnd(u8, whole[at_open + 1 ..], " )")) catch null else null,
        });
    }
    return made.items;
}

/// What a hit is ordered by, for one part of the order.
fn unionKey(hit: Value, sort: UnionSort) ?Value {
    if (hit != .object) return null;
    switch (sort.kind) {
        .text_match => return hit.object.get("text_match"),
        .distance => {
            const distances = hit.object.get("geo_distance_meters") orelse return null;
            const far = if (distances == .object) distances.object.get(sort.name) orelse return null else return null;
            const around = sort.around orelse return far;
            const metres = unionNumber(far) orelse return far;
            const by = search.query.SortBy.Distance{ .column = sort.name, .from = around.from, .within = around.within, .step = around.step };
            return .{ .float = by.counted(metres) };
        },
        .field => {
            const document = hit.object.get("document") orelse return null;
            return if (document == .object) document.object.get(sort.name) else null;
        },
    }
}

fn unionNumber(value: Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .bool => |yes| if (yes) 1 else 0,
        .number_string => |bytes| std.fmt.parseFloat(f64, bytes) catch null,
        else => null,
    };
}

fn unionOrder(a: Value, b: Value) std.math.Order {
    if (a == .integer and b == .integer) return std.math.order(a.integer, b.integer);
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    const x = unionNumber(a) orelse return .eq;
    const y = unionNumber(b) orelse return .eq;
    return std.math.order(x, y);
}

/// Whether one hit comes before another: by the order asked, a hit with nothing to be
/// ordered by after one that has it, then by which search found it, then by where.
fn unionBefore(sorts: []const UnionSort, a: UnionHit, b: UnionHit) bool {
    for (sorts) |sort| {
        const x = unionKey(a.value, sort);
        const y = unionKey(b.value, sort);
        if (x == null and y == null) continue;
        if (x == null) return false;
        if (y == null) return true;
        const order = unionOrder(x.?, y.?);
        if (order == .eq) continue;
        return if (sort.descending) order == .gt else order == .lt;
    }
    if (a.search != b.search) return a.search < b.search;
    return a.place < b.place;
}

/// The members of the array a written JSON object keeps under `key`, each as it is written.
fn membersWritten(arena: Allocator, json: []const u8, key: []const u8) ![]const []const u8 {
    var made: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var inside = false;
    var start: usize = 0;
    var last: []const u8 = "";
    var at: usize = 0;
    while (at < json.len) : (at += 1) {
        switch (json[at]) {
            '"' => {
                const from = at + 1;
                at += 1;
                while (at < json.len and json[at] != '"') : (at += 1) {
                    if (json[at] == '\\') at += 1;
                }
                if (!inside and depth == 1) last = json[from..@min(at, json.len)];
            },
            '{', '[' => {
                if (!inside and depth == 1 and json[at] == '[' and eql(u8, last, key)) {
                    inside = true;
                    start = at + 1;
                }
                depth += 1;
            },
            '}', ']' => {
                depth -|= 1;
                if (inside and depth == 1) {
                    if (std.mem.trim(u8, json[start..at], " ").len > 0) try made.append(arena, json[start..at]);
                    return made.items;
                }
            },
            ',' => if (inside and depth == 2) {
                try made.append(arena, json[start..at]);
                start = at + 1;
            },
            else => {},
        }
    }
    return made.items;
}

fn unionOf(call: *Call, searches: []const Value, body: std.json.ObjectMap) !void {
    const arena = call.arena;
    const started = http.io.monotonicNs();
    var made: std.ArrayList(u8) = .empty;
    if (searches.len == 0) return refuse(call, error.InvalidBody, "A union is of one search at the least.", .{});

    // The page is the address's.
    var paging = Params{};
    for (call.req.query) |common| try paging.set(arena, common.key, common.value);
    const bad_page = "{\"code\":400,\"error\":\"Parameter `page` and `per_page` must be unsigned integers.\"}";
    const per_page = paging.number(if (paging.get("limit") != null) "limit" else "per_page", 10) catch return server.text(call.res, bad_page);
    if (per_page > 250) return server.text(call.res, "{\"code\":422,\"error\":\"Only upto 250 hits can be fetched per page.\"}");
    const page = paging.number("page", 0) catch return server.text(call.res, bad_page);
    var offset: usize = if (page > 0) (page - 1) *| per_page else 0;
    if (page == 0 and paging.get("offset") != null) offset = paging.number("offset", 0) catch return server.text(call.res, bad_page);
    const wanted = try std.fmt.allocPrint(arena, "{d}", .{@max(@min(offset +| per_page, 250), 1)});
    const duplicates_out = if (body.get("remove_duplicates")) |given| !(given == .bool and !given.bool) else true;

    var hits: std.ArrayList(UnionHit) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var counted: std.StringHashMapUnmanaged(void) = .empty;
    var asked: std.ArrayList(u8) = .empty;
    var sorts: []const UnionSort = &.{};
    var found: usize = 0;
    var out_of: usize = 0;
    var cut = false;
    for (searches, 0..) |one, index| {
        if (one != .object) return server.text(call.res, "{\"code\":400,\"error\":\"Bad JSON.\"}");
        var params = Params{};
        const collection = try askedOf(call, one.object, &params);
        if (params.get("group_by")) |grouped| if (grouped.len > 0) {
            return server.text(call.res, "{\"code\":400,\"error\":\"A union of grouped searches is not something this node does yet.\"}");
        };
        try params.set(arena, "page", "1");
        try params.set(arena, "per_page", wanted);
        try params.set(arena, "limit", wanted);

        // Every search asks for the one order.
        const its_sorts = try unionSorts(arena, params.get("sort_by") orelse "");
        if (index == 0) sorts = its_sorts else {
            if (its_sorts.len != sorts.len) {
                try writeFailure(arena, &made, .{ .message = try std.fmt.allocPrint(arena, "Expected size of `sort_by` parameter of all searches to be equal. The first union search sorts on {d} fields but the search at index `{d}` sorts on {d}.", .{ sorts.len, index, its_sorts.len }) });
                return server.text(call.res, made.items);
            }
            for (sorts, its_sorts) |first, here| {
                if (first.kind != here.kind or !eql(u8, first.name, here.name)) {
                    try writeFailure(arena, &made, .{ .message = try std.fmt.allocPrint(arena, "Expected `{s}` sort_by at search index `{d}` to be `{s}`, as at search index `0`.", .{ here.name, index, first.name }) });
                    return server.text(call.res, made.items);
                }
                if (first.descending != here.descending) {
                    const names = [2][]const u8{ "ASC", "DESC" };
                    try writeFailure(arena, &made, .{ .message = try std.fmt.allocPrint(arena, "Expected order of `{s}` sort_by ({s}) at search index `{d}` to be the same as the order of `{s}` sort_by ({s}) at search index `0`.", .{ here.name, names[@intFromBool(here.descending)], index, first.name, names[@intFromBool(first.descending)] }) });
                    return server.text(call.res, made.items);
                }
            }
        }

        var one_answer: std.ArrayList(u8) = .empty;
        var trouble = Trouble{};
        answer(call, collection, &params, &one_answer, &trouble) catch |err| {
            if (err == error.OutOfMemory) return err;
            try writeFailure(arena, &made, failureOf(err, trouble));
            return server.text(call.res, made.items);
        };
        const read = std.json.parseFromSliceLeaky(Value, arena, one_answer.items, .{}) catch return error.OutOfMemory;
        if (read != .object) return error.OutOfMemory;
        const its_found: usize = if (read.object.get("found")) |n| (if (n == .integer and n.integer >= 0) @intCast(n.integer) else 0) else 0;
        const its_docs: usize = if (read.object.get("out_of")) |n| (if (n == .integer and n.integer >= 0) @intCast(n.integer) else 0) else 0;
        if (read.object.get("search_cutoff")) |flag| cut = cut or (flag == .bool and flag.bool);
        var name: []const u8 = collection;
        var q: Value = .{ .string = "" };
        if (read.object.get("request_params")) |request| if (request == .object) {
            if (request.object.get("collection_name")) |given| if (given == .string) {
                name = given.string;
            };
            if (request.object.get("q")) |given| q = given;
        };
        found += its_found;
        if (!(try counted.getOrPut(arena, name)).found_existing) out_of += its_docs;
        if (index > 0) try asked.append(arena, ',');
        const q_written = try std.json.Stringify.valueAlloc(arena, q, .{});
        try asked.print(arena, "{{\"collection_name\":{s},\"first_q\":{s},\"found\":{d},\"per_page\":{d},\"q\":{s}}}", .{
            try std.json.Stringify.valueAlloc(arena, name, .{}), q_written, its_found, per_page, q_written,
        });

        const values: []const Value = if (read.object.get("hits")) |list| (if (list == .array) list.array.items else &.{}) else &.{};
        const written = try membersWritten(arena, one_answer.items, "hits");
        if (written.len != values.len) return error.OutOfMemory;
        for (values, written, 0..) |value, text, place| {
            if (duplicates_out) dup: {
                const document = if (value == .object) value.object.get("document") orelse break :dup else break :dup;
                const id = if (document == .object) document.object.get("id") orelse break :dup else break :dup;
                if (id != .string) break :dup;
                const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ name, id.string });
                if ((try seen.getOrPut(arena, key)).found_existing) {
                    found -|= 1;
                    continue;
                }
            }
            try hits.append(arena, .{ .search = index, .place = place, .collection = name, .written = text, .value = value });
        }
    }
    std.sort.pdq(UnionHit, hits.items, sorts, unionBefore);

    try made.print(arena, "{{\"found\":{d},\"hits\":[", .{found});
    const from = @min(offset, hits.items.len);
    for (hits.items[from..@min(from + per_page, hits.items.len)], 0..) |hit, at| {
        if (at > 0) try made.append(arena, ',');
        const text = std.mem.trim(u8, hit.written, " ");
        try made.print(arena, "{{\"collection\":{s},\"search_index\":{d},", .{ try std.json.Stringify.valueAlloc(arena, hit.collection, .{}), hit.search });
        try made.appendSlice(arena, text[@min(1, text.len)..]);
    }
    try made.print(arena, "],\"out_of\":{d},\"page\":{d},\"search_cutoff\":{},\"search_time_ms\":{d},\"union_request_params\":[{s}]}}", .{
        out_of, page, cut, (http.io.monotonicNs() - started) / std.time.ns_per_ms, asked.items,
    });
    try server.text(call.res, made.items);
    call.countParts();
}

// ---- Aliases ----

fn aliases(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const res = call.res;
    if (rest.len > 1) return error.NotFound;
    if (call.req.method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        if (rest.len == 1) {
            if (!server.allows(access.collections, rest[0])) return error.Forbidden;
            const to = namespace.aliases.get(rest[0]) orelse return refuse(call, error.NotFound, "Not Found", .{});
            try server.text(res, "{\"collection_name\":");
            try server.string(res, to);
            try server.text(res, ",\"name\":");
            try server.string(res, rest[0]);
            return server.text(res, "}");
        }
        try server.text(res, "{\"aliases\":[");
        var first = true;
        var all = namespace.aliases.iterator();
        while (all.next()) |alias| {
            if (!server.allows(access.collections, alias.key_ptr.*)) continue;
            if (!first) try server.text(res, ",");
            first = false;
            try server.text(res, "{\"collection_name\":");
            try server.string(res, alias.value_ptr.*);
            try server.text(res, ",\"name\":");
            try server.string(res, alias.key_ptr.*);
            try server.text(res, "}");
        }
        return server.text(res, "]}");
    }
    if (rest.len != 1) return error.MethodNotAllowed;
    const alias = rest[0];
    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin or !server.allows(access.collections, alias)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    switch (call.req.method) {
        .PUT => {
            const Body = struct { collection_name: []const u8 = "" };
            const body = std.json.parseFromSliceLeaky(Body, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch return refuse(call, error.InvalidBody, "Bad JSON.", .{});
            if (body.collection_name.len == 0) return refuse(call, error.InvalidBody, "Parameter `collection_name` is required.", .{});
            if (!server.validName(alias)) return error.InvalidName;
            if (namespace.collections.contains(alias)) return refuse(call, error.Exists, "Name `{s}` already exists as a collection.", .{alias});
            if (namespace.damaged.contains(alias)) return error.Unavailable;
            // Whoever may use the alias uses the collection, so it cannot be given to one the
            // key does not reach.
            if (!server.allows(access.collections, body.collection_name)) return refuse(call, error.Forbidden, "This key does not reach the collection `{s}`.", .{body.collection_name});
            // The collection need not be there yet: until it is, the alias finds nothing.
            if (!server.validName(body.collection_name)) return error.InvalidName;
            try node.setAlias(namespace, alias, body.collection_name);
            try node.save();
            try server.text(res, "{\"collection_name\":");
            try server.string(res, body.collection_name);
            try server.text(res, ",\"name\":");
            try server.string(res, alias);
            try server.text(res, "}");
        },
        .DELETE => {
            const pair = namespace.aliases.fetchRemove(alias) orelse return refuse(call, error.NotFound, "Not Found", .{});
            try server.text(res, "{\"collection_name\":");
            try server.string(res, pair.value);
            try server.text(res, ",\"name\":");
            try server.string(res, alias);
            try server.text(res, "}");
            node.gpa.free(pair.key);
            node.gpa.free(pair.value);
            try node.save();
        },
        else => return error.MethodNotAllowed,
    }
}

// ---- What the node says of itself ----

fn numbers(call: *Call, stats: bool) !void {
    const node = call.node;
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
    }
    const m = &node.metrics;
    if (stats) {
        const uptime_ns = @max(@as(u64, 1_000_000), http.io.monotonicNs() -| node.started_ns);
        const uptime_s: f64 = @as(f64, @floatFromInt(uptime_ns)) / std.time.ns_per_s;
        const total_req = m.totalRequests();
        const total_searches = m.totalSearches() + m.totalCacheHits();
        return out(call, "{{\"search_requests_per_second\":{d:.2},\"total_requests_per_second\":{d:.2},\"total_requests\":{d},\"cache_hits\":{d},\"rate_limited\":{d}}}", .{
            @as(f64, @floatFromInt(total_searches)) / uptime_s,
            @as(f64, @floatFromInt(total_req)) / uptime_s,
            total_req,
            m.totalCacheHits(),
            m.limited.load(.monotonic),
        });
    }
    const rss = std.posix.getrusage(0).maxrss * @as(isize, if (@import("builtin").os.tag == .macos) 1 else 1024);
    try out(call, "{{\"system_memory_used_bytes\":\"{d}\",\"typesense_memory_active_bytes\":\"{d}\",\"typesense_memory_resident_bytes\":\"{d}\",\"cache_bytes\":\"{d}\"}}", .{ rss, rss, rss, node.cache_used.load(.monotonic) });
}

const testing = std.testing;

test "a filter is read as Typesense writes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const declared = Declared{ .fields = &.{
        .{ .name = "country", .type = "string", .facet = true },
        .{ .name = "tags", .type = "string[]", .facet = true },
        .{ .name = "n", .type = "int32" },
        .{ .name = "price", .type = "float" },
        .{ .name = "open", .type = "bool" },
        .{ .name = "at", .type = "geopoint" },
        .{ .name = "title", .type = "string" },
    } };
    const cases = [_][2][]const u8{
        .{ "country:=dk", "country = \"dk\"" },
        .{ "country:dk && n:>5", "country HAS \"dk\" AND n > 5" },
        .{ "tags:[a b, `c`] || title: New York", "(tags HAS \"a b\" OR tags HAS \"c\") OR title HAS \"New York\"" },
        .{ "country:=`Store \"K\"` || n:<=3", "country = \"Store \\\"K\\\"\" OR n <= 3" },
        .{ "country:=[dk, `se no`]", "(country = \"dk\" OR country = \"se no\")" },
        .{ "country:!=[dk,se]", "NOT (country = \"dk\" OR country = \"se\")" },
        .{ "country:!=dk", "country != \"dk\"" },
        .{ "n:[1..5, 9]", "((n >= 1 AND n <= 5) OR n = 9)" },
        .{ "(country:=New York && open:true) || price:>=1.5", "(country = \"New York\" AND open = true) OR price >= 1.5" },
        .{ "at:(55.5, 12.5, 2 km)", "geo_radius(at, 55.5, 12.5, 2000)" },
        .{ "at:(56, 12, 56, 13, 55, 13, 55, 12) && n:=1", "geo_box(at, 55, 12, 56, 13) AND n = 1" },
    };
    for (cases) |case| {
        var translator = Translator{ .arena = arena, .text = case[0], .declared = declared };
        try translator.either();
        try testing.expectEqual(case[0].len, translator.at);
        try testing.expectEqualStrings(case[1], translator.to.items);
        _ = try search.filter.parse(arena, translator.to.items, null);
    }
    for ([_][]const u8{ "nowhere:=1", "country", "n:[", "at:(1,2,3,4,5,6)", "(n:=1", "n:=1 &&" }) |bad| {
        var translator = Translator{ .arena = arena, .text = bad, .declared = declared };
        const failed = if (translator.either()) translator.at != bad.len else |_| true;
        try testing.expect(failed);
    }
}

const Tester = server.Tester;
const expectStatus = server.expectStatus;

const films =
    \\{"name":"films","fields":[{"name":"title","type":"string"},{"name":"maker","type":"string","facet":true},{"name":"year","type":"int32"},{"name":"id","type":"string"}],"default_sorting_field":"year"}
;
const film_lines =
    \\{"id":"1","title":"Stalker","maker":"Tarkovsky","year":1979}
    \\{"id":"2","title":"Solaris","maker":"Tarkovsky","year":1972}
    \\{"id":"3","title":"Ran","maker":"Kurosawa","year":1985}
    \\{"id":"4","title":"Ikiru","maker":"Kurosawa","year":1952}
;

fn valueIn(arena: Allocator, body: []const u8, member: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, body, .{});
    return parsed.object.get(member).?.string;
}

test "what is made the Typesense way is there after the node is opened again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var key: []const u8 = "";
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", films), &t);
        try testing.expect(!t.has("\"name\":\"id\""));
        try expectStatus(409, try t.call(.POST, "/collections", "root-key", films), &t);
        try testing.expect(t.has("{\"message\":\"A collection with name `films` already exists.\"}"));
        try expectStatus(200, try t.call(.POST, "/collections/films/documents/import", "root-key", film_lines), &t);
        try testing.expectEqualStrings("{\"success\":true}\n{\"success\":true}\n{\"success\":true}\n{\"success\":true}", t.body);
        try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"description\":\"s\",\"actions\":[\"documents:search\"],\"collections\":[\"films\"]}"), &t);
        key = try valueIn(arena, t.body, "value");
        try expectStatus(200, try t.call(.PUT, "/synonym_sets/words", "root-key", "{\"items\":[{\"id\":\"a\",\"root\":\"zone\",\"synonyms\":[\"stalker\"]}]}"), &t);
        try expectStatus(200, try t.call(.PATCH, "/collections/films", "root-key", "{\"synonym_sets\":[\"words\"]}"), &t);
        try expectStatus(200, try t.call(.PUT, "/presets/old", "root-key", "{\"value\":{\"query_by\":\"title\",\"filter_by\":\"year:<1975\"}}"), &t);
        try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=zone&query_by=title", key, ""), &t);
        try testing.expect(t.has("\"found\":1,") and t.has("Stalker"));
    }
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(200, try t.call(.GET, "/collections/films", "root-key", ""), &t);
    try testing.expect(t.has("\"default_sorting_field\":\"year\"") and t.has("\"num_documents\":4") and t.has("\"synonym_sets\":[\"words\"]"));
    try testing.expect(t.has("\"name\":\"maker\",\"optional\":false,\"sort\":false"));
    // The key, the synonyms and the preset are as they were.
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=zone&query_by=title", key, ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("Stalker"));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&preset=old", key, ""), &t);
    try testing.expect(t.has("\"found\":2,") and t.has("Solaris") and t.has("Ikiru"));
    try expectStatus(403, try t.call(.POST, "/collections/films/documents", key, "{\"id\":\"9\",\"title\":\"x\",\"maker\":\"y\",\"year\":1}"), &t);
    try expectStatus(403, try t.call(.GET, "/keys", key, ""), &t);

    // A scoped key: what it fixes is added to what the search asks, in both ways of asking.
    const scoped_key = try scopedKey(arena, key, "{\"filter_by\":\"maker:=Kurosawa\"}");
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&query_by=title", scoped_key, ""), &t);
    try testing.expect(t.has("\"found\":2,") and t.has("Ran") and t.has("Ikiru"));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&query_by=title&filter_by=year:>1980", scoped_key, ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("Ran"));
    try expectStatus(200, try t.call(.POST, "/multi_search", scoped_key, "{\"searches\":[{\"collection\":\"films\",\"q\":\"*\",\"filter_by\":\"maker:=Tarkovsky\"}]}"), &t);
    try testing.expect(t.has("\"found\":0,"));
    // It is no key for the node's own API, where what it fixes would not be read.
    try expectStatus(401, try t.call(.GET, "/v1/collections/films/search?q=", scoped_key, ""), &t);
    try expectStatus(401, try t.call(.GET, "/v1/collections/films", scoped_key, ""), &t);
    // One signed with another key, one changed after it was signed, and one past its time.
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", try scopedKey(arena, "abcd-not-the-key", "{}"), ""), &t);
    const forged = try arena.dupe(u8, try scopedKey(arena, key, "{\"filter_by\":\"maker:=Kurosawa\"}"));
    forged[forged.len - 6] = if (forged[forged.len - 6] == 'A') 'B' else 'A';
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", forged, ""), &t);
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", try scopedKey(arena, key, "{\"expires_at\":1000}"), ""), &t);
    // A scoped key of a key that can write is none: it could be made to reach past its key.
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"actions\":[\"documents:search\",\"documents:create\"],\"collections\":[\"films\"]}"), &t);
    const writer = try valueIn(arena, t.body, "value");
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", try scopedKey(arena, writer, "{}"), ""), &t);
    // A key that is taken away takes its scoped keys with it.
    try expectStatus(200, try t.call(.GET, "/keys", "root-key", ""), &t);
    try testing.expect(!t.has(key) and t.has(key[0..4]));
    const id = id: {
        var all = node.keys.valueIterator();
        while (all.next()) |slot| if (eql(u8, slot.*.secret, key)) break :id try arena.dupe(u8, slot.*.id);
        unreachable;
    };
    try expectStatus(200, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/keys/{s}", .{id}), "root-key", ""), &t);
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", key, ""), &t);
    try expectStatus(401, try t.call(.GET, "/collections/films/documents/search?q=*", scoped_key, ""), &t);
}

test "a scoped key is known again, or names its key, among many keys that begin alike" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", films), &t);
    try expectStatus(200, try t.call(.POST, "/collections/films/documents/import", "root-key", film_lines), &t);
    const key = "searchhq_pk_7";
    const many = 40;
    for (0..many) |n| {
        try expectStatus(201, try t.call(.POST, "/keys", "root-key", try std.fmt.allocPrint(arena, "{{\"value\":\"searchhq_pk_{d}\",\"actions\":[\"documents:search\"],\"collections\":[\"films\"]}}", .{n})), &t);
    }
    const ids = ids: {
        var found: [2][]const u8 = undefined;
        for (&found, [_][]const u8{ key, "searchhq_pk_8" }) |*id, secret| {
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(secret, &hash, .{});
            // Whoever holds the key can work out its id.
            id.* = try arena.dupe(u8, &std.fmt.bytesToHex(hash[0..6].*, .lower));
            try expectStatus(200, try t.call(.GET, try std.fmt.allocPrint(arena, "/keys/{s}", .{id.*}), "root-key", ""), &t);
        }
        break :ids found;
    };
    const tried = &node.signers.tried;
    const ask = "/collections/films/documents/search?q=*&query_by=title";

    // Two of one key, told apart: each is looked for once.
    const kurosawa = try scopedKey(arena, key, "{\"filter_by\":\"maker:=Kurosawa\"}");
    const newer = try scopedKey(arena, key, "{\"filter_by\":\"year:>1980\"}");
    for ([_][]const u8{ kurosawa, newer }) |one| try expectStatus(200, try t.call(.GET, ask, one, ""), &t);
    const looked = tried.load(.monotonic);
    try testing.expect(looked >= 2 and looked <= 2 * many);
    for (0..3) |_| {
        try expectStatus(200, try t.call(.GET, ask, kurosawa, ""), &t);
        try testing.expect(t.has("\"found\":2,") and t.has("Ikiru"));
        try expectStatus(200, try t.call(.GET, ask, newer, ""), &t);
        try testing.expect(t.has("\"found\":1,") and t.has("Ran"));
    }
    try testing.expectEqual(looked, tried.load(.monotonic));

    // One that names its key is compared with that key alone, real or not.
    const named = try scopedKey(arena, key, try std.fmt.allocPrint(arena, "{{\"key_id\":\"{s}\",\"filter_by\":\"maker:=Kurosawa\"}}", .{ids[0]}));
    try expectStatus(200, try t.call(.GET, ask, named, ""), &t);
    try testing.expect(t.has("\"found\":2,") and !t.has("key_id"));
    try testing.expectEqual(looked + 1, tried.load(.monotonic));
    const of_another = try scopedKey(arena, key, try std.fmt.allocPrint(arena, "{{\"key_id\":\"{s}\"}}", .{ids[1]}));
    try expectStatus(401, try t.call(.GET, ask, of_another, ""), &t);
    try expectStatus(401, try t.call(.GET, ask, try scopedKey(arena, key, "{\"key_id\":\"nobody\"}"), ""), &t);
    try testing.expectEqual(looked + 2, tried.load(.monotonic));

    // One that is not real is not remembered as if it were.
    for (0..2) |_| try expectStatus(401, try t.call(.GET, ask, try scopedKey(arena, "searchhq_pk_none", "{}"), ""), &t);

    // Known or named, it goes with its key.
    try expectStatus(200, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/keys/{s}", .{ids[0]}), "root-key", ""), &t);
    for ([_][]const u8{ kurosawa, newer, named }) |one| try expectStatus(401, try t.call(.GET, ask, one, ""), &t);
}

test "a change of fields makes the collection again and keeps its documents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"films\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"year\",\"type\":\"int32\"}]}"), &t);
        try expectStatus(200, try t.call(.POST, "/collections/films/documents/import", "root-key", film_lines), &t);
        try expectStatus(200, try t.call(.PUT, "/aliases/live", "root-key", "{\"collection_name\":\"films\"}"), &t);
        try expectStatus(400, try t.call(.GET, "/collections/films/documents/search?q=*&filter_by=maker:=Kurosawa", "root-key", ""), &t);
        try testing.expect(t.has("Could not find a filter field named `maker` in the schema."));
        try expectStatus(400, try t.call(.PATCH, "/collections/films", "root-key", "{\"fields\":[{\"name\":\"title\",\"type\":\"string\",\"facet\":true}]}"), &t);
        try testing.expect(t.has("drop it first"));
        try expectStatus(200, try t.call(.PATCH, "/collections/films", "root-key", "{\"fields\":[{\"name\":\"maker\",\"type\":\"string\",\"facet\":true,\"optional\":true},{\"name\":\"year\",\"drop\":true}]}"), &t);
        // The documents are as they were put; what is read of them is what is declared now.
        try expectStatus(200, try t.call(.GET, "/collections/live/documents/search?q=*&filter_by=maker:=Kurosawa&facet_by=maker", "root-key", ""), &t);
        try testing.expect(t.has("\"found\":2,") and t.has("\"year\":1985") and t.has("{\"count\":2,\"highlighted\":\"Kurosawa\",\"value\":\"Kurosawa\"}"));
        try expectStatus(404, try t.call(.GET, "/collections/films/documents/search?q=*&sort_by=year:asc", "root-key", ""), &t);
        try expectStatus(200, try t.call(.GET, "/collections/films", "root-key", ""), &t);
        try testing.expect(t.has("\"num_documents\":4") and !t.has("\"name\":\"year\""));
        try expectStatus(201, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":\"5\",\"title\":\"Dersu Uzala\",\"maker\":\"Kurosawa\"}"), &t);
        // Nothing of the one that was replaced is left on disk.
        node.chores.settle();
        var dir = try tmp.dir.openDir(testing.io, "node/default", .{ .iterate = true });
        defer dir.close(testing.io);
        var entries = dir.iterate();
        while (try entries.next(testing.io)) |found| try testing.expect(found.name[0] != '.');
    }
    // A stop between putting the old one aside and giving the new one its name: the old one
    // is the collection. A stop before that: what was being made is cleared away.
    {
        var dir = try tmp.dir.openDir(testing.io, "node/default", .{});
        defer dir.close(testing.io);
        try dir.rename("films", dir, ".swap-aside-1-films", testing.io);
        try dir.createDirPath(testing.io, ".rebuild-1-films/x");
        try dir.createDirPath(testing.io, ".rebuild-other");
    }
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(200, try t.call(.GET, "/collections/live/documents/search?q=*&filter_by=maker:=Kurosawa", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":3,"));
    var dir = try tmp.dir.openDir(testing.io, "node/default", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |found| try testing.expect(found.name[0] != '.');
}

test "documents by the Typesense API: each way of putting one, and taking them away" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", films), &t);
    try expectStatus(201, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":\"1\",\"title\":\"Stalker\",\"maker\":\"Tarkovsky\",\"year\":1979}"), &t);
    try expectStatus(409, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":\"1\",\"title\":\"Stalker\",\"maker\":\"Tarkovsky\",\"year\":1979}"), &t);
    try expectStatus(400, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":\"2\",\"title\":\"Solaris\",\"maker\":\"Tarkovsky\",\"year\":\"early\"}"), &t);
    try testing.expectEqualStrings("{\"message\":\"Field `year` must be an int32.\"}", t.body);
    try expectStatus(400, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":2,\"title\":\"Solaris\",\"maker\":\"Tarkovsky\",\"year\":1972}"), &t);
    try expectStatus(404, try t.call(.POST, "/collections/films/documents?action=update", "root-key", "{\"id\":\"2\",\"year\":1972}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/films/documents?action=emplace", "root-key", "{\"id\":\"2\",\"title\":\"Solaris\",\"maker\":\"Tarkovsky\",\"year\":1971}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/films/documents?action=update", "root-key", "{\"id\":\"2\",\"year\":1972}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/2", "root-key", ""), &t);
    try testing.expect(t.has("\"title\":\"Solaris\"") and t.has("\"year\":1972"));
    // One with no id is given one, and is found by it.
    try expectStatus(201, try t.call(.POST, "/collections/films/documents", "root-key", "{\"title\":\"Ran\",\"maker\":\"Kurosawa\",\"year\":1985}"), &t);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const given = try valueIn(arena_state.allocator(), t.body, "id");
    try expectStatus(200, try t.call(.GET, try std.fmt.allocPrint(arena_state.allocator(), "/collections/films/documents/{s}", .{given}), "root-key", ""), &t);
    try testing.expect(t.has("\"title\":\"Ran\""));
    try expectStatus(400, try t.call(.DELETE, "/collections/films/documents", "root-key", ""), &t);
    try expectStatus(200, try t.call(.DELETE, "/collections/films/documents?filter_by=maker:=Tarkovsky", "root-key", ""), &t);
    try testing.expectEqualStrings("{\"num_deleted\":2}", t.body);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/export", "root-key", ""), &t);
    try testing.expect(t.has("Ran") and !t.has("Solaris") and std.mem.count(u8, t.body, "\n") == 0);
    try expectStatus(200, try t.call(.DELETE, "/collections/films/documents?truncate=true", "root-key", ""), &t);
    try testing.expectEqualStrings("{\"num_deleted\":1}", t.body);
    try expectStatus(404, try t.call(.DELETE, "/collections/films/documents/1", "root-key", ""), &t);
    try expectStatus(200, try t.call(.DELETE, "/collections/films", "root-key", ""), &t);
    try expectStatus(404, try t.call(.GET, "/collections/films", "root-key", ""), &t);
}

test "words: in filters, marked in what is found, left out, and meaning the same" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"films","fields":[{"name":"title","type":"string"},{"name":"maker","type":"string","facet":true},{"name":"tags","type":"string[]","facet":true},{"name":"year","type":"int32","facet":true}]}
    ), &t);
    try expectStatus(200, try t.call(.POST, "/collections/films/documents/import", "root-key",
        \\{"id":"1","title":"The Sacrifice","maker":"Andrei Tarkovsky","tags":["slow cinema","drama"],"year":1986}
        \\{"id":"2","title":"Solaris","maker":"Andrei Tarkovsky","tags":["science fiction"],"year":1972}
        \\{"id":"3","title":"Seven Samurai","maker":"Akira Kurosawa","tags":["drama","samurai"],"year":1954}
        \\{"id":"4","title":"The Seventh Seal","maker":"Ingmar Bergman","tags":["drama"],"year":1957}
    ), &t);
    const found = struct {
        fn of(tester: *Tester, comptime query: []const u8, comptime ids: []const []const u8) !void {
            try expectStatus(200, try tester.call(.GET, "/collections/films/documents/search?sort_by=year:asc&" ++ query, "root-key", ""), tester);
            comptime var want: []const u8 = "\"found\":" ++ std.fmt.comptimePrint("{d}", .{ids.len}) ++ ",\"hits\":[";
            _ = &want;
            testing.expect(tester.has(want)) catch |err| {
                std.debug.print("{s}\n{s}\n", .{ query, tester.body });
                return err;
            };
            var at: usize = 0;
            inline for (ids) |id| {
                const place = std.mem.indexOfPos(u8, tester.body, at, "\"id\":\"" ++ id ++ "\"") orelse {
                    std.debug.print("{s}: no {s} after {d}\n{s}\n", .{ query, id, at, tester.body });
                    return error.TestExpectedEqual;
                };
                at = place;
            }
        }
    }.of;
    // A string is asked for its words, or with `=` for the whole of it.
    try found(&t, "q=*&filter_by=maker:tarkovsky", &.{ "2", "1" });
    try found(&t, "q=*&filter_by=maker:=tarkovsky", &.{});
    try found(&t, "q=*&filter_by=maker:=Andrei%20Tarkovsky", &.{ "2", "1" });
    try found(&t, "q=*&filter_by=tags:cinema", &.{"1"});
    try found(&t, "q=*&filter_by=title:%5Bsamurai,solaris%5D", &.{ "3", "2" });
    try found(&t, "q=*&filter_by=title:the%20%26%26%20tags:drama", &.{ "4", "1" });
    try found(&t, "q=*&filter_by=title:sev", &.{});

    // What was asked for is marked: a word, the start of one, one of a list.
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=samurai&query_by=title,tags", "root-key", ""), &t);
    try testing.expect(t.has("\"highlight\":{\"title\":{\"matched_tokens\":[\"Samurai\"],\"snippet\":\"Seven <mark>Samurai</mark>\"},\"tags\":[{\"matched_tokens\":[],\"snippet\":\"drama\"},{\"matched_tokens\":[\"samurai\"],\"snippet\":\"<mark>samurai</mark>\"}]}"));
    try testing.expect(t.has("{\"field\":\"tags\",\"indices\":[1],\"matched_tokens\":[[\"samurai\"]],\"snippets\":[\"<mark>samurai</mark>\"]}"));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=sola&query_by=title&highlight_start_tag=%5B&highlight_end_tag=%5D&highlight_full_fields=title", "root-key", ""), &t);
    try testing.expect(t.has("\"snippet\":\"[Sola]ris\",\"value\":\"[Sola]ris\""));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*", "root-key", ""), &t);
    try testing.expect(t.has("\"highlight\":{},\"highlights\":[]"));

    // A facet's values, searched.
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&facet_by=tags&facet_query=tags:sci", "root-key", ""), &t);
    try testing.expect(t.has("\"counts\":[{\"count\":1,\"highlighted\":\"<mark>sci</mark>ence fiction\",\"value\":\"science fiction\"}]"));
    try expectStatus(400, try t.call(.GET, "/collections/films/documents/search?q=*&facet_by=tags&facet_query=maker:a", "root-key", ""), &t);
    // A number counted by ranges, each up to and not including its second bound.
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&facet_by=maker,year(fifties:%5B1950,1960%5D,later:%5B1960,%5D,never:%5B2000,2010%5D)", "root-key", ""), &t);
    try testing.expect(t.has("{\"counts\":[{\"count\":2,\"highlighted\":\"\",\"value\":\"fifties\"},{\"count\":2,\"highlighted\":\"\",\"value\":\"later\"}],\"field_name\":\"year\",\"sampled\":false,\"stats\":{\"avg\":1967.25,\"max\":1986,\"min\":1954,\"sum\":7869,\"total_values\":2}}"));
    try testing.expect(std.mem.indexOf(u8, t.body, "\"field_name\":\"maker\"").? < std.mem.indexOf(u8, t.body, "\"field_name\":\"year\"").?);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&facet_by=year(fifties:%5B1950,1960%5D),maker", "root-key", ""), &t);
    try testing.expect(std.mem.indexOf(u8, t.body, "\"field_name\":\"maker\"").? > std.mem.indexOf(u8, t.body, "\"field_name\":\"year\"").?);
    try testing.expect(t.has("\"field_name\":\"maker\""));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*&filter_by=maker:tarkovsky&facet_by=year(old:%5B,1980%5D)", "root-key", ""), &t);
    try testing.expect(t.has("{\"count\":1,\"highlighted\":\"\",\"value\":\"old\"}"));
    try expectStatus(400, try t.call(.GET, "/collections/films/documents/search?q=*&facet_by=maker(a:%5B1,2%5D)", "root-key", ""), &t);

    // Words a search is told to leave out.
    try expectStatus(200, try t.call(.PUT, "/stopwords/common", "root-key", "{\"stopwords\":[\"the\",\"of\"]}"), &t);
    try testing.expectEqualStrings("{\"id\":\"common\",\"stopwords\":[\"the\",\"of\"]}", t.body);
    try found(&t, "q=the%20solaris&query_by=title&drop_tokens_threshold=0", &.{});
    try found(&t, "q=the%20solaris&query_by=title&drop_tokens_threshold=0&stopwords=common", &.{"2"});
    try expectStatus(200, try t.call(.GET, "/stopwords", "root-key", ""), &t);
    try testing.expect(t.has("{\"stopwords\":[{\"id\":\"common\""));

    // Words that mean the same, of more than one word, either way round.
    try expectStatus(200, try t.call(.PUT, "/synonym_sets/films-same", "root-key", "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"sci fi\",\"solaris\"]},{\"id\":\"b\",\"root\":\"sword film\",\"synonyms\":[\"samurai\",\"seal\"]},{\"id\":\"c\",\"root\":\"seven wonders\",\"synonyms\":[\"solaris\"]}]}"), &t);
    try expectStatus(200, try t.call(.PATCH, "/collections/films", "root-key", "{\"synonym_sets\":[\"films-same\"]}"), &t);
    try found(&t, "q=sci%20fi&query_by=title", &.{"2"});
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=sci%20fi&query_by=title", "root-key", ""), &t);
    try testing.expect(t.has("<mark>Solaris</mark>"));
    try found(&t, "q=sword%20film&query_by=title", &.{ "3", "4" });
    // No word is left out of one wording while another finds something with all of its own.
    try found(&t, "q=seven%20wonders&query_by=title", &.{"2"});
    // One way only, with a root.
    try found(&t, "q=samurai&query_by=title&num_typos=0", &.{"3"});
    try found(&t, "q=sword%20film&query_by=title&enable_synonyms=false&drop_tokens_threshold=0", &.{});
    // Exact counts, facets, and group_by across multi-word synonym variants (including overlap past per_page).
    try expectStatus(200, try t.call(.PUT, "/synonym_sets/films-same", "root-key", "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"sci fi\",\"solaris\"]},{\"id\":\"b\",\"root\":\"sword film\",\"synonyms\":[\"samurai\",\"seal\"]},{\"id\":\"c\",\"root\":\"seven wonders\",\"synonyms\":[\"solaris\"]},{\"id\":\"d\",\"root\":\"classic cinema\",\"synonyms\":[\"the\",\"seven\",\"solaris\"]}]}"), &t);
    // "classic cinema" expands to "the" (docs 1,4), "seven" (docs 3,4), "solaris" (doc 2) -> 4 unique docs even with per_page=1!
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=classic%20cinema&query_by=title&per_page=1&facet_by=maker", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":4,"));
    try testing.expect(t.has("\"value\":\"Andrei Tarkovsky\"") and t.has("\"count\":2,"));
    try testing.expect(t.has("\"value\":\"Akira Kurosawa\"") and t.has("\"value\":\"Ingmar Bergman\""));
    // group_by works across multi-word synonym variants with exact group count!
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=classic%20cinema&query_by=title&group_by=maker&group_limit=1", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":3,") and t.has("\"found_docs\":4,") and t.has("\"grouped_hits\":["));

    // An alias may come before its collection.
    try expectStatus(200, try t.call(.PUT, "/aliases/soon", "root-key", "{\"collection_name\":\"later\"}"), &t);
    try expectStatus(404, try t.call(.GET, "/collections/soon/documents/search?q=*", "root-key", ""), &t);

    // A curation is read only in its time.
    try expectStatus(200, try t.call(.PUT, "/curation_sets/films-rules", "root-key", "{\"items\":[{\"id\":\"past\",\"rule\":{\"query\":\"solaris\",\"match\":\"exact\"},\"excludes\":[{\"id\":\"2\"}],\"effective_to_ts\":1000},{\"id\":\"tagged\",\"rule\":{\"query\":\"seven\",\"match\":\"exact\",\"tags\":[\"promo\"]},\"excludes\":[{\"id\":\"3\"}]}]}"), &t);
    try expectStatus(200, try t.call(.PATCH, "/collections/films", "root-key", "{\"curation_sets\":[\"films-rules\"]}"), &t);
    try found(&t, "q=solaris&query_by=title", &.{"2"});
    try found(&t, "q=seven&query_by=title&prefix=false&num_typos=0", &.{"3"});
    try found(&t, "q=seven&query_by=title&prefix=false&num_typos=0&curation_tags=promo", &.{});

    // What a curation leaves out is not counted, on whichever page it would have been; and
    // a pin is asked to pass the filter only when the curation or the search says so.
    try expectStatus(200, try t.call(.PUT, "/curation_sets/films-rules", "root-key", "{\"items\":[{\"id\":\"less\",\"rule\":{\"query\":\"the\",\"match\":\"exact\"},\"excludes\":[{\"id\":\"4\"}]},{\"id\":\"first\",\"rule\":{\"query\":\"samurai\",\"match\":\"exact\"},\"includes\":[{\"id\":\"2\",\"position\":1}]}]}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=the&query_by=title&prefix=false&num_typos=0&sort_by=year:desc&per_page=1", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("The Sacrifice"));
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=the&query_by=title&prefix=false&num_typos=0&sort_by=year:desc&per_page=1&page=2", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,\"hits\":[]"));
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0", &.{ "2", "3" });
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0&filter_by=year:%3C1960", &.{ "2", "3" });
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0&filter_by=year:%3C1960&filter_curated_hits=true", &.{"3"});
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0&filter_by=year:%3E1960&filter_curated_hits=true", &.{"2"});

    // Curation rules with {field} placeholders (dynamic filtering + remove_matched_tokens + replace_query).
    try expectStatus(200, try t.call(.PUT, "/curation_sets/films-rules", "root-key", "{\"items\":[{\"id\":\"by-maker\",\"rule\":{\"query\":\"films by {maker}\",\"match\":\"exact\"},\"filter_by\":\"maker:={maker}\",\"remove_matched_tokens\":true},{\"id\":\"by-tag\",\"rule\":{\"query\":\"{tags}\",\"match\":\"contains\"},\"filter_by\":\"tags:={tags}\",\"remove_matched_tokens\":true},{\"id\":\"watch-maker\",\"rule\":{\"query\":\"watch {maker}\",\"match\":\"exact\"},\"filter_by\":\"maker:={maker}\",\"replace_query\":\"{maker}\"}]}"), &t);
    try found(&t, "q=films%20by%20andrei%20tarkovsky&query_by=title", &.{ "2", "1" });
    try found(&t, "q=films%20by%20unknown%20director&query_by=title&drop_tokens_threshold=0", &.{});
    try found(&t, "q=drama%20sacrifice&query_by=title", &.{"1"});
    try found(&t, "q=science%20fiction%20solaris&query_by=title", &.{"2"});
    try found(&t, "q=watch%20akira%20kurosawa&query_by=maker", &.{"3"});

    // Curation stop_processing=false chains multiple matching rules, and combined query + filter_by requires both.
    try expectStatus(200, try t.call(.PUT, "/curation_sets/films-rules", "root-key", "{\"items\":[{\"id\":\"drop-4\",\"rule\":{\"query\":\"the\",\"match\":\"exact\"},\"excludes\":[{\"id\":\"4\"}],\"stop_processing\":false,\"metadata\":{\"banner\":\"classic\"}},{\"id\":\"pin-2\",\"rule\":{\"query\":\"the\",\"match\":\"exact\"},\"includes\":[{\"id\":\"2\",\"position\":1}],\"metadata\":{\"promo\":true}},{\"id\":\"both\",\"rule\":{\"query\":\"samurai\",\"match\":\"exact\",\"filter_by\":\"year:>1950\"},\"includes\":[{\"id\":\"2\",\"position\":1}]}]}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=the&query_by=title&prefix=false&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"metadata\":{\"banner\":\"classic\"}"));
    try found(&t, "q=the&query_by=title&prefix=false&num_typos=0", &.{ "2", "1" });
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0&filter_by=year:>1950", &.{ "2", "3" });
    try found(&t, "q=samurai&query_by=title&prefix=false&num_typos=0&filter_by=year:<1960", &.{"3"});
}

test "stemming and locale in Typesense schema, search, highlight, and PATCH" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"articles\",\"fields\":[{\"name\":\"body\",\"type\":\"string\",\"stem\":true,\"locale\":\"en-US\"}]}"), &t);
    try testing.expect(t.has("\"stem\":true") and t.has("\"locale\":\"en-US\""));
    try expectStatus(200, try t.call(.GET, "/collections/articles", "root-key", ""), &t);
    try testing.expect(t.has("\"stem\":true"));

    try expectStatus(201, try t.call(.POST, "/collections/articles/documents", "root-key", "{\"id\":\"1\",\"body\":\"The programmers are running fast searches\"}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/articles/documents", "root-key", "{\"id\":\"2\",\"body\":\"Quiet mountain lake\"}"), &t);

    // Stemmed search matches inflections even with exact matching (no prefix, no typos).
    try expectStatus(200, try t.call(.GET, "/collections/articles/documents/search?q=searching&query_by=body&prefix=false&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\"") and t.has("<mark>searches</mark>"));

    // PATCH enabling stem on a non-stemmed collection triggers rebuild and starts matching inflections.
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"notes\",\"fields\":[{\"name\":\"text\",\"type\":\"string\"}]}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/notes/documents", "root-key", "{\"id\":\"1\",\"text\":\"searching databases\"}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/notes/documents/search?q=searches&query_by=text&prefix=false&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":0,"));
    try expectStatus(200, try t.call(.PATCH, "/collections/notes", "root-key", "{\"fields\":[{\"name\":\"text\",\"drop\":true},{\"name\":\"text\",\"type\":\"string\",\"stem\":true,\"locale\":\"en\"}]}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/notes/documents/search?q=searches&query_by=text&prefix=false&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\""));
}

test "infix search: always, fallback, off, schema gating, and highlighting" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"places\",\"fields\":[{\"name\":\"name\",\"type\":\"string\",\"infix\":true},{\"name\":\"code\",\"type\":\"string\",\"infix\":false}]}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/places/documents", "root-key", "{\"id\":\"1\",\"name\":\"Airport Terminal\",\"code\":\"AP-100\"}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/places/documents", "root-key", "{\"id\":\"2\",\"name\":\"Portable Harbor\",\"code\":\"PT-200\"}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/places/documents", "root-key", "{\"id\":\"3\",\"name\":\"Passport Control\",\"code\":\"PP-300\"}"), &t);

    // Default infix=off only matches prefix ("Portable").
    try expectStatus(200, try t.call(.GET, "/collections/places/documents/search?q=port&query_by=name&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"2\""));

    // infix=always finds prefix + substring matches ("Airport", "Portable", "Passport") and highlights matched tokens.
    try expectStatus(200, try t.call(.GET, "/collections/places/documents/search?q=port&query_by=name&infix=always&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":3,") and t.has("<mark>Airport</mark>") and t.has("<mark>Passport</mark>"));

    // infix=fallback does NOT expand when a prefix hit exists ("port" -> only doc 2),
    // and DOES expand when nothing matches as prefix/exact ("minal" -> "Terminal", doc 1).
    try expectStatus(200, try t.call(.GET, "/collections/places/documents/search?q=port&query_by=name&infix=fallback&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"2\""));
    try expectStatus(200, try t.call(.GET, "/collections/places/documents/search?q=minal&query_by=name&infix=fallback&num_typos=0", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\"") and t.has("<mark>Terminal</mark>"));

    // Fields with infix=false in schema reject explicit infix=always/fallback with 400 (matching Typesense 30.2).
    try expectStatus(200, try t.call(.GET, "/collections/places/documents/search?q=100&query_by=code&infix=off&num_typos=0&prefix=false", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,"));
    try expectStatus(400, try t.call(.GET, "/collections/places/documents/search?q=00&query_by=code&infix=always&num_typos=0", "root-key", ""), &t);

    // Invalid infix mode returns 400.
    try expectStatus(400, try t.call(.GET, "/collections/places/documents/search?q=port&query_by=name&infix=bogus", "root-key", ""), &t);
}

test "nested fields: object, object[], dotted search/filter/facet/sort/highlight" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    // Declaring `object` without `enable_nested_fields: true` is rejected with 400.
    try expectStatus(400, try t.call(.POST, "/collections", "root-key", "{\"name\":\"bad\",\"fields\":[{\"name\":\"author\",\"type\":\"object\"}]}"), &t);

    // Collection with nested object, object[], and explicit dotted fields.
    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"books","enable_nested_fields":true,"fields":[
        \\  {"name":"title","type":"string"},
        \\  {"name":"author","type":"object"},
        \\  {"name":"author.name","type":"string","optional":true},
        \\  {"name":"author.age","type":"int32","optional":true,"facet":true},
        \\  {"name":"author.country","type":"string","optional":true,"facet":true},
        \\  {"name":"chapters","type":"object[]","optional":true},
        \\  {"name":"chapters.title","type":"string[]","optional":true},
        \\  {"name":"chapters.tag","type":"string[]","optional":true,"facet":true}
        \\]}
    ), &t);
    try testing.expect(t.has("\"enable_nested_fields\":true"));

    try expectStatus(201, try t.call(.POST, "/collections/books/documents", "root-key",
        \\{"id":"1","title":"Sculpting in Time","author":{"name":"Andrei Tarkovsky","age":54,"country":"USSR"},"chapters":[{"title":"The Beginning","tag":"theory"},{"title":"Cinema Image","tag":"art"}]}
    ), &t);
    try expectStatus(201, try t.call(.POST, "/collections/books/documents", "root-key",
        \\{"id":"2","title":"Something Like an Autobiography","author":{"name":"Akira Kurosawa","age":72,"country":"Japan"},"chapters":[{"title":"Rashomon Gate","tag":"memoir"}]}
    ), &t);

    // Search dotted text field + highlight nested field.
    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=tarkovsky&query_by=author.name", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\"") and t.has("<mark>Tarkovsky</mark>"));

    // Search whole `object` field + nested highlight.
    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=kurosawa&query_by=author", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"2\"") and t.has("<mark>Kurosawa</mark>"));

    // Search dotted `object[]` subfield (`chapters.title`).
    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=rashomon&query_by=chapters.title", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"2\""));

    // Filter, sort, and facet on nested dotted fields.
    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=*&filter_by=author.age:>60&facet_by=author.country", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"2\"") and t.has("\"value\":\"Japan\""));

    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=*&filter_by=chapters.tag:=art", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\""));

    try expectStatus(200, try t.call(.GET, "/collections/books/documents/search?q=*&sort_by=author.age:desc", "root-key", ""), &t);
    try testing.expect(std.mem.indexOf(u8, t.body, "\"id\":\"2\"").? < std.mem.indexOf(u8, t.body, "\"id\":\"1\"").?);

    // Auto-discovery: declaring ONLY `{"name":"author","type":"object","facet":true}` automatically discovers
    // and indexes `author.name`, `author.age`, `author.country` when documents arrive.
    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"auto_books","enable_nested_fields":true,"fields":[{"name":"author","type":"object","facet":true}]}
    ), &t);
    try expectStatus(201, try t.call(.POST, "/collections/auto_books/documents", "root-key",
        \\{"id":"1","author":{"name":"Andrei Tarkovsky","age":54,"country":"USSR"}}
    ), &t);
    try expectStatus(200, try t.call(.GET, "/collections/auto_books", "root-key", ""), &t);
    try testing.expect(t.has("\"name\":\"author.name\"") and t.has("\"name\":\"author.age\"") and t.has("\"name\":\"author.country\""));
    try expectStatus(200, try t.call(.GET, "/collections/auto_books/documents/search?q=tarkovsky&query_by=author.name&filter_by=author.age:>40&facet_by=author.country", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1,") and t.has("\"id\":\"1\"") and t.has("\"value\":\"USSR\""));
}

test "multi-field group_by across single and multiple fields with group_limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"products","fields":[
        \\  {"name":"title","type":"string"},
        \\  {"name":"brand","type":"string","facet":true},
        \\  {"name":"category","type":"string","facet":true},
        \\  {"name":"price","type":"int32","facet":true}
        \\]}
    ), &t);
    try expectStatus(200, try t.call(.POST, "/collections/products/documents/import", "root-key",
        \\{"id":"1","title":"Air Max","brand":"Nike","category":"shoes","price":150}
        \\{"id":"2","title":"Pegasus","brand":"Nike","category":"shoes","price":120}
        \\{"id":"3","title":"Tech Fleece","brand":"Nike","category":"hoodie","price":110}
        \\{"id":"4","title":"Ultraboost","brand":"Adidas","category":"shoes","price":180}
        \\{"id":"5","title":"Samba","brand":"Adidas","category":"shoes","price":100}
    ), &t);

    // Group by brand,category -> 3 distinct groups: (Nike,shoes)=2, (Nike,hoodie)=1, (Adidas,shoes)=2.
    try expectStatus(200, try t.call(.GET, "/collections/products/documents/search?q=*&group_by=brand,category&group_limit=1&sort_by=price:desc", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":3,") and t.has("\"found_docs\":5,"));
    try testing.expect(t.has("\"found\":2,\"group_key\":[\"Adidas\",\"shoes\"]"));
    try testing.expect(t.has("\"found\":2,\"group_key\":[\"Nike\",\"shoes\"]"));
    try testing.expect(t.has("\"found\":1,\"group_key\":[\"Nike\",\"hoodie\"]"));
    // Each group has at most 1 hit because group_limit=1, and highest price wins per group.
    try testing.expect(t.has("\"id\":\"4\"") and t.has("\"id\":\"1\"") and t.has("\"id\":\"3\""));
    try testing.expect(!t.has("\"id\":\"2\"") and !t.has("\"id\":\"5\""));

    // group_missing_values: true groups missing-field docs together; false puts each in its own group.
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"opt_items\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"tag\",\"type\":\"string\",\"facet\":true,\"optional\":true}]}"), &t);
    try expectStatus(200, try t.call(.POST, "/collections/opt_items/documents/import", "root-key",
        \\{"id":"1","title":"One","tag":"a"}
        \\{"id":"2","title":"Two"}
        \\{"id":"3","title":"Three"}
    ), &t);
    try expectStatus(200, try t.call(.GET, "/collections/opt_items/documents/search?q=*&group_by=tag&group_limit=1&group_missing_values=true", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":2,") and t.has("\"found_docs\":3,"));
    try expectStatus(200, try t.call(.GET, "/collections/opt_items/documents/search?q=*&group_by=tag&group_limit=1&group_missing_values=false", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":3,") and t.has("\"found_docs\":3,"));
}

fn inOrder(body: []const u8, wanted: []const []const u8) bool {
    var from: usize = 0;
    for (wanted) |one| {
        const at = std.mem.indexOfPos(u8, body, from, one) orelse return false;
        from = at + one.len;
    }
    return true;
}

test "the members of a written array are told apart whatever they hold" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const written =
        \\{"facet_counts":[{"hits":"no, not [these]"}],"found":3,"hits":[{"document":{"id":"1","t":"a, \"b\"] }","hits":[1,2]}},{"document":{"id":"2","t":"\\"}} , {"n":[[1],[2,3]]}],"out_of":3}
    ;
    const members = try membersWritten(arena, written, "hits");
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqualStrings("{\"document\":{\"id\":\"1\",\"t\":\"a, \\\"b\\\"] }\",\"hits\":[1,2]}}", members[0]);
    try testing.expectEqualStrings("{\"document\":{\"id\":\"2\",\"t\":\"\\\\\"}}", std.mem.trim(u8, members[1], " "));
    try testing.expectEqualStrings("{\"n\":[[1],[2,3]]}", std.mem.trim(u8, members[2], " "));
    try testing.expectEqual(@as(usize, 0), (try membersWritten(arena, "{\"found\":0,\"hits\":[],\"out_of\":3}", "hits")).len);
    try testing.expectEqual(@as(usize, 0), (try membersWritten(arena, "{\"found\":0}", "hits")).len);
}

test "a union of searches is one list in the one order they ask for" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", films), &t);
    try expectStatus(200, try t.call(.POST, "/collections/films/documents/import", "root-key", film_lines), &t);
    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"more","fields":[{"name":"title","type":"string"},{"name":"maker","type":"string","facet":true},{"name":"year","type":"int32"}]}
    ), &t);
    try expectStatus(200, try t.call(.POST, "/collections/more/documents/import", "root-key",
        \\{"id":"1","title":"Mirror","maker":"Tarkovsky","year":1975}
        \\{"id":"9","title":"Dreams","maker":"Kurosawa","year":1990}
    ), &t);

    // Two collections, newest first: the hits of both, each saying where it is from.
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*","sort_by":"year:desc"},{"collection":"more","q":"*","sort_by":"year:desc"}]}
    ), &t);
    try testing.expect(t.has("{\"found\":6,\"hits\":[{\"collection\":\"more\",\"search_index\":1,\"document\":"));
    try testing.expect(inOrder(t.body, &.{ "Dreams", "Ran", "Stalker", "Mirror", "Solaris", "Ikiru" }));
    try testing.expect(t.has("\"out_of\":6,\"page\":0,\"search_cutoff\":false,"));
    try testing.expect(t.has("\"union_request_params\":[{\"collection_name\":\"films\",\"first_q\":\"*\",\"found\":4,\"per_page\":10,\"q\":\"*\"},{\"collection_name\":\"more\",\"first_q\":\"*\",\"found\":2,\"per_page\":10,\"q\":\"*\"}]}"));
    // The same id in two collections is two documents.
    try testing.expect(t.has("\"collection\":\"films\",\"search_index\":0,\"document\":{\"id\":\"1\"") or t.has("Stalker"));

    // The page is the address's; a search's own is not read.
    try expectStatus(200, try t.call(.POST, "/multi_search?page=2&per_page=2", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*","sort_by":"year:desc","per_page":1},{"collection":"more","q":"*","sort_by":"year:desc","page":3}]}
    ), &t);
    try testing.expect(t.has("{\"found\":6,") and t.has("\"page\":2,") and t.has("\"per_page\":2,"));
    try testing.expect(inOrder(t.body, &.{ "Stalker", "Mirror" }) and !t.has("Ran") and !t.has("Solaris"));
    try expectStatus(200, try t.call(.POST, "/multi_search?limit=1&offset=5", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*","sort_by":"year:desc"},{"collection":"more","q":"*","sort_by":"year:desc"}]}
    ), &t);
    try testing.expect(t.has("Ikiru") and !t.has("Solaris") and t.has("\"page\":0,"));

    // One collection asked twice: a document both find is kept once, as the first found it.
    const twice =
        \\"searches":[{"collection":"films","q":"*","filter_by":"maker:=Tarkovsky"},{"collection":"films","q":"*","filter_by":"year:>1975"}]}
    ;
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key", "{\"union\":true," ++ twice), &t);
    try testing.expect(t.has("{\"found\":3,") and t.has("\"out_of\":4,"));
    try testing.expect(inOrder(t.body, &.{ "\"search_index\":0,", "\"search_index\":0,", "\"search_index\":1," }) and t.has("Ran"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, t.body, "Stalker"));
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key", "{\"union\":true,\"remove_duplicates\":false," ++ twice), &t);
    try testing.expect(t.has("{\"found\":4,"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, t.body, "Stalker"));

    // With no order asked, hits that match equally stay in the order of their searches.
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[{"collection":"more","q":"*"},{"collection":"films","q":"*","filter_by":"maker:=Kurosawa"}]}
    ), &t);
    try testing.expect(inOrder(t.body, &.{ "\"search_index\":0,", "\"search_index\":0,", "\"search_index\":1,", "\"search_index\":1," }));

    // Searches that do not ask for the one order, and a search that fails, are the whole answer.
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*","sort_by":"year:desc"},{"collection":"more","q":"*","sort_by":"year:asc"}]}
    ), &t);
    try testing.expectEqualStrings("{\"code\":400,\"error\":\"Expected order of `year` sort_by (ASC) at search index `1` to be the same as the order of `year` sort_by (DESC) at search index `0`.\"}", t.body);
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*","sort_by":"year:desc"},{"collection":"more","q":"*"}]}
    ), &t);
    try testing.expect(t.has("{\"code\":400,\"error\":\"Expected size of `sort_by` parameter of all searches to be equal."));
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[{"collection":"films","q":"*"},{"collection":"nope","q":"*"}]}
    ), &t);
    try testing.expect(t.has("{\"code\":404,\"error\":") and !t.has("\"hits\""));
    // Without the word, each search is answered on its own, as before.
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":false,"searches":[{"collection":"films","q":"*"},{"collection":"more","q":"*"}]}
    ), &t);
    try testing.expect(t.has("{\"results\":[{") and t.has("\"found\":4,") and t.has("\"found\":2,"));
}

test "union of searches merges hits across collections, deduplicates, sorts, and pages" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"movies\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"year\",\"type\":\"int32\"}]}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"novels\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"year\",\"type\":\"int32\"}]}"), &t);
    try expectStatus(200, try t.call(.POST, "/collections/movies/documents/import", "root-key",
        \\{"id":"m1","title":"Solaris","year":1972}
        \\{"id":"m2","title":"Solar System Documentary","year":2010}
    ), &t);
    try expectStatus(200, try t.call(.POST, "/collections/novels/documents/import", "root-key",
        \\{"id":"n1","title":"Solaris Novel","year":1961}
        \\{"id":"n2","title":"Dune","year":1965}
    ), &t);

    // Cross-collection union via body `"union": true` with relevance ordering.
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key",
        \\{"union":true,"searches":[
        \\  {"collection":"movies","q":"solaris","query_by":"title"},
        \\  {"collection":"novels","q":"solaris","query_by":"title"}
        \\]}
    ), &t);
    try testing.expect(t.has("\"found\":2,") and t.has("\"out_of\":4,"));
    try testing.expect(t.has("\"collection\":\"movies\"") and t.has("\"collection\":\"novels\""));
    try testing.expect(t.has("\"union_request_params\":["));

    // Same-collection overlapping union deduplicates docs and counts `out_of` once. (The word is
    // read from the body alone, as Typesense reads it; the order is the address's for every search.)
    try expectStatus(200, try t.call(.POST, "/multi_search?sort_by=year:desc", "root-key",
        \\{"union":true,"searches":[
        \\  {"collection":"movies","q":"solaris","query_by":"title"},
        \\  {"collection":"movies","q":"solar","query_by":"title"}
        \\]}
    ), &t);
    try testing.expect(t.has("\"found\":2,") and t.has("\"out_of\":2,"));
    try testing.expect(std.mem.indexOf(u8, t.body, "\"id\":\"m2\"").? < std.mem.indexOf(u8, t.body, "\"id\":\"m1\"").?);

    // Union pagination.
    try expectStatus(200, try t.call(.POST, "/multi_search?sort_by=year:desc&per_page=1&page=2", "root-key",
        \\{"union":true,"searches":[
        \\  {"collection":"movies","q":"*"},
        \\  {"collection":"novels","q":"*"}
        \\]}
    ), &t);
    try testing.expect(t.has("\"found\":4,") and t.has("\"page\":2,") and t.has("\"id\":\"m1\""));
}

test "analytics rules and events: popular_queries, nohits_queries, counter, and persistence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();

        // Source collection + destination collections for popular queries and no-hit queries.
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"products\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"popularity\",\"type\":\"int32\",\"optional\":true}]}"), &t);
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"popular_qs\",\"fields\":[{\"name\":\"q\",\"type\":\"string\"},{\"name\":\"count\",\"type\":\"int32\"}]}"), &t);
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"nohit_qs\",\"fields\":[{\"name\":\"q\",\"type\":\"string\"},{\"name\":\"count\",\"type\":\"int32\"}]}"), &t);
        try expectStatus(201, try t.call(.POST, "/collections/products/documents", "root-key", "{\"id\":\"p1\",\"title\":\"Running Shoes\",\"popularity\":5}"), &t);

        // Create popular_queries, nohits_queries, and counter analytics rules.
        try expectStatus(200, try t.call(.POST, "/analytics/rules", "root-key",
            \\{"name":"pop_products","type":"popular_queries","params":{"source":{"collections":["products"]},"destination":{"collection":"popular_qs"},"limit":100}}
        ), &t);
        try expectStatus(409, try t.call(.POST, "/analytics/rules", "root-key",
            \\{"name":"pop_products","type":"popular_queries","params":{"source":{"collections":["products"]},"destination":{"collection":"popular_qs"}}}
        ), &t);
        try expectStatus(200, try t.call(.POST, "/analytics/rules", "root-key",
            \\{"name":"nohit_products","type":"nohits_queries","params":{"source":{"collections":["products"]},"destination":{"collection":"nohit_qs"}}}
        ), &t);
        try expectStatus(200, try t.call(.POST, "/analytics/rules", "root-key",
            \\{"name":"click_counter","type":"counter","params":{"source":{"collections":["products"],"events":[{"type":"click","weight":1,"name":"prod_click"},{"type":"conversion","weight":3,"name":"prod_buy"}]},"destination":{"collection":"products","counter_field":"popularity"}}}
        ), &t);

        // List & get rules.
        try expectStatus(200, try t.call(.GET, "/analytics/rules", "root-key", ""), &t);
        try testing.expect(t.has("\"pop_products\"") and t.has("\"nohit_products\"") and t.has("\"click_counter\""));
        try expectStatus(200, try t.call(.GET, "/analytics/rules/pop_products", "root-key", ""), &t);
        try testing.expect(t.has("\"popular_queries\""));

        // Searches automatically record popular_queries and nohits_queries.
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/search?q=Shoes&query_by=title", "root-key", ""), &t);
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/search?q=shoes&query_by=title", "root-key", ""), &t);
        // Opt out with enable_analytics=false.
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/search?q=shoes&query_by=title&enable_analytics=false", "root-key", ""), &t);
        // Zero-hit search triggers nohits_queries as well.
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/search?q=unobtanium&query_by=title&num_typos=0", "root-key", ""), &t);

        try expectStatus(200, try t.call(.GET, "/collections/popular_qs/documents/shoes", "root-key", ""), &t);
        try testing.expect(t.has("\"count\":2"));
        try expectStatus(200, try t.call(.GET, "/collections/nohit_qs/documents/unobtanium", "root-key", ""), &t);
        try testing.expect(t.has("\"count\":1"));
        try expectStatus(404, try t.call(.GET, "/collections/nohit_qs/documents/shoes", "root-key", ""), &t);

        // Counter events increment `popularity`: 5 + 1 (click) + 3 (conversion) = 9.
        try expectStatus(200, try t.call(.POST, "/analytics/events", "root-key", "{\"type\":\"click\",\"name\":\"prod_click\",\"data\":{\"doc_id\":\"p1\",\"user_id\":\"u1\"}}"), &t);
        try expectStatus(200, try t.call(.POST, "/analytics/events", "root-key", "{\"type\":\"conversion\",\"name\":\"prod_buy\",\"data\":{\"doc_id\":\"p1\",\"user_id\":\"u1\"}}"), &t);
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/p1", "root-key", ""), &t);
        try testing.expect(t.has("\"popularity\":9"));

        // Typesense 30.2 flat rule schema (`collection`, `event_type`, `rule_tag`, `params.weight`), `rule_tag` filtering, and `event_type`/`doc_ids` payloads.
        try expectStatus(201, try t.call(.POST, "/collections/products/documents", "root-key", "{\"id\":\"p2\",\"title\":\"Trail Boots\",\"popularity\":1}"), &t);
        try expectStatus(200, try t.call(.POST, "/analytics/rules", "root-key",
            \\{"name":"v30_clicks","type":"counter","collection":"products","event_type":"click","rule_tag":"ecommerce","params":{"counter_field":"popularity","weight":2}}
        ), &t);
        try expectStatus(200, try t.call(.GET, "/analytics/rules?rule_tag=ecommerce", "root-key", ""), &t);
        try testing.expect(t.has("\"v30_clicks\"") and !t.has("\"pop_products\""));
        try expectStatus(200, try t.call(.POST, "/analytics/events", "root-key", "{\"event_type\":\"click\",\"name\":\"v30_clicks\",\"data\":{\"doc_ids\":[\"p1\",\"p2\"],\"user_id\":\"u2\"}}"), &t);
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/p1", "root-key", ""), &t);
        try testing.expect(t.has("\"popularity\":11"));
        try expectStatus(200, try t.call(.GET, "/collections/products/documents/p2", "root-key", ""), &t);
        try testing.expect(t.has("\"popularity\":3"));
    }

    // Reopen node: rules persist, and PUT/DELETE work cleanly.
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(200, try t.call(.GET, "/analytics/rules/click_counter", "root-key", ""), &t);
    try testing.expect(t.has("\"counter_field\":\"popularity\""));
    try expectStatus(200, try t.call(.DELETE, "/analytics/rules/click_counter", "root-key", ""), &t);
    try expectStatus(404, try t.call(.GET, "/analytics/rules/click_counter", "root-key", ""), &t);
}

test "equal hits with no sort_by return newest first like Typesense" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"notes\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/notes/documents", "root-key", "{\"id\":\"1\",\"title\":\"red fox\"}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/notes/documents", "root-key", "{\"id\":\"2\",\"title\":\"red hen\"}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/notes/documents", "root-key", "{\"id\":\"3\",\"title\":\"red owl\"}"), &t);

    try expectStatus(200, try t.call(.GET, "/collections/notes/documents/search?q=red&query_by=title", "root-key", ""), &t);
    try testing.expect(inOrder(t.body, &.{ "\"id\":\"3\"", "\"id\":\"2\"", "\"id\":\"1\"" }));
    try expectStatus(200, try t.call(.GET, "/collections/notes/documents/search?q=*", "root-key", ""), &t);
    try testing.expect(inOrder(t.body, &.{ "\"id\":\"3\"", "\"id\":\"2\"", "\"id\":\"1\"" }));
}

test "Typesense vector_query, hybrid search, array columns, PATCH-by-filter, pinned/hidden hits, and operations" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.POST, "/collections", "root-key",
        \\{"name":"items","fields":[
        \\  {"name":"title","type":"string"},
        \\  {"name":"scores","type":"int32[]","facet":true},
        \\  {"name":"tag","type":"string","facet":true},
        \\  {"name":"emb","type":"float[]","num_dim":4,"vec_dist":"cosine"}
        \\]}
    ), &t);
    try expectStatus(201, try t.call(.POST, "/collections/items/documents", "root-key",
        \\{"id":"1","title":"red apple","scores":[10,20],"tag":"fruit","emb":[1.0,0.0,0.0,0.0]}
    ), &t);
    try expectStatus(201, try t.call(.POST, "/collections/items/documents", "root-key",
        \\{"id":"2","title":"blue sky","scores":[20,30],"tag":"nature","emb":[0.0,1.0,0.0,0.0]}
    ), &t);
    try expectStatus(201, try t.call(.POST, "/collections/items/documents", "root-key",
        \\{"id":"3","title":"green leaf","scores":[30,40],"tag":"nature","emb":[0.0,0.9,0.1,0.0]}
    ), &t);

    // Pure vector search
    try expectStatus(200, try t.call(.GET, "/collections/items/documents/search?q=*&vector_query=emb:([0.99,0.01,0,0],k:2)", "root-key", ""), &t);
    try testing.expect(t.has("\"id\":\"1\"") and t.has("\"vector_distance\":"));

    // Hybrid search
    try expectStatus(200, try t.call(.GET, "/collections/items/documents/search?q=blue&query_by=title&vector_query=emb:([0,1,0,0],k:2,alpha:0.5)", "root-key", ""), &t);
    try testing.expect(t.has("\"id\":\"2\"") and t.has("\"rank_fusion_score\":"));

    // Numeric array column filter
    try expectStatus(200, try t.call(.GET, "/collections/items/documents/search?q=*&filter_by=scores:=10", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1") and t.has("\"id\":\"1\""));

    // sort_facet_values_by=_alpha:asc puts "fruit" (count 1) before "nature" (count 2)
    try expectStatus(200, try t.call(.GET, "/collections/items/documents/search?q=*&facet_by=tag&sort_facet_values_by=_alpha:asc", "root-key", ""), &t);
    try testing.expect(inOrder(t.body, &.{ "\"value\":\"fruit\"", "\"value\":\"nature\"" }));

    // pinned_hits & hidden_hits
    try expectStatus(200, try t.call(.GET, "/collections/items/documents/search?q=*&pinned_hits=1:1&hidden_hits=3", "root-key", ""), &t);
    try testing.expect(inOrder(t.body, &.{ "\"id\":\"1\"", "\"id\":\"2\"" }) and !t.has("\"id\":\"3\""));

    // PATCH single doc returns merged document; PATCH by filter updates matching docs
    try expectStatus(200, try t.call(.PATCH, "/collections/items/documents/1", "root-key", "{\"tag\":\"sweet\"}"), &t);
    try testing.expect(t.has("\"title\":\"red apple\"") and t.has("\"tag\":\"sweet\""));
    try expectStatus(200, try t.call(.PATCH, "/collections/items/documents?filter_by=tag:=nature", "root-key", "{\"tag\":\"outdoors\"}"), &t);
    try testing.expect(t.has("\"num_updated\":2"));

    // Operations: cache clear & snapshot
    try expectStatus(200, try t.call(.POST, "/operations/cache/clear", "root-key", ""), &t);
    try testing.expect(t.has("\"success\":true"));
    try expectStatus(200, try t.call(.POST, "/operations/snapshot?snapshot_path=/tmp/snap1", "root-key", ""), &t);
    try testing.expect(t.has("\"success\":true"));
}

test "a restricted key reaches no further than it says" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    for ([_][]const u8{ "films", "secrets" }) |name| {
        try expectStatus(201, try t.call(.POST, "/collections", "root-key", try std.fmt.allocPrint(arena, "{{\"name\":\"{s}\",\"fields\":[{{\"name\":\"title\",\"type\":\"string\"}},{{\"name\":\"tenant\",\"type\":\"int32\"}}]}}", .{name})), &t);
        try expectStatus(200, try t.call(.POST, try std.fmt.allocPrint(arena, "/collections/{s}/documents/import", .{name}), "root-key", "{\"id\":\"1\",\"title\":\"Mine\",\"tenant\":1}\n{\"id\":\"2\",\"title\":\"Theirs\",\"tenant\":2}"), &t);
    }
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"actions\":[\"documents:search\"],\"collections\":[\"films\"]}"), &t);
    const search_only = try valueIn(arena, t.body, "value");
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"actions\":[\"documents:search\",\"documents:export\"],\"collections\":[\"films\"]}"), &t);
    const exporter = try valueIn(arena, t.body, "value");
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"actions\":[\"*\"],\"collections\":[\"films.*\",\"films\",\"f_*\"]}"), &t);
    const films_admin = try valueIn(arena, t.body, "value");
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"actions\":[\"documents:search\"],\"collections\":[\"*\"]}"), &t);
    const wide_id = try valueIn(arena, t.body, "id");
    try testing.expect(!eql(u8, films_admin, search_only));

    // To search is not to be given everything, by whichever API it is asked.
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=*", search_only, ""), &t);
    for ([_][]const u8{ "/collections/films/documents/export", "/collections/films/documents/1", "/v1/collections/films/documents", "/v1/collections/films/documents/1", "/indexes/films/documents", "/indexes/films/documents/1" }) |target| {
        try expectStatus(403, try t.call(.GET, target, search_only, ""), &t);
    }
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/export", exporter, ""), &t);
    try testing.expect(t.has("Theirs"));
    try expectStatus(403, try t.call(.GET, "/collections/films/documents/1", exporter, ""), &t);

    // A key makes, sees and takes away only what is within it.
    for ([_][]const u8{ "*", ".*", "secrets", "f*" }) |reach| {
        try expectStatus(403, try t.call(.POST, "/keys", films_admin, try std.fmt.allocPrint(arena, "{{\"actions\":[\"*\"],\"collections\":[\"films\",\"{s}\"]}}", .{reach})), &t);
    }
    try expectStatus(403, try t.call(.POST, "/keys", films_admin, "{\"name\":\"m\",\"actions\":[\"*\"],\"indexes\":[\"*\"]}"), &t);
    try expectStatus(201, try t.call(.POST, "/keys", films_admin, "{\"actions\":[\"documents:search\"],\"collections\":[\"films\"]}"), &t);
    try expectStatus(200, try t.call(.GET, "/keys", films_admin, ""), &t);
    try testing.expect(!t.has(wide_id));
    try expectStatus(404, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/keys/{s}", .{wide_id}), films_admin, ""), &t);

    // An alias is no way round.
    try expectStatus(403, try t.call(.PUT, "/aliases/f_new", films_admin, "{\"collection_name\":\"secrets\"}"), &t);
    try expectStatus(403, try t.call(.PUT, "/aliases/other", films_admin, "{\"collection_name\":\"films\"}"), &t);
    try expectStatus(200, try t.call(.PUT, "/aliases/f_new", films_admin, "{\"collection_name\":\"films\"}"), &t);
    try expectStatus(200, try t.call(.PUT, "/aliases/other", "root-key", "{\"collection_name\":\"secrets\"}"), &t);
    try expectStatus(403, try t.call(.DELETE, "/aliases/other", films_admin, ""), &t);
    try expectStatus(200, try t.call(.GET, "/aliases", films_admin, ""), &t);
    try testing.expect(t.has("f_new") and !t.has("secrets"));

    // What a scoped key fixes holds whatever the search says, and pins what it says.
    const tenant = try scopedKey(arena, search_only, "{\"filter_by\":\"tenant:=1\"}");
    for ([_][]const u8{ "tenant:=0)+||+(tenant:>0", "tenant:=0)+||+(tenant:>0)+||+(tenant:=0", ")", "(" }) |bad| {
        try expectStatus(400, try t.call(.GET, try std.fmt.allocPrint(arena, "/collections/films/documents/search?q=*&filter_by={s}", .{bad}), tenant, ""), &t);
        try testing.expect(!t.has("Theirs"));
    }
    const pinned = "/collections/films/documents/search?q=*&pinned_hits=2:1,1:2";
    // Asked first by one that may see it all, whose answer is kept.
    const as_text = "/collections/films/documents/search?q=*&pinned_hits=2:1&filter_by=tenant:=1";
    try expectStatus(200, try t.call(.GET, as_text, search_only, ""), &t);
    try testing.expect(t.has("Theirs"));
    for ([_][]const u8{ pinned, pinned ++ "&filter_curated_hits=false", "/collections/films/documents/search?q=*&pinned_hits=2:1", as_text }) |target| {
        try expectStatus(200, try t.call(.GET, target, tenant, ""), &t);
        try testing.expect(t.has("Mine") and !t.has("Theirs"));
        try testing.expect(t.has("\"found\":1,"));
    }
    try expectStatus(200, try t.call(.POST, "/multi_search", tenant, "{\"searches\":[{\"collection\":\"films\",\"q\":\"*\",\"pinned_hits\":\"2:1\",\"filter_by\":\"tenant:>0\"}]}"), &t);
    try testing.expect(t.has("Mine") and !t.has("Theirs"));
}

/// Asks for the first page of a search and compares the ids of what is found, in any order.
fn expectFound(b: *server.Bench, collection: []const u8, filter: []const u8, want: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    errdefer std.debug.print("{s}\n{s}\n", .{ filter, b.t.body });
    try b.ask(200, .POST, "/multi_search", try std.json.Stringify.valueAlloc(arena, .{ .searches = .{.{ .collection = collection, .q = "*", .query_by = "title", .filter_by = filter }} }, .{}));
    const answered = try std.json.parseFromSliceLeaky(Value, arena, b.t.body, .{});
    const hits = answered.object.get("results").?.array.items[0].object.get("hits").?.array.items;
    try testing.expectEqual(want.len, hits.len);
    for (hits) |hit| {
        const id = hit.object.get("document").?.object.get("id").?.string;
        for (want) |one| {
            if (eql(u8, one, id)) break;
        } else return error.TestUnexpectedResult;
    }
}

test "Typesense: filters by id, by lists of numbers, by ranges and by what is not" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .POST, "/collections", "{\"name\":\"t\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"year\",\"type\":\"int32\"},{\"name\":\"r\",\"type\":\"int32[]\"}]}");
    try b.ask(200, .POST, "/collections/t/documents/import?action=upsert",
        \\{"id":"1","title":"tv stand","year":1,"r":[1,2]}
        \\{"id":"2","title":"television big","year":2,"r":[10]}
        \\{"id":"3","title":"Hotel -Paris","year":3,"r":[7]}
        \\{"id":"4","title":"Hotel Rome","year":4,"r":[5]}
    );
    try expectFound(&b, "t", "title:=`Hotel -Paris`", &.{"3"});
    try expectFound(&b, "t", "title:!=foo bar", &.{ "1", "2", "3", "4" });
    try expectFound(&b, "t", "year:!=[1..3]", &.{"4"});
    try expectFound(&b, "t", "r:>5", &.{ "2", "3" });
    try expectFound(&b, "t", "r:[5..7]", &.{ "3", "4" });
    try expectFound(&b, "t", "id:[1,2]", &.{ "1", "2" });
    try expectFound(&b, "t", "id:!=[1,2]", &.{ "3", "4" });
    // Those deleted by a filter are, and asking again ends.
    try b.ask(200, .DELETE, "/collections/t/documents?filter_by=year:%3C3", "");
    try testing.expectEqualStrings("{\"num_deleted\":2}", b.t.body);
}

test "Typesense: a change is laid over a document at every depth, and values are held to their type" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .POST, "/collections", "{\"name\":\"p\",\"enable_nested_fields\":true,\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"n\",\"type\":\"int32\",\"optional\":true},{\"name\":\"user\",\"type\":\"object\"}]}");
    try b.ask(201, .POST, "/collections/p/documents", "{\"id\":\"1\",\"title\":\"a\",\"n\":\"5\",\"user\":{\"name\":\"x\",\"at\":{\"city\":\"y\",\"zip\":1}}}");
    try testing.expect(b.t.has("\"n\":5"));
    try b.ask(201, .POST, "/collections/p/documents?action=update", "{\"id\":\"1\",\"n\":null,\"user\":{\"at\":{\"zip\":2}}}");
    try b.ask(200, .GET, "/collections/p/documents/1", "");
    try testing.expectEqualStrings("{\"id\":\"1\",\"title\":\"a\",\"user\":{\"name\":\"x\",\"at\":{\"city\":\"y\",\"zip\":2}}}", b.t.body);
    try b.ask(400, .POST, "/collections/p/documents", "{\"id\":\"2\",\"title\":\"a\",\"n\":3000000000,\"user\":{}}");
    // Fields inside others are left out, or alone kept.
    try b.ask(200, .GET, "/collections/p/documents/search?q=*&exclude_fields=user.at", "");
    try testing.expect(b.t.has("\"document\":{\"id\":\"1\",\"title\":\"a\",\"user\":{\"name\":\"x\"}}"));
    try b.ask(200, .GET, "/collections/p/documents/search?q=*&include_fields=user.at.city", "");
    try testing.expect(b.t.has("\"document\":{\"user\":{\"at\":{\"city\":\"y\"}}}"));
}

test "Typesense: a key in the address, and one for each search of many" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    const t = &b.t;
    for ([_][]const u8{ "a", "b" }) |name| {
        var buf: [160]u8 = undefined;
        try b.ask(201, .POST, "/collections", try std.fmt.bufPrint(&buf, "{{\"name\":\"{s}\",\"fields\":[{{\"name\":\"title\",\"type\":\"string\"}},{{\"name\":\"of\",\"type\":\"int32\"}}]}}", .{name}));
        try b.ask(200, .POST, try std.fmt.bufPrint(buf[100..], "/collections/{s}/documents/import", .{name}), "{\"id\":\"1\",\"title\":\"x\",\"of\":1}\n{\"id\":\"2\",\"title\":\"x\",\"of\":2}");
        try b.ask(201, .POST, "/keys", try std.fmt.bufPrint(&buf, "{{\"value\":\"key-for-{s}\",\"description\":\"\",\"actions\":[\"documents:search\"],\"collections\":[\"{s}\"]}}", .{ name, name }));
    }
    try expectStatus(200, try t.call(.GET, "/collections/a/documents/search?q=x&query_by=title&x-typesense-api-key=key-for-a", "", ""), t);
    try testing.expect(t.has("\"found\":2"));
    try expectStatus(403, try t.call(.GET, "/collections/b/documents/search?q=x&query_by=title&x-typesense-api-key=key-for-a", "", ""), t);
    try expectStatus(401, try t.call(.GET, "/collections/a/documents/search?q=x&query_by=title", "", ""), t);
    // It opens nothing on the other APIs, whose addresses are kept in more places.
    try expectStatus(401, try t.call(.GET, "/v1/collections/a/search?q=x&x-typesense-api-key=root-key", "", ""), t);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const narrow = try scopedKey(arena, "key-for-a", "{\"filter_by\":\"of:=2\"}");
    const search_a = "\"collection\":\"a\",\"q\":\"x\",\"query_by\":\"title\"";
    const search_b = "\"collection\":\"b\",\"q\":\"x\",\"query_by\":\"title\"";
    // What the first key fixes is not laid on the second search, nor lost to a third.
    const many = try std.fmt.allocPrint(arena, "{{\"searches\":[{{{s},\"x-typesense-api-key\":\"{s}\"}},{{{s},\"x-typesense-api-key\":\"key-for-b\"}},{{{s},\"x-typesense-api-key\":\"key-for-b\"}},{{{s},\"x-typesense-api-key\":\"{s}\"}}]}}", .{ search_a, narrow, search_b, search_a, search_a, narrow });
    try expectStatus(200, try t.call(.POST, "/multi_search", "", many), t);
    const results = (try std.json.parseFromSliceLeaky(Value, arena, t.body, .{})).object.get("results").?.array.items;
    try testing.expectEqual(1, results[0].object.get("found").?.integer);
    try testing.expectEqual(2, results[1].object.get("found").?.integer);
    try testing.expectEqual(403, results[2].object.get("code").?.integer);
    try testing.expectEqual(1, results[3].object.get("found").?.integer);
    // One with none, when the request has none.
    try expectStatus(401, try t.call(.POST, "/multi_search", "", try std.fmt.allocPrint(arena, "{{\"searches\":[{{{s},\"x-typesense-api-key\":\"key-for-a\"}},{{{s}}}]}}", .{ search_a, search_b })), t);
}

test "Typesense: pages, vector fields as they were made, and rules for whole words" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .POST, "/collections", "{\"name\":\"v\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"e\",\"type\":\"float[]\",\"num_dim\":2,\"vec_dist\":\"ip\"}]}");
    try testing.expect(b.t.has("\"num_dim\":2") and b.t.has("\"vec_dist\":\"ip\"") and b.t.has("\"hnsw_params\":{\"M\":16"));
    try b.ask(200, .POST, "/collections/v/documents/import", "{\"id\":\"1\",\"title\":\"art\",\"e\":[1,0]}\n{\"id\":\"2\",\"title\":\"cart\",\"e\":[0.25,0]}");
    try b.ask(200, .POST, "/multi_search", "{\"searches\":[{\"collection\":\"v\",\"q\":\"*\",\"vector_query\":\"e:([1,0], distance_threshold:0.5)\"}]}");
    try testing.expect(b.t.has("\"vector_distance\":0.0000") and !b.t.has("\"id\":\"2\""));

    try b.ask(422, .GET, "/collections/v/documents/search?q=*&per_page=251", "");
    try b.ask(422, .GET, "/collections/v/documents/search?q=*&limit=251", "");
    try b.ask(200, .GET, "/collections/v/documents/search?q=*&limit=1&page=2&sort_by=_text_match:desc", "");
    try testing.expect(b.t.has("\"page\":2"));
    for ([_][]const u8{ "a", "z", "m" }) |name| {
        var buf: [100]u8 = undefined;
        try b.ask(201, .POST, "/collections", try std.fmt.bufPrint(&buf, "{{\"name\":\"{s}\",\"fields\":[{{\"name\":\"t\",\"type\":\"string\"}}]}}", .{name}));
    }
    try b.ask(200, .GET, "/collections?offset=1&limit=2", "");
    try testing.expect(b.t.has("\"name\":\"m\"") and b.t.has("\"name\":\"v\"") and !b.t.has("\"name\":\"a\"") and !b.t.has("\"name\":\"z\""));

    try b.ask(200, .PUT, "/curation_sets/s", "{\"items\":[{\"id\":\"r\",\"rule\":{\"query\":\"art\",\"match\":\"contains\"},\"excludes\":[{\"id\":\"1\"},{\"id\":\"2\"}]}]}");
    try b.ask(200, .PATCH, "/collections/v", "{\"curation_sets\":[\"s\"]}");
    try b.ask(200, .GET, "/collections/v/documents/search?q=cart&query_by=title", "");
    try testing.expect(b.t.has("\"id\":\"2\""));
    try b.ask(200, .GET, "/collections/v/documents/search?q=art&query_by=title", "");
    try testing.expect(b.t.has("\"found\":0"));
}

test "Typesense: sorts by filter, by missing values and in parts; typos and prefixes by field; fields not stored" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .POST, "/collections", "{\"name\":\"p\",\"fields\":[{\"name\":\"t\",\"type\":\"string\"},{\"name\":\"d\",\"type\":\"string\",\"optional\":true},{\"name\":\"k\",\"type\":\"string\",\"facet\":true},{\"name\":\"n\",\"type\":\"int32\",\"facet\":true,\"optional\":true},{\"name\":\"e\",\"type\":\"float[]\",\"num_dim\":2,\"store\":false}]}");
    try b.ask(200, .POST, "/collections/p/documents/import",
        \\{"id":"1","t":"copper lamp","d":"tall","k":"a","n":3,"e":[1,0]}
        \\{"id":"2","t":"lamp","d":"of copper","k":"b","n":1,"e":[1,0.2]}
        \\{"id":"3","t":"copper lamp stand","k":"a","e":[1,0.5]}
        \\{"id":"4","t":"copper","d":"lamp","k":"c","n":2,"e":[0,1]}
    );
    const at = "/collections/p/documents/search?";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "q=*&sort_by=n(missing_values:%20first):asc", "3,2,4,1" },
        .{ "q=*&sort_by=n(missing_values:%20last):desc", "1,4,2,3" },
        .{ "q=*&sort_by=_eval(k:a):desc,n:asc", "1,3,2,4" },
        .{ "q=*&sort_by=_eval(%5B(k:c):3,(k:b%20%7C%7C%20k:c):2%5D):desc,n:asc", "4,2,1,3" },
        .{ "q=copper%20lamp&query_by=t,d&sort_by=_text_match(buckets:%201):desc,n:asc", "2,4,1,3" },
        .{ "q=copper%20lamp&query_by=t,d&sort_by=_text_match(bucket_size:%204):desc,n:asc&per_page=2&page=2", "1,3" },
        .{ "q=coper&query_by=t,d&num_typos=0,1&prefix=false", "2" },
        // The lists go by `query_by`, whichever field weighs more.
        .{ "q=coper&query_by=t,d&query_by_weights=1,5&num_typos=0,1&prefix=false", "2" },
        .{ "q=cop&query_by=t,d&num_typos=0&prefix=false,true", "2" },
        .{ "q=*&vector_query=e:(%5B1,0%5D,%20k:3)&hidden_hits=2", "1,3,4" },
        .{ "q=*&vector_query=e:(%5B1,0%5D,%20k:3)&pinned_hits=4:1", "4,1,2,3" },
        .{ "q=*&vector_query=e:(%5B1,0%5D)&sort_by=_vector_distance:asc", "1,2,3,4" },
        .{ "q=*&vector_query=e:(%5B1,0%5D,%20k:2)", "1,2" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], b.t.body });
        try b.ask(200, .GET, try std.mem.concat(arena, u8, &.{ at, case[0] }), "");
        const got = try std.json.parseFromSliceLeaky(Value, arena, b.t.body, .{});
        var ids: std.ArrayList(u8) = .empty;
        for (got.object.get("hits").?.array.items, 0..) |hit, i| {
            if (i > 0) try ids.append(arena, ',');
            try ids.appendSlice(arena, hit.object.get("document").?.object.get("id").?.string);
            try testing.expect(hit.object.get("document").?.object.get("e") == null);
        }
        try testing.expectEqualStrings(case[1], ids.items);
    }
    // Facets, ranges and groups are of what the vectors found.
    try b.ask(200, .GET, at ++ "q=*&vector_query=e:(%5B1,0%5D,%20k:3)&facet_by=k,n(low:%5B0,2%5D,high:%5B2,9%5D)", "");
    try testing.expect(b.t.has("{\"count\":2,\"highlighted\":\"a\",\"value\":\"a\"}") and !b.t.has("\"value\":\"c\""));
    try testing.expect(b.t.has("{\"count\":1,\"highlighted\":\"\",\"value\":\"low\"}") and b.t.has("{\"count\":1,\"highlighted\":\"\",\"value\":\"high\"}"));
    try b.ask(200, .GET, at ++ "q=*&vector_query=e:(%5B1,0%5D)&group_by=k", "");
    try testing.expect(b.t.has("\"found\":3,\"found_docs\":4,\"grouped_hits\":[{\"found\":2,\"group_key\":[\"a\"]"));
    // A pin is a group by itself, and what is hidden is in none.
    try b.ask(200, .GET, at ++ "q=*&group_by=k&pinned_hits=4:1&hidden_hits=2&sort_by=n:desc", "");
    try testing.expect(b.t.has("\"found\":2,\"found_docs\":3,\"grouped_hits\":[{\"found\":1,\"group_key\":[\"c\"],\"hits\":[{\"curated\":true") and !b.t.has("\"id\":\"2\""));
    for ([_][]const u8{
        "q=lamp&query_by=t,d&num_typos=1,2,3",      "q=lamp&query_by=t,d&prefix=true,false,true",
        "q=*&sort_by=n(missing_values:%20top):asc", "q=*&sort_by=_eval():desc",
        "q=*&sort_by=_eval(%5B(k:a)%5D):desc",      "q=lamp&query_by=t&sort_by=_text_match(parts:%202):desc",
        "q=*&vector_query=e:(%5B1,0,1%5D,%20k:3)",
    }) |wrong| try b.ask(400, .GET, try std.mem.concat(arena, u8, &.{ at, wrong }), "");
    // What is not stored is not in a document read by itself or exported either.
    try b.ask(200, .GET, "/collections/p/documents/1", "");
    try testing.expect(!b.t.has("\"e\"") and b.t.has("\"t\""));
    try b.ask(200, .GET, "/collections/p/documents/export", "");
    try testing.expect(!b.t.has("\"e\""));
}

test "Typesense: naming the sets of a collection made by the node's own API changes nothing else of it" {
    const Set = struct { put: []const u8, items: []const u8, patch: []const u8, named: []const u8 };
    const sets = [_]Set{
        .{ .put = "/synonym_sets/s", .items = "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"lamp\",\"lantern\"]}]}", .patch = "{\"synonym_sets\":[\"s\"]}", .named = "\"synonym_sets\":[\"s\"]" },
        .{ .put = "/curation_sets/s", .items = "{\"items\":[{\"id\":\"r\",\"rule\":{\"query\":\"lamp\",\"match\":\"exact\"},\"replace_query\":\"lantern\"}]}", .patch = "{\"curation_sets\":[\"s\"]}", .named = "\"curation_sets\":[\"s\"]" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (sets) |set| for ([_]bool{ false, true }) |with_documents| {
        errdefer std.debug.print("{s}, documents before it: {}\n", .{ set.patch, with_documents });
        var b: server.Bench = undefined;
        try b.init();
        defer b.deinit();
        try b.ask(201, .PUT, "/v1/collections/c",
            \\{"id":"sku","fields":["title"],"columns":[{"name":"kind","type":"keyword"},{"name":"price","type":"int"}],
            \\"vectors":[{"name":"e","dims":2,"metric":"dot","quantization":"f32","m":8,"ef_construction":64}],
            \\"text":{"separators":"_","symbols":"+","stem":"en","cjk_bigrams":true}}
        );
        const documents =
            \\{"sku":"k1","title":"running lanterns","kind":"a","price":3,"e":[1,0]}
            \\{"sku":"k2","title":"copper pots","kind":"b","price":1,"e":[0,1]}
        ;
        if (with_documents) try b.ask(200, .POST, "/v1/collections/c/documents", documents);
        // Everything after the counts is how the collection was made.
        try b.ask(200, .GET, "/v1/collections/c", "");
        const made = try arena.dupe(u8, b.t.body[std.mem.indexOf(u8, b.t.body, "\"id\":").?..]);
        const before = b.node.namespaces.get("default").?.collections.get("c").?;

        try b.ask(200, .PUT, set.put, set.items);
        // The second time it has a declaration of its own.
        for (0..2) |_| {
            try b.ask(200, .PATCH, "/collections/c", set.patch);
            try b.ask(200, .GET, "/v1/collections/c", "");
            try testing.expectEqualStrings(made, b.t.body[std.mem.indexOf(u8, b.t.body, "\"id\":").?..]);
            try testing.expect(b.t.has(if (with_documents) "\"documents\":2" else "\"documents\":0"));
            try testing.expect(before == b.node.namespaces.get("default").?.collections.get("c").?);
        }
        try b.ask(200, .GET, "/collections/c", "");
        try testing.expect(b.t.has(set.named));

        // Writes by its own id go on, and so do its stems and its vectors.
        if (!with_documents) try b.ask(200, .POST, "/v1/collections/c/documents", documents);
        try b.ask(200, .POST, "/v1/collections/c/documents", "{\"sku\":\"k3\",\"title\":\"glass bowl\",\"kind\":\"b\",\"price\":2,\"e\":[0.5,0.5]}");
        try b.ask(200, .GET, "/v1/collections/c/documents/k3", "");
        try b.ask(200, .GET, "/v1/collections/c/documents/k1", "");
        try b.ask(200, .POST, "/v1/collections/c/search", "{\"q\":\"run\"}");
        try testing.expect(b.t.has("\"k1\"") and !b.t.has("\"k2\""));
        try b.ask(200, .POST, "/v1/collections/c/search", "{\"vector\":{\"field\":\"e\",\"values\":[0,1],\"k\":1}}");
        try testing.expect(b.t.has("\"k2\"") and !b.t.has("\"k1\""));
        // And the set is read.
        try b.ask(200, .GET, "/collections/c/documents/search?q=lamp&query_by=title", "");
        try testing.expect(b.t.has("\"found\":1") and b.t.has("\"k1\""));

        // It is the same after a restart.
        b.t.deinit();
        b.node.close();
        b.node = try server.Node.open(testing.allocator, testing.io, b.tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        b.t = server.Tester.init(b.node);
        try b.ask(200, .GET, "/v1/collections/c", "");
        try testing.expectEqualStrings(made, b.t.body[std.mem.indexOf(u8, b.t.body, "\"id\":").?..]);
        try b.ask(200, .GET, "/collections/c/documents/search?q=lamp&query_by=title", "");
        try testing.expect(b.t.has("\"found\":1") and b.t.has("\"k1\""));
    };
}

test "Typesense: a field added to or dropped from a collection made by the node's own API changes nothing else of it" {
    const Case = struct { patch: []const u8, parts: []const []const u8 };
    const cases = [_]Case{
        .{ .patch = "{\"fields\":[{\"name\":\"brand\",\"type\":\"string\",\"facet\":true,\"optional\":true}]}", .parts = &.{ "\"fields\":[\"title\",\"brand\"]", "\"columns\":[{\"name\":\"kind\",\"type\":\"keyword\"},{\"name\":\"price\",\"type\":\"int\"},{\"name\":\"brand\",\"type\":\"keyword\"}]" } },
        .{ .patch = "{\"fields\":[{\"name\":\"price\",\"drop\":true}]}", .parts = &.{ "\"fields\":[\"title\"]", "\"columns\":[{\"name\":\"kind\",\"type\":\"keyword\"}]" } },
        .{ .patch = "{\"fields\":[{\"name\":\"brand\",\"type\":\"string\",\"stem\":true,\"locale\":\"fr\",\"optional\":true}]}", .parts = &.{"\"fields\":[\"title\",\"brand\"]"} },
    };
    var failed = false;
    for (cases) |case| for (std.enums.values(server.NativeBench.Set)) |set| for ([_]bool{ false, true }) |with_documents| {
        fieldCase(case.patch, case.parts, set, with_documents) catch |err| {
            std.debug.print("{s}: {s}, set {s}, documents before it: {}\n", .{ @errorName(err), case.patch, @tagName(set), with_documents });
            failed = true;
        };
    };
    try testing.expect(!failed);
}

fn fieldCase(patch: []const u8, parts: []const []const u8, set: server.NativeBench.Set, with_documents: bool) !void {
    var n: server.NativeBench = undefined;
    try n.init(with_documents, set);
    defer n.deinit();
    try n.b.ask(200, .PATCH, "/collections/c", patch);
    try n.described(&server.NativeBench.kept);
    try n.described(parts);
    try n.works(with_documents, set);
    try n.reopen();
    try n.described(&server.NativeBench.kept);
    try n.described(parts);
    try n.reads(set);
}

test "Typesense: a changed field leaves what the Meilisearch API keeps of a collection" {
    var n: server.NativeBench = undefined;
    try n.init(true, .none);
    defer n.deinit();
    try n.b.ask(202, .PATCH, "/indexes/c/settings", "{\"stopWords\":[\"the\"],\"synonyms\":{\"lamp\":[\"lantern\"]}}");
    try n.b.ask(200, .PATCH, "/collections/c", "{\"fields\":[{\"name\":\"brand\",\"type\":\"string\",\"optional\":true}]}");
    for (0..2) |_| {
        try n.b.ask(200, .GET, "/indexes/c/settings", "");
        try testing.expect(n.b.t.has("\"stopWords\":[\"the\"]") and n.b.t.has("\"synonyms\":{\"lamp\":[\"lantern\"]}"));
        try n.described(&server.NativeBench.kept);
        try n.reopen();
    }
}

test "Typesense: sorts by chance, and by distance with a radius and a precision" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Ids = struct {
        fn of(a: Allocator, bench: *server.Bench, asked: []const u8) ![]const u8 {
            errdefer std.debug.print("{s}\n{s}\n", .{ asked, bench.t.body });
            try bench.ask(200, .GET, try std.mem.concat(a, u8, &.{ "/collections/p/documents/search?q=*&", asked }), "");
            const got = try std.json.parseFromSliceLeaky(Value, a, bench.t.body, .{});
            var ids: std.ArrayList(u8) = .empty;
            for (got.object.get("hits").?.array.items, 0..) |hit, i| {
                if (i > 0) try ids.append(a, ',');
                try ids.appendSlice(a, hit.object.get("document").?.object.get("id").?.string);
            }
            return ids.items;
        }
    };
    try b.ask(201, .POST, "/collections", "{\"name\":\"p\",\"fields\":[{\"name\":\"at\",\"type\":\"geopoint\"},{\"name\":\"n\",\"type\":\"int32\"}]}");
    // About 0, 1.1, 2.2, 3.3 and 11 km north of (50, 10), in two segments.
    try b.ask(200, .POST, "/collections/p/documents/import",
        \\{"id":"0","at":[50,10],"n":1}
        \\{"id":"1","at":[50.01,10],"n":5}
        \\{"id":"2","at":[50.02,10],"n":3}
    );
    try b.node.namespaces.get("default").?.collections.get("p").?.collection.flush();
    try b.ask(200, .POST, "/collections/p/documents/import",
        \\{"id":"3","at":[50.03,10],"n":4}
        \\{"id":"4","at":[50.1,10],"n":2}
    );
    const from = "sort_by=at(50,10";
    for ([_][2][]const u8{
        .{ "):asc", "0,1,2,3,4" },
        // Those within 3 km are all as near as can be.
        .{ ",exclude_radius:%203%20km):asc,n:desc", "1,2,0,3,4" },
        .{ ",exclude_radius:%203km):asc,n:asc", "0,2,1,3,4" },
        .{ ",%20exclude_radius:2mi):desc,n:asc", "4,3,0,2,1" },
        // 0; 1.1 to 4; 11 to 12.
        .{ ",%20precision:%204%20km):asc,n:asc", "0,2,3,1,4" },
        .{ ",%20precision:%204%20km):desc,n:desc", "4,1,3,2,0" },
        .{ ",%20precision:%204%20km):asc,n:asc&per_page=2&page=2", "3,1" },
    }) |case| try testing.expectEqualStrings(case[1], try Ids.of(arena, &b, try std.mem.concat(arena, u8, &.{ from, case[0] })));
    // How far each is, is not rounded in what is shown.
    try testing.expect(b.t.has("\"geo_distance_meters\":{\"at\":3336}"));

    // The same seed gives the same order, of which a page is a part, and `desc` its end first.
    const whole = try Ids.of(arena, &b, "sort_by=_rand(42):asc");
    try testing.expectEqual(@as(usize, 9), whole.len);
    for ("01234") |id| try testing.expect(std.mem.indexOfScalar(u8, whole, id) != null);
    try testing.expectEqualStrings(whole, try Ids.of(arena, &b, "sort_by=_rand(42):asc&use_cache=false"));
    try testing.expectEqualStrings(whole[4..7], try Ids.of(arena, &b, "sort_by=_rand(42):asc&per_page=2&page=2"));
    const down = try arena.dupe(u8, try Ids.of(arena, &b, "sort_by=_rand(42):desc"));
    std.mem.reverse(u8, down);
    try testing.expectEqualStrings(whole, down);
    var orders: std.StringHashMapUnmanaged(void) = .empty;
    for (0..20) |seed| try orders.put(arena, try Ids.of(arena, &b, try std.fmt.allocPrint(arena, "sort_by=_rand({d}):asc", .{seed})), {});
    try testing.expect(orders.count() > 10);
    // With no seed, each search has an order of its own and none is kept to be given again.
    orders.clearRetainingCapacity();
    for (0..20) |_| try orders.put(arena, try Ids.of(arena, &b, "sort_by=_rand():asc"), {});
    try testing.expect(orders.count() > 10);
    // It decides between those that are otherwise equal.
    const near = try Ids.of(arena, &b, "sort_by=at(50,10,exclude_radius:%205km):asc,_rand(7):asc");
    try testing.expect(std.mem.endsWith(u8, near, ",4"));

    for ([_][]const u8{
        "_rand(-1):asc",                  "_rand(x):asc",                "_rand(4294967296):asc",
        "at(50,10,exclude_radius:3):asc", "at(50,10,precision:0km):asc", "at(50,10,precision:-2km):asc",
        "at(50,10,precision):asc",        "at(50,10,around:2km):asc",    "at(50,10,precision:2km,precision:3km):asc",
        "at(50):asc",
    }) |wrong| try b.ask(400, .GET, try std.mem.concat(arena, u8, &.{ "/collections/p/documents/search?q=*&sort_by=", wrong }), "");

    // Two searches put together go by the same rounding.
    try b.ask(200, .POST, "/multi_search", "{\"union\":true,\"searches\":[{\"collection\":\"p\",\"q\":\"*\",\"filter_by\":\"id:[1,2]\",\"sort_by\":\"at(50,10,precision: 4km):asc,n:asc\"},{\"collection\":\"p\",\"q\":\"*\",\"filter_by\":\"id:[0,3]\",\"sort_by\":\"at(50,10,precision: 4km):asc,n:asc\"}]}");
    var last: usize = 0;
    for ([_][]const u8{ "\"id\":\"0\"", "\"id\":\"2\"", "\"id\":\"3\"", "\"id\":\"1\"" }) |id| {
        const at = std.mem.indexOf(u8, b.t.body, id) orelse return error.TestUnexpectedResult;
        try testing.expect(at >= last);
        last = at;
    }
}
