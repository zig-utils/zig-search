//! The Meilisearch API, spoken by the node beside its own and Typesense's.
//!
//! A client made for Meilisearch (including the official JS SDK and Stacks' driver) is
//! pointed at this node and works unchanged: the same paths, `Authorization: Bearer <key>`,
//! 202 async task receipts, Meilisearch filter & geo syntax, multi-search & federated search,
//! keys and HS256 JWT tenant tokens.
//!
//! Each Meilisearch index is a collection in the key's namespace, with its schemaless
//! settings and discovered field types kept beside it in `meilisearch.json`.
//!
//!     GET    /health                                    (shared with native/Typesense)
//!     GET    /version
//!     GET    /stats
//!     GET    /indexes                                   POST /indexes
//!     GET    /indexes/{uid}                             PATCH, DELETE
//!     GET    /indexes/{uid}/stats
//!     POST   /swap-indexes
//!     POST   /indexes/{uid}/documents                   PUT, GET, DELETE
//!     GET    /indexes/{uid}/documents/{id}              DELETE
//!     POST   /indexes/{uid}/documents/delete-batch      delete by ids
//!     POST   /indexes/{uid}/documents/delete            delete by filter
//!     POST   /indexes/{uid}/documents/fetch             read with filter/fields
//!     POST   /indexes/{uid}/search                      GET
//!     POST   /indexes/{uid}/facet-search
//!     POST   /multi-search                              normal and federated
//!     GET    /indexes/{uid}/settings                    PATCH, DELETE
//!     GET    /indexes/{uid}/settings/{sub}              PUT, DELETE
//!     GET    /tasks                                     GET /tasks/{uid}
//!     GET    /keys                                      POST /keys
//!     GET    /keys/{uid}                                PATCH, DELETE
const std = @import("std");
const http = @import("http");
const search = @import("search");
const server = @import("server.zig");
const typesense = @import("typesense.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Call = server.Call;
const Entry = server.Entry;
const Node = server.Node;
const Namespace = server.Namespace;
const Collection = search.collection.Collection;
const Value = std.json.Value;
const eql = std.mem.eql;

pub const sidecar = "meilisearch.json";
pub const speaks = "1.12.0";

const rebuild_prefix = ".rebuild-";
const aside_prefix = ".swap-aside-";

// ---- Field discovery & Index Settings ----

pub const FieldKind = enum { text, int, float, bool, geo };

pub const DiscoveredField = struct {
    name: []const u8,
    kind: FieldKind = .text,
};

pub const SynonymEntry = struct {
    word: []const u8,
    words: []const []const u8 = &.{},
};

pub const MinWordSizeForTypos = struct {
    oneTypo: u8 = 5,
    twoTypos: u8 = 9,
};

pub const TypoTolerance = struct {
    enabled: bool = true,
    minWordSizeForTypos: MinWordSizeForTypos = .{},
    disableOnWords: []const []const u8 = &.{},
    disableOnAttributes: []const []const u8 = &.{},
};

pub const Faceting = struct {
    maxValuesPerFacet: usize = 100,
};

pub const Pagination = struct {
    maxTotalHits: usize = 1000,
};

pub const LocalizedAttribute = struct {
    locales: []const []const u8 = &.{},
    attributePatterns: []const []const u8 = &.{},
};

pub const Embedder = struct {
    name: []const u8,
    dimensions: u16,
    metric: []const u8 = "cosine",
};

pub const default_ranking_rules = [_][]const u8{
    "words",
    "typo",
    "proximity",
    "attribute",
    "sort",
    "exactness",
};

pub const star_list = [_][]const u8{"*"};

pub const Declared = struct {
    uid: []const u8 = "",
    primary_key: ?[]const u8 = null,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    displayed_attributes: []const []const u8 = &star_list,
    searchable_attributes: []const []const u8 = &star_list,
    filterable_attributes: []const []const u8 = &.{},
    sortable_attributes: []const []const u8 = &.{},
    ranking_rules: []const []const u8 = &default_ranking_rules,
    stop_words: []const []const u8 = &.{},
    synonyms: []const SynonymEntry = &.{},
    distinct_attribute: ?[]const u8 = null,
    typo_tolerance: TypoTolerance = .{},
    faceting: Faceting = .{},
    pagination: Pagination = .{},
    dictionary: []const []const u8 = &.{},
    separator_tokens: []const []const u8 = &.{},
    non_separator_tokens: []const []const u8 = &.{},
    localized_attributes: []const LocalizedAttribute = &.{},
    embedders: []const Embedder = &.{},
    search_cutoff_ms: u64 = 0,
    discovered: []const DiscoveredField = &.{},
    /// What was found inside the objects of documents, by path: `price.amount`. It says how
    /// such an attribute is compared, and is no field of its own to be searched.
    nested: []const DiscoveredField = &.{},

    fn discoveredKind(self: Declared, name: []const u8) ?FieldKind {
        for (self.discovered) |f| {
            if (eql(u8, f.name, name)) return f.kind;
        }
        for (self.nested) |f| {
            if (eql(u8, f.name, name)) return f.kind;
        }
        return null;
    }

    fn isFilterable(self: Declared, name: []const u8) bool {
        for (self.filterable_attributes) |a| {
            if (eql(u8, a, "*") or eql(u8, a, name)) return true;
        }
        return false;
    }

    fn isSortable(self: Declared, name: []const u8) bool {
        for (self.sortable_attributes) |a| {
            if (eql(u8, a, "*") or eql(u8, a, name)) return true;
        }
        return false;
    }
};

pub const Meta = struct {
    arena: std.heap.ArenaAllocator,
    declared: Declared,
    older: ?*Meta = null,

    pub fn create(gpa: Allocator, json: []const u8) !*Meta {
        const self = try gpa.create(Meta);
        errdefer gpa.destroy(self);
        self.older = null;
        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.declared = std.json.parseFromSliceLeaky(Declared, a, try a.dupe(u8, json), .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidBody,
        };
        return self;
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

// ---- Async Tasks per Namespace ----

pub const Task = struct {
    uid: u64,
    index_uid: ?[]u8 = null,
    status: []const u8, // "enqueued" | "processing" | "succeeded" | "failed" | "canceled"
    kind: []const u8,
    details_json: []u8,
    error_code: ?[]u8 = null,
    error_message: ?[]u8 = null,
    error_type: ?[]u8 = null,
    enqueued_at: i64,
    started_at: i64,
    finished_at: i64,
    duration_ns: u64,
    /// The task that canceled this one.
    canceled_by: ?u64 = null,

    /// Whether it is still to be done: see `Queue`.
    fn open(self: *const Task) bool {
        return eql(u8, self.status, "enqueued") or eql(u8, self.status, "processing");
    }

    fn deinit(self: *Task, gpa: Allocator) void {
        if (self.index_uid) |s| gpa.free(s);
        gpa.free(self.details_json);
        if (self.error_code) |s| gpa.free(s);
        if (self.error_message) |s| gpa.free(s);
        if (self.error_type) |s| gpa.free(s);
    }
};

const TaskError = struct {
    code: []const u8,
    message: []const u8,
    err_type: []const u8,
};

pub const Extras = struct {
    mutex: Io.Mutex = .init,
    next_uid: u64 = 0,
    tasks: std.ArrayList(Task) = .empty,
    namespace: []u8 = &.{},
    wal_entries: usize = 0,
    /// As the node opens: the writes that were put off and not done, for its `Queue`.
    left: std.ArrayList(u64) = .empty,

    const max_tasks = 4096;
    const tasks_file = ".meili-tasks.json";
    const tasks_wal = ".meili-tasks.wal";
    const wal_compact_every = 256;

    const SavedTask = struct {
        uid: u64,
        index_uid: ?[]const u8 = null,
        status: []const u8 = "succeeded",
        kind: []const u8 = "documentAdditionOrUpdate",
        details_json: []const u8 = "{}",
        error_code: ?[]const u8 = null,
        error_message: ?[]const u8 = null,
        error_type: ?[]const u8 = null,
        enqueued_at: i64 = 0,
        started_at: i64 = 0,
        finished_at: i64 = 0,
        duration_ns: u64 = 0,
        canceled_by: ?u64 = null,
    };

    /// Where the task with this number is. Those asked about are mostly among the newest.
    fn placeOf(self: *const Extras, uid: u64) ?usize {
        var at = self.tasks.items.len;
        while (at > 0) {
            at -= 1;
            if (self.tasks.items[at].uid == uid) return at;
        }
        return null;
    }

    /// Forgets the oldest task that is done, when there are as many as are kept.
    fn makeRoom(self: *Extras, gpa: Allocator) void {
        if (self.tasks.items.len < max_tasks) return;
        for (self.tasks.items, 0..) |*t, at| if (!t.open()) {
            var old = self.tasks.orderedRemove(at);
            return old.deinit(gpa);
        };
    }

    fn appendSavedTask(self: *Extras, gpa: Allocator, st: SavedTask) !void {
        self.makeRoom(gpa);
        const status_lit: []const u8 = for ([_][]const u8{ "failed", "canceled", "enqueued", "processing" }) |known| {
            if (eql(u8, st.status, known)) break known;
        } else "succeeded";
        const kind_lit: []const u8 = staticTaskKind(st.kind);
        const t = Task{
            .uid = st.uid,
            .index_uid = if (st.index_uid) |s| try gpa.dupe(u8, s) else null,
            .status = status_lit,
            .kind = kind_lit,
            .details_json = try gpa.dupe(u8, st.details_json),
            .error_code = if (st.error_code) |s| try gpa.dupe(u8, s) else null,
            .error_message = if (st.error_message) |s| try gpa.dupe(u8, s) else null,
            .error_type = if (st.error_type) |s| try gpa.dupe(u8, s) else null,
            .enqueued_at = st.enqueued_at,
            .started_at = st.started_at,
            .finished_at = st.finished_at,
            .duration_ns = st.duration_ns,
            .canceled_by = st.canceled_by,
        };
        // What is said later of a task takes the place of what was said before.
        if (self.placeOf(st.uid)) |at| {
            self.tasks.items[at].deinit(gpa);
            self.tasks.items[at] = t;
        } else try self.tasks.append(gpa, t);
        if (st.uid >= self.next_uid) self.next_uid = st.uid + 1;
    }

    pub fn create(gpa: Allocator) !*Extras {
        const self = try gpa.create(Extras);
        self.* = .{};
        return self;
    }

    pub fn load(node: *Node, namespace_name: []const u8) !*Extras {
        const self = try create(node.gpa);
        errdefer self.destroy(node.gpa);
        self.namespace = try node.gpa.dupe(u8, namespace_name);

        var scratch = std.heap.ArenaAllocator.init(node.gpa);
        defer scratch.deinit();
        var path_buf: [256]u8 = undefined;

        // 1. Load compacted snapshot if present.
        if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ namespace_name, tasks_file })) |path| {
            if (node.dir.readFileAlloc(node.io, path, node.gpa, .unlimited)) |bytes| {
                defer node.gpa.free(bytes);
                const SavedTasks = struct {
                    next_uid: u64 = 0,
                    tasks: []const SavedTask = &.{},
                };
                if (std.json.parseFromSliceLeaky(SavedTasks, scratch.allocator(), bytes, .{ .ignore_unknown_fields = true })) |parsed| {
                    self.next_uid = parsed.next_uid;
                    for (parsed.tasks) |st| try self.appendSavedTask(node.gpa, st);
                } else |_| {}
            } else |_| {}
        } else |_| {}

        // 2. Replay append-only JSONL task WAL records written since last compaction.
        if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ namespace_name, tasks_wal })) |wal_path| {
            if (node.dir.readFileAlloc(node.io, wal_path, node.gpa, .unlimited)) |wal_bytes| {
                defer node.gpa.free(wal_bytes);
                var lines = std.mem.splitScalar(u8, wal_bytes, '\n');
                while (lines.next()) |raw_line| {
                    const line = std.mem.trim(u8, raw_line, " \t\r");
                    if (line.len == 0) continue;
                    const st = std.json.parseFromSliceLeaky(SavedTask, scratch.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
                    try self.appendSavedTask(node.gpa, st);
                    self.wal_entries += 1;
                }
            } else |_| {}
        } else |_| {}
        try self.findLeft(node, scratch.allocator());
        return self;
    }

    /// Which writes were put off and are not done, by the files kept of them.
    fn findLeft(self: *Extras, node: *Node, arena: Allocator) !void {
        const gpa = node.gpa;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.namespace, Queue.directory });
        if (node.dir.openDir(node.io, path, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(node.io);
            var useless: std.ArrayList([]const u8) = .empty;
            var files = dir.iterate();
            while (try files.next(node.io)) |found| {
                const name = try arena.dupe(u8, found.name);
                const uid = std.fmt.parseInt(u64, name, 10) catch {
                    try useless.append(arena, name);
                    continue;
                };
                if (self.placeOf(uid)) |at| {
                    if (!self.tasks.items[at].open()) {
                        try useless.append(arena, name);
                        continue;
                    }
                } else {
                    // It was written down as a write, and the node stopped before it was as a task.
                    const bytes = try dir.readFileAlloc(node.io, name, arena, .unlimited);
                    const put = Queue.Put.parse(arena, bytes) catch {
                        try useless.append(arena, name);
                        continue;
                    };
                    try self.appendSavedTask(gpa, .{ .uid = uid, .index_uid = put.index, .status = "enqueued", .kind = put.kind, .enqueued_at = put.enqueued_at });
                }
                try self.left.append(gpa, uid);
            }
            for (useless.items) |name| dir.deleteFile(node.io, name) catch {};
        } else |_| {}
        std.sort.pdq(u64, self.left.items, {}, std.sort.asc(u64));
        for (self.tasks.items) |*t| {
            if (!t.open() or std.mem.indexOfScalar(u64, self.left.items, t.uid) != null) continue;
            try self.closeTask(gpa, t, "{}", nowSeconds(node), 0, .{
                .code = "internal",
                .message = "What was asked for is not there any more.",
                .err_type = "internal",
            });
        }
    }

    /// Says how a task ended.
    fn closeTask(self: *Extras, gpa: Allocator, t: *Task, details: []const u8, now_s: i64, duration_ns: u64, failed: ?TaskError) !void {
        _ = self;
        const kept = try gpa.dupe(u8, details);
        errdefer gpa.free(kept);
        const code = if (failed) |e| try gpa.dupe(u8, e.code) else null;
        errdefer if (code) |s| gpa.free(s);
        const message = if (failed) |e| try gpa.dupe(u8, e.message) else null;
        errdefer if (message) |s| gpa.free(s);
        const err_type = if (failed) |e| try gpa.dupe(u8, e.err_type) else null;
        gpa.free(t.details_json);
        t.details_json = kept;
        t.error_code = code;
        t.error_message = message;
        t.error_type = err_type;
        t.status = if (failed != null) "failed" else "succeeded";
        if (t.started_at == 0) t.started_at = now_s;
        t.finished_at = now_s;
        t.duration_ns = duration_ns;
    }

    fn serializeTaskJson(a: Allocator, buf: *std.ArrayList(u8), t: *const Task) !void {
        try buf.print(a, "{{\"uid\":{d},\"index_uid\":", .{t.uid});
        if (t.index_uid) |u| try server.appendJsonString(a, buf, u) else try buf.appendSlice(a, "null");
        try buf.print(a, ",\"status\":\"{s}\",\"kind\":\"{s}\",\"details_json\":", .{ t.status, t.kind });
        try server.appendJsonString(a, buf, t.details_json);
        if (t.error_code) |ec| {
            try buf.appendSlice(a, ",\"error_code\":");
            try server.appendJsonString(a, buf, ec);
        }
        if (t.error_message) |em| {
            try buf.appendSlice(a, ",\"error_message\":");
            try server.appendJsonString(a, buf, em);
        }
        if (t.error_type) |et| {
            try buf.appendSlice(a, ",\"error_type\":");
            try server.appendJsonString(a, buf, et);
        }
        if (t.canceled_by) |by| try buf.print(a, ",\"canceled_by\":{d}", .{by});
        try buf.print(a, ",\"enqueued_at\":{d},\"started_at\":{d},\"finished_at\":{d},\"duration_ns\":{d}}}", .{
            t.enqueued_at, t.started_at, t.finished_at, t.duration_ns,
        });
    }

    /// Writes down what a task is now. `sure`: a power cut is not to undo it.
    fn noteLocked(self: *Extras, node: *Node, t: *const Task, sure: bool) void {
        if (self.wal_entries + 1 >= wal_compact_every) return self.saveLocked(node);
        self.appendWalLocked(node, t, sure and node.options.sync);
    }

    fn appendWalLocked(self: *Extras, node: *Node, t: *const Task, sync: bool) void {
        if (self.namespace.len == 0) return;
        var path_buf: [256]u8 = undefined;
        const wal_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.namespace, tasks_wal }) catch return;
        var scratch = std.heap.ArenaAllocator.init(node.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var buf: std.ArrayList(u8) = .empty;
        serializeTaskJson(a, &buf, t) catch return;
        buf.append(a, '\n') catch return;
        const file = node.dir.createFile(node.io, wal_path, .{ .truncate = false }) catch return;
        defer file.close(node.io);
        const end_pos = file.length(node.io) catch return;
        file.writePositionalAll(node.io, buf.items, end_pos) catch return;
        if (sync) search.power.syncFile(node.io, file) catch {};
        self.wal_entries += 1;
    }

    fn staticTaskKind(k: []const u8) []const u8 {
        const known = [_][]const u8{
            "indexCreation",  "indexUpdate",              "indexDeletion",
            "indexSwap",      "documentAdditionOrUpdate", "documentDeletion",
            "settingsUpdate", "taskCancelation",          "taskDeletion",
            "dumpCreation",   "snapshotCreation",
        };
        for (known) |w| if (eql(u8, k, w)) return w;
        return "documentAdditionOrUpdate";
    }

    fn saveLocked(self: *Extras, node: *Node) void {
        if (self.namespace.len == 0) return;
        var path_buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.namespace, tasks_file }) catch return;
        var scratch = std.heap.ArenaAllocator.init(node.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var buf: std.ArrayList(u8) = .empty;
        buf.print(a, "{{\"next_uid\":{d},\"tasks\":[", .{self.next_uid}) catch return;
        for (self.tasks.items, 0..) |*t, i| {
            if (i > 0) buf.append(a, ',') catch return;
            serializeTaskJson(a, &buf, t) catch return;
        }
        buf.appendSlice(a, "]}") catch return;
        writeFile(node, path, buf.items) catch return;
        // Truncate/remove WAL now that all tasks are durably compacted into `.meili-tasks.json`.
        if (std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.namespace, tasks_wal })) |wal_path| {
            node.dir.deleteFile(node.io, wal_path) catch {};
        } else |_| {}
        self.wal_entries = 0;
    }

    pub fn destroy(self: *Extras, gpa: Allocator) void {
        for (self.tasks.items) |*t| t.deinit(gpa);
        self.tasks.deinit(gpa);
        self.left.deinit(gpa);
        if (self.namespace.len > 0) gpa.free(self.namespace);
        gpa.destroy(self);
    }

    fn record(
        self: *Extras,
        node: *Node,
        index_uid: ?[]const u8,
        kind: []const u8,
        details_json: []const u8,
        enqueued_at: i64,
        started_ns: u64,
        err_info: ?TaskError,
    ) !u64 {
        self.mutex.lockUncancelable(node.io);
        defer self.mutex.unlock(node.io);
        const uid = self.numberLocked();
        try self.recordLocked(node, uid, index_uid, kind, details_json, enqueued_at, started_ns, err_info);
        return uid;
    }

    fn numberLocked(self: *Extras) u64 {
        defer self.next_uid += 1;
        return self.next_uid;
    }

    fn recordLocked(
        self: *Extras,
        node: *Node,
        uid: u64,
        index_uid: ?[]const u8,
        kind: []const u8,
        details_json: []const u8,
        enqueued_at: i64,
        started_ns: u64,
        err_info: ?TaskError,
    ) !void {
        const gpa = node.gpa;
        const now_s = nowSeconds(node);
        const now_ns = http.io.monotonicNs();
        const dur_ns = now_ns -| started_ns;
        self.makeRoom(gpa);

        const task = Task{
            .uid = uid,
            .index_uid = if (index_uid) |s| try gpa.dupe(u8, s) else null,
            .status = if (err_info != null) "failed" else "succeeded",
            .kind = kind,
            .details_json = try gpa.dupe(u8, details_json),
            .error_code = if (err_info) |e| try gpa.dupe(u8, e.code) else null,
            .error_message = if (err_info) |e| try gpa.dupe(u8, e.message) else null,
            .error_type = if (err_info) |e| try gpa.dupe(u8, e.err_type) else null,
            .enqueued_at = enqueued_at,
            .started_at = enqueued_at,
            .finished_at = now_s,
            .duration_ns = dur_ns,
        };
        try self.tasks.append(gpa, task);
        self.noteLocked(node, &self.tasks.items[self.tasks.items.len - 1], false);
    }

    /// Records a task that is still to be done.
    fn enqueue(self: *Extras, node: *Node, uid: u64, put: Queue.Put) !void {
        self.mutex.lockUncancelable(node.io);
        defer self.mutex.unlock(node.io);
        try self.appendSavedTask(node.gpa, .{ .uid = uid, .index_uid = put.index, .status = "enqueued", .kind = put.kind, .enqueued_at = put.enqueued_at });
        // The newest, but for one that was numbered after this and written down before it.
        var at = self.placeOf(uid).?;
        while (at > 0 and self.tasks.items[at - 1].uid > uid) : (at -= 1) std.mem.swap(Task, &self.tasks.items[at - 1], &self.tasks.items[at]);
        self.noteLocked(node, &self.tasks.items[at], false);
    }

    /// Says how a task that was put off went.
    fn finish(self: *Extras, node: *Node, uid: u64, details: []const u8, started_ns: u64, failed: ?TaskError) !void {
        self.mutex.lockUncancelable(node.io);
        defer self.mutex.unlock(node.io);
        const t = &self.tasks.items[self.placeOf(uid) orelse return];
        if (!t.open()) return;
        try self.closeTask(node.gpa, t, details, nowSeconds(node), http.io.monotonicNs() -| started_ns, failed);
        self.noteLocked(node, t, true);
    }

    /// Whether something that was put off is being done to an index.
    fn indexing(self: *Extras, node: *Node, uid: []const u8) bool {
        if (node.meili_queue.count.load(.acquire) == 0) return false;
        self.mutex.lockUncancelable(node.io);
        defer self.mutex.unlock(node.io);
        for (self.tasks.items) |*t| {
            if (eql(u8, t.status, "processing") and t.index_uid != null and eql(u8, t.index_uid.?, uid)) return true;
        }
        return false;
    }
};

// ---- Writes done after they are answered ----

/// Meilisearch answers a write with a task and does it later. Here a write is done before it
/// is answered, but for one that makes a large index again: it is put off, and so is every
/// write to the same namespace that comes while one waits, so that they are done in the
/// order they came in. One thread does them, for all namespaces.
///
/// Each is a file in the namespace, `.meili-queue/<task>`, from before it is answered until
/// it is done: a node that stops goes on with them when it starts. One it was in the middle
/// of is done again from its beginning, which for every write but a swap comes to the same.
///
/// Locks are taken in this order: the node's, that of a namespace's tasks, the queue's.
pub const Queue = struct {
    mutex: http.io.Mutex = .{},
    changed: http.io.Condition = .{},
    jobs: std.ArrayList(Job) = .empty,
    /// How many there are, to be asked without the lock.
    count: std.atomic.Value(usize) = .init(0),
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// For tests: nothing is begun meanwhile.
    paused: bool = false,
    /// For tests: what has begun goes no further meanwhile.
    held: std.atomic.Value(bool) = .init(false),

    pub const directory = ".meili-queue";
    /// Writes that may wait at once. One more is refused, to be tried again.
    const most = 1000;

    const Job = struct {
        namespace: []u8,
        task: u64,
        running: bool = false,
        /// Whether its namespace was dropped while it was done.
        forgotten: bool = false,
    };

    /// A write as it is kept: this as JSON on the first line, and the body after it.
    const Put = struct {
        method: http.Method,
        path: []const []const u8,
        query: []const http.QueryParam = &.{},
        content_type: []const u8 = "",
        kind: []const u8,
        index: ?[]const u8 = null,
        enqueued_at: i64,
        root: bool = false,
        role: server.Role,
        collections: []const u8,

        fn parse(arena: Allocator, bytes: []const u8) !Put {
            const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.InvalidBody;
            return std.json.parseFromSliceLeaky(Put, arena, bytes[0..end], .{ .ignore_unknown_fields = true });
        }
    };

    /// A request that is a task to Meilisearch.
    const Asked = struct {
        kind: []const u8,
        index: ?[]const u8 = null,
        /// What the key has to be for.
        role: server.Role = .admin,
        /// Whether it is for the node's own key alone.
        root: bool = false,

        /// Null for one that is no task, and for one that is refused as it stands.
        fn of(call: *Call, path: []const []const u8) ?Asked {
            const method = call.req.method;
            if (call.granted != null or method == .GET or method == .HEAD) return null;
            const what = path[0];
            if (path.len == 1 and method == .POST) {
                if (eql(u8, what, "swap-indexes")) return .{ .kind = "indexSwap" };
                if (eql(u8, what, "dumps")) return .{ .kind = "dumpCreation", .root = true };
                if (eql(u8, what, "snapshots")) return .{ .kind = "snapshotCreation", .root = true };
            }
            if (!eql(u8, what, "indexes")) return null;
            if (path.len == 1) {
                if (method != .POST) return null;
                const Body = struct { uid: []const u8 = "" };
                const body = std.json.parseFromSliceLeaky(Body, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch return null;
                if (!server.validName(body.uid)) return null;
                return .{ .kind = "indexCreation", .index = body.uid };
            }
            const uid = path[1];
            if (!server.validName(uid)) return null;
            if (path.len == 2) return switch (method) {
                .PATCH => .{ .kind = "indexUpdate", .index = uid },
                .DELETE => .{ .kind = "indexDeletion", .index = uid },
                else => null,
            };
            if (eql(u8, path[2], "settings")) return if (path.len > 4) null else .{ .kind = "settingsUpdate", .index = uid };
            if (!eql(u8, path[2], "documents")) return null;
            const added = Asked{ .kind = "documentAdditionOrUpdate", .index = uid, .role = .write };
            const deleted = Asked{ .kind = "documentDeletion", .index = uid, .role = .write };
            if (path.len == 3) return switch (method) {
                .POST, .PUT => added,
                .DELETE => deleted,
                else => null,
            };
            if (path.len != 4) return null;
            if (method == .DELETE) return deleted;
            if (method == .POST and (eql(u8, path[3], "delete") or eql(u8, path[3], "delete-batch"))) return deleted;
            return null;
        }
    };

    /// Whether a write has to wait for others. Refuses one its key is not for.
    fn isWaitedFor(call: *Call, asked: Asked) !bool {
        const self = &call.node.meili_queue;
        if (self.count.load(.acquire) == 0) return false;
        const node = call.node;
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.jobs.items) |job| {
            if (job.forgotten or !eql(u8, job.namespace, namespace.name)) continue;
            if (@backingInt(access.role) < @backingInt(asked.role)) return error.Forbidden;
            if (asked.root and !access.root) return refuseCopy(call);
            if (asked.index) |uid| if (!server.allows(access.collections, uid)) return error.Forbidden;
            server.add(&namespace.bytes_in, call.req.body.len);
            return true;
        }
        return false;
    }

    /// Keeps a write for later, and answers it.
    fn putOff(call: *Call, path: []const []const u8, asked: Asked) !void {
        const node = call.node;
        const io = node.io;
        const self = &node.meili_queue;
        if (self.count.load(.acquire) >= most) return refuse(call, error.Busy, "too_many_tasks", "{d} writes are waiting for an index that is being made again. Nothing was written: try again later.", .{most});
        // Numbered in the order they come in, and written down without holding anyone up.
        const access, const task, const life = numbered: {
            node.lock.lockUncancelable(io);
            defer node.lock.unlock(io);
            const access = try call.accessLocked(null);
            const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
            const extras = try getExtras(node, namespace);
            extras.mutex.lockUncancelable(io);
            defer extras.mutex.unlock(io);
            break :numbered .{ access, extras.numberLocked(), namespace.life.retain() };
        };
        defer life.release(node.gpa);
        const put = Put{
            .method = call.req.method,
            .path = path,
            .query = call.req.query,
            .content_type = call.req.header("Content-Type") orelse "",
            .kind = asked.kind,
            .index = asked.index,
            .enqueued_at = nowSeconds(node),
            .root = access.root,
            .role = access.role,
            .collections = access.collections,
        };
        {
            const head = try std.json.Stringify.valueAlloc(call.arena, put, .{});
            const bytes = try std.mem.concat(node.gpa, u8, &.{ head, "\n", call.req.body });
            defer node.gpa.free(bytes);
            var buf: [200]u8 = undefined;
            const under = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ access.namespace, directory });
            node.dir.createDir(io, under, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                // The namespace was dropped.
                error.FileNotFound => return error.NotFound,
                else => return err,
            };
            var name_buf: [240]u8 = undefined;
            try writeFile(node, try std.fmt.bufPrint(&name_buf, "{s}/{d}", .{ under, task }), bytes);
            if (node.options.sync) {
                var dir = try node.dir.openDir(io, under, .{ .iterate = true });
                defer dir.close(io);
                search.power.syncDir(io, dir);
            }
        }
        {
            errdefer discard(node, access.namespace, task);
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            // One that has its name now is another.
            if (life.dropped.load(.acquire)) return error.NotFound;
            const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
            const extras = namespace.meili orelse return error.NotFound;
            // First as a task: what does it leaves alone what is none.
            try extras.enqueue(node, task, put);
            self.push(node, access.namespace, task) catch |err| {
                extras.finish(node, task, "{}", http.io.monotonicNs(), .{ .code = "internal", .message = @errorName(err), .err_type = "internal" }) catch {};
                return err;
            };
        }
        self.changed.broadcast();
        return writeEnqueuedTask(call, task, asked.index, asked.kind, put.enqueued_at);
    }

    /// Goes on with what was left when the node stopped. No request is answered yet.
    pub fn goOn(node: *Node) void {
        var namespaces = node.namespaces.valueIterator();
        while (namespaces.next()) |slot| {
            const extras = slot.*.meili orelse continue;
            // One there is no memory for is there still at the next start.
            for (extras.left.items) |task| node.meili_queue.push(node, slot.*.name, task) catch {};
            extras.left.clearAndFree(node.gpa);
        }
        node.meili_queue.changed.broadcast();
    }

    fn push(self: *Queue, node: *Node, namespace: []const u8, task: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.jobs.ensureUnusedCapacity(node.gpa, 1);
        if (self.thread == null) self.thread = try std.Thread.spawn(.{}, work, .{node});
        const name = try node.gpa.dupe(u8, namespace);
        // Before those of its namespace that were numbered after it.
        const at = for (self.jobs.items, 0..) |job, i| {
            if (!job.running and !job.forgotten and job.task > task and eql(u8, job.namespace, namespace)) break i;
        } else self.jobs.items.len;
        self.jobs.insertAssumeCapacity(at, .{ .namespace = name, .task = task });
        self.count.store(self.jobs.items.len, .release);
    }

    /// Takes one out that has not begun. False when it has, or is not there.
    fn take(self: *Queue, gpa: Allocator, namespace: []const u8, task: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.jobs.items, 0..) |job, at| {
            if (job.running or job.task != task or !eql(u8, job.namespace, namespace)) continue;
            gpa.free(self.jobs.orderedRemove(at).namespace);
            self.count.store(self.jobs.items.len, .release);
            self.changed.broadcast();
            return true;
        }
        return false;
    }

    /// Lets go of everything there is to do in a namespace that is dropped.
    pub fn forget(self: *Queue, gpa: Allocator, namespace: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var at: usize = 0;
        while (at < self.jobs.items.len) {
            const job = &self.jobs.items[at];
            if (!eql(u8, job.namespace, namespace)) {
                at += 1;
            } else if (job.running) {
                job.forgotten = true;
                at += 1;
            } else gpa.free(self.jobs.orderedRemove(at).namespace);
        }
        self.count.store(self.jobs.items.len, .release);
        self.changed.broadcast();
    }

    /// Waits until there is nothing left to do.
    pub fn settle(self: *Queue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.jobs.items.len > 0) self.changed.wait(&self.mutex);
    }

    /// What is not done is left for the next start.
    pub fn stop(self: *Queue, gpa: Allocator) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        self.mutex.unlock();
        self.changed.broadcast();
        if (self.thread) |thread| thread.join();
        self.thread = null;
        for (self.jobs.items) |job| gpa.free(job.namespace);
        self.jobs.deinit(gpa);
        self.jobs = .empty;
        self.count.store(0, .release);
    }

    fn work(node: *Node) void {
        const self = &node.meili_queue;
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.stopping.load(.acquire)) {
            if (self.jobs.items.len == 0 or self.paused) {
                self.changed.wait(&self.mutex);
                continue;
            }
            // The first stays the first while it is done.
            self.jobs.items[0].running = true;
            const namespace = self.jobs.items[0].namespace;
            const task = self.jobs.items[0].task;
            self.mutex.unlock();
            const done = do(node, namespace, task);
            self.mutex.lock();
            self.jobs.items[0].running = false;
            if (!done) return;
            node.gpa.free(self.jobs.orderedRemove(0).namespace);
            self.count.store(self.jobs.items.len, .release);
            self.changed.broadcast();
        }
    }

    /// Whether the namespace of the write that is being done was dropped. For who does it.
    pub fn isForgotten(self: *Queue) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.jobs.items[0].forgotten;
    }

    /// Removes the file of a write.
    fn discard(node: *Node, namespace: []const u8, task: u64) void {
        var buf: [240]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}/{d}", .{ namespace, directory, task }) catch return;
        node.dir.deleteFile(node.io, path) catch {};
    }

    const State = enum { enqueued, processing };

    /// Says that a task has begun, or that it has yet to. Null when it is not to be done:
    /// nobody knows of it any more. Otherwise whether it had begun before.
    fn mark(node: *Node, namespace_name: []const u8, task: u64, state: State) ?bool {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        if (node.meili_queue.isForgotten()) return null;
        const extras = (node.namespaces.get(namespace_name) orelse return null).meili orelse return null;
        extras.mutex.lockUncancelable(node.io);
        defer extras.mutex.unlock(node.io);
        const t = &extras.tasks.items[extras.placeOf(task) orelse return null];
        if (!t.open()) return null;
        const before = eql(u8, t.status, "processing");
        t.status = @tagName(state);
        t.started_at = if (state == .processing) nowSeconds(node) else 0;
        extras.noteLocked(node, t, true);
        return before;
    }

    /// Records how it went, unless what did it has.
    fn close(node: *Node, namespace_name: []const u8, task: u64, started_ns: u64, failed: ?TaskError) void {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        if (node.meili_queue.isForgotten()) return;
        const extras = (node.namespaces.get(namespace_name) orelse return).meili orelse return;
        extras.finish(node, task, "{}", started_ns, failed) catch {};
        discard(node, namespace_name, task);
    }

    /// Does the first of the writes. False when the node stops first.
    fn do(node: *Node, namespace: []const u8, task: u64) bool {
        const self = &node.meili_queue;
        const gpa = node.gpa;
        const started_ns = http.io.monotonicNs();
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const again = mark(node, namespace, task, .processing) orelse return true;

        const lost = TaskError{ .code = "internal", .message = "What was asked for could not be read again.", .err_type = "internal" };
        const path = std.fmt.allocPrint(scratch.allocator(), "{s}/{s}/{d}", .{ namespace, directory, task }) catch return true;
        const bytes = node.dir.readFileAlloc(node.io, path, scratch.allocator(), .unlimited) catch {
            close(node, namespace, task, started_ns, lost);
            return true;
        };
        const put = Put.parse(scratch.allocator(), bytes) catch {
            close(node, namespace, task, started_ns, lost);
            return true;
        };
        // To swap twice is to not swap.
        if (again and eql(u8, put.kind, "indexSwap")) {
            close(node, namespace, task, started_ns, .{
                .code = "internal",
                .message = "The node stopped as the indexes were swapped. See which of them is which before you swap them again.",
                .err_type = "internal",
            });
            return true;
        }
        const headers = [_]http.Header{.{ .name = "Content-Type", .value = put.content_type }};
        const req = http.Request{
            .method = put.method,
            .target = "/",
            .path = "/",
            .query = put.query,
            .headers = &headers,
            .body = bytes[std.mem.indexOfScalar(u8, bytes, '\n').? + 1 ..],
            .keep_alive = false,
        };
        while (self.held.load(.acquire) and !self.stopping.load(.acquire)) http.io.sleepMs(1);
        while (true) {
            var arena = http.Arena.init(gpa, .{});
            defer arena.deinit();
            var res = http.Response{ .gpa = arena.allocator() };
            var ctx = http.Ctx{ .worker_id = 0, .arena = &arena, .deadline = .none };
            var call = Call{
                .node = node,
                .ctx = &ctx,
                .req = &req,
                .res = &res,
                .arena = arena.allocator(),
                .as_meilisearch = true,
                .granted = .{ .root = put.root, .role = put.role, .namespace = namespace, .collections = put.collections },
                .later = .{ .task = task, .again = again },
            };
            const failed: ?TaskError = if (dispatch(&call, put.path)) |_| null else |err| failed: {
                const waits = err == error.Busy;
                if (err == error.Stopping or (waits and self.stopping.load(.acquire))) {
                    _ = mark(node, namespace, task, .enqueued);
                    return false;
                }
                // Another write, by another API, has the index.
                if (waits) {
                    if (self.isForgotten()) return true;
                    http.io.sleepMs(20);
                    continue;
                }
                const why = server.failureOf(err);
                break :failed .{
                    .code = call.error_code orelse why.code,
                    .message = call.detail orelse why.message,
                    .err_type = if (why.status >= 500) "internal" else if (why.status == 401 or why.status == 403) "auth" else "invalid_request",
                };
            };
            close(node, namespace, task, started_ns, failed);
            return true;
        }
    }
};

// ---- Lifecycle & Dispatch ----

pub fn load(node: *Node, entry: *Entry) void {
    var buf: [300]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ entry.namespace, entry.name, sidecar }) catch return;
    const json = node.dir.readFileAlloc(node.io, path, node.gpa, .unlimited) catch return;
    defer node.gpa.free(json);
    entry.ms.store(Meta.create(node.gpa, json) catch null, .release);
}

pub fn handles(first: []const u8) bool {
    const names = [_][]const u8{ "indexes", "multi-search", "tasks", "stats", "version", "swap-indexes", "dumps", "snapshots", "batches" };
    for (names) |name| {
        if (eql(u8, first, name)) return true;
    }
    return false;
}

/// Decides whether a `/keys` request speaks Meilisearch (as opposed to Typesense).
pub fn wantsKeys(call: *Call, rest: []const []const u8) bool {
    if (call.req.header("X-TYPESENSE-API-KEY") != null) return false;
    if (call.req.header("X-Meilisearch-Client") != null) return true;
    if (call.req.method == .PATCH) return true;
    if (call.req.method == .POST) {
        if (std.mem.indexOf(u8, call.req.body, "\"indexes\"") != null and
            std.mem.indexOf(u8, call.req.body, "\"collections\"") == null) return true;
    }
    if (call.req.method == .GET and rest.len == 0) {
        for (call.req.query) |q| {
            if (eql(u8, q.key, "limit") or eql(u8, q.key, "offset")) return true;
        }
    }
    if (rest.len == 1) {
        if (isUuid(rest[0])) return true;
    }
    return false;
}

pub fn route(call: *Call, path: []const []const u8) anyerror!void {
    const asked = Queue.Asked.of(call, path) orelse return dispatch(call, path);
    if (try Queue.isWaitedFor(call, asked)) return Queue.putOff(call, path, asked);
    return dispatch(call, path) catch |err| if (err == error.PutOff) Queue.putOff(call, path, asked) else err;
}

fn dispatch(call: *Call, path: []const []const u8) anyerror!void {
    const method = call.req.method;
    const what = path[0];
    if (eql(u8, what, "version") and path.len == 1) {
        if (method != .GET) return error.MethodNotAllowed;
        try requireAuth(call);
        return server.print(call.res, "{{\"commitSha\":\"\",\"commitDate\":\"\",\"pkgVersion\":\"{s}\",\"zig_search\":\"{f}\"}}", .{ speaks, search.version });
    }
    if (eql(u8, what, "stats") and path.len == 1) {
        if (method != .GET) return error.MethodNotAllowed;
        return globalStats(call);
    }
    if (eql(u8, what, "tasks")) return tasksRoute(call, path[1..]);
    if (eql(u8, what, "keys")) return keysRoute(call, path[1..]);
    if (eql(u8, what, "multi-search") and path.len == 1) {
        return if (method == .POST) multiSearch(call) else error.MethodNotAllowed;
    }
    if (eql(u8, what, "swap-indexes") and path.len == 1) {
        return if (method == .POST) swapIndexes(call) else error.MethodNotAllowed;
    }
    if (eql(u8, what, "dumps") and path.len == 1) {
        return if (method == .POST) createDump(call) else error.MethodNotAllowed;
    }
    if (eql(u8, what, "snapshots") and path.len == 1) {
        return if (method == .POST) createSnapshot(call) else error.MethodNotAllowed;
    }
    if (eql(u8, what, "batches")) return batchesRoute(call, path[1..]);
    if (!eql(u8, what, "indexes")) return error.NotFound;

    if (path.len == 1) return switch (method) {
        .GET => listIndexes(call),
        .POST => createIndex(call),
        else => error.MethodNotAllowed,
    };
    const uid = path[1];
    if (path.len == 2) return switch (method) {
        .GET => getIndex(call, uid),
        .PATCH => updateIndex(call, uid),
        .DELETE => deleteIndex(call, uid),
        else => error.MethodNotAllowed,
    };
    const sub = path[2];
    if (eql(u8, sub, "stats") and path.len == 3) {
        return if (method == .GET) indexStats(call, uid) else error.MethodNotAllowed;
    }
    if (eql(u8, sub, "search") and path.len == 3) {
        return switch (method) {
            .GET, .POST => searchOne(call, uid),
            else => error.MethodNotAllowed,
        };
    }
    if (eql(u8, sub, "facet-search") and path.len == 3) {
        return if (method == .POST) facetSearch(call, uid) else error.MethodNotAllowed;
    }
    if (eql(u8, sub, "similar") and path.len == 3) {
        return if (method == .POST) similarSearch(call, uid) else error.MethodNotAllowed;
    }
    if (eql(u8, sub, "settings")) return settingsRoute(call, uid, path[3..]);
    if (eql(u8, sub, "documents")) return documentsRoute(call, uid, path[3..]);
    return error.NotFound;
}

// ---- Helpers ----

fn nowSeconds(node: *Node) i64 {
    return Io.Timestamp.now(node.io, .real).toSeconds();
}

fn refuse(call: *Call, err: anyerror, code: []const u8, comptime fmt: []const u8, args: anytype) anyerror {
    call.error_code = code;
    call.detail = std.fmt.allocPrint(call.arena, fmt, args) catch return error.OutOfMemory;
    return err;
}

fn param(call: *const Call, key: []const u8) ?[]const u8 {
    for (call.req.query) |q| {
        if (eql(u8, q.key, key)) return q.value;
    }
    return null;
}

fn paramUsize(call: *const Call, key: []const u8, fallback: usize) usize {
    const raw = param(call, key) orelse return fallback;
    return std.fmt.parseInt(usize, raw, 10) catch fallback;
}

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

fn keep(node: *Node, namespace: []const u8, directory: []const u8, json: []const u8) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ namespace, directory, sidecar });
    try writeFile(node, path, json);
}

/// Writes what this API keeps of `entry` into `directory`, where the collection that takes
/// its place is being made, and gives a copy for that one. Caller holds `entry.writer`.
pub fn carry(node: *Node, entry: *Entry, directory: []const u8) !?*Meta {
    const held = entry.ms.load(.acquire) orelse return null;
    const json = try std.json.Stringify.valueAlloc(node.gpa, held.declared, .{});
    defer node.gpa.free(json);
    const meta = try Meta.create(node.gpa, json);
    errdefer meta.destroy(node.gpa);
    try keep(node, entry.namespace, directory, json);
    return meta;
}

fn formatIso(buf: *[32]u8, unix_s: i64) []const u8 {
    const z = @divFloor(unix_s, 86400) + 719468;
    const rem = @mod(unix_s, 86400);
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const year: u64 = @intCast(if (m <= 2) y + 1 else y);
    const hour: u64 = @intCast(@divTrunc(rem, 3600));
    const min: u64 = @intCast(@divTrunc(@mod(rem, 3600), 60));
    const sec: u64 = @intCast(@mod(rem, 60));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ year, m, d, hour, min, sec }) catch "1970-01-01T00:00:00Z";
}

fn parseIso(text: []const u8) ?i64 {
    // Accepts YYYY-MM-DDTHH:MM:SS(.frac)?Z or YYYY-MM-DD
    if (text.len < 10) return null;
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    if (text[4] != '-' or text[7] != '-') return null;
    const month = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    var hour: i64 = 0;
    var min: i64 = 0;
    var sec: i64 = 0;
    if (text.len >= 19 and (text[10] == 'T' or text[10] == ' ')) {
        hour = std.fmt.parseInt(i64, text[11..13], 10) catch return null;
        if (text[13] != ':' or text[16] != ':') return null;
        min = std.fmt.parseInt(i64, text[14..16], 10) catch return null;
        sec = std.fmt.parseInt(i64, text[17..19], 10) catch return null;
        // `+05:00` is five hours before the same time in UTC.
        var at: usize = 19;
        if (at < text.len and text[at] == '.') {
            at += 1;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        }
        const zone = text[at..];
        if (zone.len == 6 and (zone[0] == '+' or zone[0] == '-') and zone[3] == ':') {
            const hours = std.fmt.parseInt(u8, zone[1..3], 10) catch return null;
            const minutes = std.fmt.parseInt(u8, zone[4..6], 10) catch return null;
            const ahead = @as(i64, hours) * 60 + minutes;
            min -= if (zone[0] == '+') ahead else -ahead;
        } else if (zone.len != 0 and !std.ascii.eqlIgnoreCase(zone, "Z")) return null;
    }
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m: u64 = @intCast(month);
    const d: u64 = @intCast(day);
    const doy: u64 = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + d - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days = era * 146097 + @as(i64, @intCast(doe)) - 719468;
    return days * 86400 + hour * 3600 + min * 60 + sec;
}

fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return false;
    for (s, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) continue;
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn randomUuid(io: Io, buf: *[36]u8) ![]const u8 {
    var b: [16]u8 = undefined;
    try io.randomSecure(&b);
    b[6] = (b[6] & 0x0f) | 0x40; // version 4
    b[8] = (b[8] & 0x3f) | 0x80; // variant RFC 4122
    const hex = std.fmt.bytesToHex(b, .lower);
    return std.fmt.bufPrint(buf, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    }) catch unreachable;
}

fn requireAuth(call: *Call) !void {
    const node = call.node;
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    _ = try call.accessLocked(null);
}

fn getExtras(node: *Node, namespace: *Namespace) !*Extras {
    if (namespace.meili) |m| return m;
    const m = try Extras.create(node.gpa);
    namespace.meili = m;
    return m;
}

fn writeEnqueuedTask(call: *Call, uid: u64, index_uid: ?[]const u8, kind: []const u8, enqueued_at: i64) !void {
    call.res.status = 202;
    var iso: [32]u8 = undefined;
    try server.print(call.res, "{{\"taskUid\":{d},\"indexUid\":", .{uid});
    if (index_uid) |u| try server.string(call.res, u) else try server.text(call.res, "null");
    try server.print(call.res, ",\"status\":\"enqueued\",\"type\":\"{s}\",\"enqueuedAt\":\"{s}\"}}", .{ kind, formatIso(&iso, enqueued_at) });
}

fn writeTask(res: *http.Response, t: *const Task) !void {
    var iso_enq: [32]u8 = undefined;
    var iso_start: [32]u8 = undefined;
    var iso_fin: [32]u8 = undefined;
    try server.print(res, "{{\"uid\":{d},\"indexUid\":", .{t.uid});
    if (t.index_uid) |u| try server.string(res, u) else try server.text(res, "null");
    try server.print(res, ",\"status\":\"{s}\",\"type\":\"{s}\",\"details\":{s},\"error\":", .{ t.status, t.kind, t.details_json });
    if (t.error_code) |code| {
        try server.text(res, "{\"message\":");
        try server.string(res, t.error_message orelse "Task failed");
        try server.print(res, ",\"code\":\"{s}\",\"type\":\"{s}\",\"link\":\"https://docs.meilisearch.com/errors#{s}\"}}", .{
            code, t.error_type orelse "invalid_request", code,
        });
    } else {
        try server.text(res, "null");
    }
    if (t.canceled_by) |by| try server.print(res, ",\"canceledBy\":{d}", .{by});
    if (t.open()) {
        try server.print(res, ",\"duration\":null,\"enqueuedAt\":\"{s}\",\"startedAt\":", .{formatIso(&iso_enq, t.enqueued_at)});
        if (t.started_at == 0) try server.text(res, "null") else try server.print(res, "\"{s}\"", .{formatIso(&iso_start, t.started_at)});
        return server.text(res, ",\"finishedAt\":null}");
    }
    const secs: f64 = @as(f64, @floatFromInt(t.duration_ns)) / 1_000_000_000.0;
    try server.print(res, ",\"duration\":\"PT{d:.6}S\",\"enqueuedAt\":\"{s}\",\"startedAt\":\"{s}\",\"finishedAt\":\"{s}\"}}", .{
        secs,
        formatIso(&iso_enq, t.enqueued_at),
        formatIso(&iso_start, t.started_at),
        formatIso(&iso_fin, t.finished_at),
    });
}

fn declaredOf(arena: Allocator, entry: *const Entry) !Declared {
    if (entry.ms.load(.acquire)) |meta| {
        var copy = meta.declared;
        if (copy.uid.len == 0) copy.uid = entry.name;
        return copy;
    }
    // Synthesize a Meilisearch view of a collection created natively or via Typesense.
    const schema = entry.collection.schema;
    var fields: std.ArrayList([]const u8) = .empty;
    var cols: std.ArrayList([]const u8) = .empty;
    var disc: std.ArrayList(DiscoveredField) = .empty;
    for (schema.fields) |f| {
        try fields.append(arena, f);
        // All fields, `*`, are these too.
        try disc.append(arena, .{ .name = f, .kind = .text });
    }
    for (schema.columns) |c| {
        try cols.append(arena, c.name);
        const kind: FieldKind = switch (c.kind) {
            .int => .int,
            .float => .float,
            .keyword => .text,
            .geo => .geo,
        };
        for (disc.items) |*one| {
            if (!eql(u8, one.name, c.name)) continue;
            one.kind = kind;
            break;
        } else try disc.append(arena, .{ .name = c.name, .kind = kind });
    }
    const all_locales = [_]LocalizedAttribute{.{ .locales = try arena.dupe([]const u8, &.{schema.text.stem.code()}), .attributePatterns = &star_list }};
    return .{
        .uid = entry.name,
        .primary_key = schema.id,
        .separator_tokens = try eachByte(arena, schema.text.separators),
        .non_separator_tokens = try eachByte(arena, schema.text.index_symbols),
        .localized_attributes = if (schema.text.stem == .none) &.{} else try arena.dupe(LocalizedAttribute, &all_locales),
        .searchable_attributes = if (fields.items.len > 0) fields.items else &star_list,
        .filterable_attributes = cols.items,
        .sortable_attributes = cols.items,
        .discovered = disc.items,
    };
}

fn eachByte(arena: Allocator, text: []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, text.len);
    for (out, 0..) |*slot, i| slot.* = text[i..][0..1];
    return out;
}

fn isStar(list: []const []const u8) bool {
    return list.len == 1 and eql(u8, list[0], "*");
}

fn schemaOf(arena: Allocator, declared: Declared) !search.document.Schema {
    var fields: std.ArrayList([]const u8) = .empty;
    if (isStar(declared.searchable_attributes)) {
        for (declared.discovered) |d| {
            if (d.kind == .geo or eql(u8, d.name, "_vectors")) continue;
            try fields.append(arena, d.name);
        }
    } else {
        for (declared.searchable_attributes) |name| {
            if (eql(u8, name, "*") or eql(u8, name, "_geo")) continue;
            try fields.append(arena, name);
        }
    }
    if (fields.items.len == 0) {
        try fields.append(arena, declared.primary_key orelse "id");
    }

    var specs: std.ArrayList(search.columns.Spec) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const addCol = struct {
        fn add(a: Allocator, list: *std.ArrayList(search.columns.Spec), map: *std.StringHashMapUnmanaged(void), dec: Declared, name: []const u8) !void {
            if (eql(u8, name, "*")) {
                for (dec.discovered) |d| {
                    if (map.contains(d.name)) continue;
                    try map.put(a, d.name, {});
                    const kind: search.columns.Kind = switch (d.kind) {
                        .geo => .geo,
                        .int, .bool => .int,
                        .float => .float,
                        .text => .keyword,
                    };
                    try list.append(a, .{ .name = d.name, .kind = kind });
                }
                return;
            }
            if (map.contains(name)) return;
            try map.put(a, name, {});
            const kind: search.columns.Kind = if (eql(u8, name, "_geo")) .geo else if (dec.discoveredKind(name)) |dk| switch (dk) {
                .geo => .geo,
                .int, .bool => .int,
                .float => .float,
                .text => .keyword,
            } else .keyword;
            try list.append(a, .{ .name = name, .kind = kind });
        }
    }.add;

    for (declared.filterable_attributes) |name| try addCol(arena, &specs, &seen, declared, name);
    for (declared.sortable_attributes) |name| try addCol(arena, &specs, &seen, declared, name);
    if (declared.distinct_attribute) |name| try addCol(arena, &specs, &seen, declared, name);
    // Any field named in custom ranking rules like `year:desc` needs a column too.
    for (declared.ranking_rules) |rule| {
        if (std.mem.indexOfScalar(u8, rule, ':')) |colon| {
            try addCol(arena, &specs, &seen, declared, rule[0..colon]);
        }
    }

    var seps: std.ArrayList(u8) = .empty;
    for (declared.separator_tokens) |tok| {
        if (tok.len == 1) try seps.append(arena, tok[0]);
    }
    var syms: std.ArrayList(u8) = .empty;
    for (declared.non_separator_tokens) |tok| {
        if (tok.len == 1) try syms.append(arena, tok[0]);
    }
    var stem_lang: search.stemmer.Language = .none;
    outer: for (declared.localized_attributes) |loc_attr| {
        for (loc_attr.locales) |loc| {
            const parsed = search.stemmer.Language.parse(loc) orelse continue;
            if (parsed != .none) {
                stem_lang = parsed;
                break :outer;
            }
        }
    }

    var vecs: std.ArrayList(search.vector.Spec) = .empty;
    for (declared.embedders) |emb| {
        if (emb.dimensions == 0 or emb.name.len == 0) continue;
        const metric: search.vector.Metric = if (std.ascii.eqlIgnoreCase(emb.metric, "dot") or std.ascii.eqlIgnoreCase(emb.metric, "ip"))
            .dot
        else if (std.ascii.eqlIgnoreCase(emb.metric, "l2"))
            .l2
        else
            .cosine;
        const vfield = try std.fmt.allocPrint(arena, "_vectors.{s}", .{emb.name});
        try vecs.append(arena, .{ .name = vfield, .dims = emb.dimensions, .metric = metric });
    }

    return .{
        .id = declared.primary_key orelse "id",
        .fields = fields.items,
        .columns = specs.items,
        .vectors = vecs.items,
        .text = .{
            .separators = seps.items,
            .index_symbols = syms.items,
            .stem = stem_lang,
        },
    };
}

fn sameSchema(a: search.document.Schema, b: search.document.Schema) bool {
    if (!eql(u8, a.id, b.id)) return false;
    if (a.fields.len != b.fields.len or a.columns.len != b.columns.len or a.vectors.len != b.vectors.len) return false;
    for (a.fields, b.fields) |x, y| if (!eql(u8, x, y)) return false;
    for (a.columns, b.columns) |x, y| if (!eql(u8, x.name, y.name) or x.kind != y.kind) return false;
    for (a.vectors, b.vectors) |x, y| if (!eql(u8, x.name, y.name) or x.dims != y.dims or x.metric != y.metric or x.quantization != y.quantization) return false;
    if (!eql(u8, a.text.separators, b.text.separators)) return false;
    if (!eql(u8, a.text.index_symbols, b.text.index_symbols)) return false;
    if (a.text.stem != b.text.stem) return false;
    return true;
}

/// Rebuilds an entry's collection in place when its Meilisearch schema changes,
/// preserving all existing stored documents and swapping atomically.
fn applyDeclared(call: *Call, entry: *Entry, declared: Declared) !*Entry {
    const node = call.node;
    const io = node.io;
    const json = try std.json.Stringify.valueAlloc(call.arena, declared, .{});
    // Only what the settings change: they do not say all of a collection made by another API.
    const was = try schemaOf(call.arena, try declaredOf(call.arena, entry));
    const schema = try entry.collection.schema.changed(call.arena, was, try schemaOf(call.arena, declared));
    const same = sameSchema(schema, entry.collection.schema);
    // Nothing has been changed so far: the whole request can be done again later.
    if (!same and call.granted == null and entry.collection.stats().documents > node.options.rebuild_at_once) return error.PutOff;
    const meta = try Meta.create(node.gpa, json);

    if (same) {
        errdefer meta.destroy(node.gpa);
        try keep(node, entry.namespace, entry.name, json);
        meta.older = entry.ms.load(.acquire);
        entry.ms.store(meta, .release);
        server.add(&entry.generation, 1);
        return entry;
    }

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
            if (call.granted != null and node.meili_queue.stopping.load(.acquire)) return error.Stopping;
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
    const other = try typesense.carry(node, entry, beside);
    var other_given = false;
    errdefer if (!other_given) if (other) |one| one.destroy(node.gpa);

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const namespace = node.namespaces.get(entry.namespace) orelse return error.NotFound;
    if (namespace.collections.get(entry.name) != entry) return error.NotFound;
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
        ns_dir.rename(entry.name, ns_dir, beside, io) catch {};
        ns_dir.rename(aside, ns_dir, entry.name, io) catch {};
        namespace.collections.putAssumeCapacity(entry.name, entry);
        return err;
    };
    made_given = true;
    fresh.ms.store(meta, .release);
    meta_given = true;
    fresh.ts.store(other, .release);
    other_given = true;
    entry.aside = aside_path;
    entry.dropped.store(true, .release);
    // Caller holds a ref on `entry` and releases it; give caller a ref on `fresh` too?
    // No: keep `fresh` ref owned by namespace and release old namespace ref here.
    entry.release();
    _ = fresh.refs.fetchAdd(1, .acq_rel);
    return fresh;
}

// ---- Indexes ----

fn writeIndexInfo(call: *Call, entry: *const Entry) !void {
    const dec = try declaredOf(call.arena, entry);
    var c_iso: [32]u8 = undefined;
    var u_iso: [32]u8 = undefined;
    try server.text(call.res, "{\"uid\":");
    try server.string(call.res, entry.name);
    try server.print(call.res, ",\"createdAt\":\"{s}\",\"updatedAt\":\"{s}\",\"primaryKey\":", .{
        formatIso(&c_iso, dec.created_at),
        formatIso(&u_iso, dec.updated_at),
    });
    if (dec.primary_key) |pk| try server.string(call.res, pk) else try server.text(call.res, "null");
    try server.text(call.res, "}");
}

fn listIndexes(call: *Call) !void {
    const node = call.node;
    const offset = paramUsize(call, "offset", 0);
    const limit = paramUsize(call, "limit", 20);
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    var entries: std.ArrayList(*Entry) = .empty;
    var it = namespace.collections.valueIterator();
    while (it.next()) |slot| {
        if (!server.allows(access.collections, slot.*.name)) continue;
        try entries.append(call.arena, slot.*);
    }
    std.sort.pdq(*Entry, entries.items, {}, struct {
        fn less(_: void, a: *Entry, b: *Entry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    const total = entries.items.len;
    const start = @min(offset, total);
    const end = @min(start +| limit, total);
    try server.text(call.res, "{\"results\":[");
    for (entries.items[start..end], 0..) |entry, i| {
        if (i > 0) try server.text(call.res, ",");
        try writeIndexInfo(call, entry);
    }
    try server.print(call.res, "],\"offset\":{d},\"limit\":{d},\"total\":{d}}}", .{ offset, limit, total });
}

fn createIndex(call: *Call) !void {
    const started_ns = http.io.monotonicNs();
    const Body = struct { uid: []const u8 = "", primaryKey: ?[]const u8 = null };
    const body = std.json.parseFromSliceLeaky(Body, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "bad_request", "Invalid JSON body.", .{}),
    };
    if (body.uid.len == 0 or !server.validName(body.uid)) {
        return refuse(call, error.InvalidName, "invalid_index_uid", "Index uid `{s}` is invalid.", .{body.uid});
    }
    const node = call.node;
    const io = node.io;
    const now_s = nowSeconds(node);

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin or !server.allows(access.collections, body.uid)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const extras = try getExtras(node, namespace);

    if (namespace.collections.contains(body.uid)) {
        const msg = try std.fmt.allocPrint(call.arena, "Index `{s}` already exists.", .{body.uid});
        const details = try std.fmt.allocPrint(call.arena, "{{\"primaryKey\":{s}}}", .{
            if (body.primaryKey) |pk| try std.json.Stringify.valueAlloc(call.arena, pk, .{}) else "null",
        });
        const task_uid = try recordIn(call, extras, body.uid, "indexCreation", details, now_s, started_ns, .{
            .code = "index_already_exists",
            .message = msg,
            .err_type = "invalid_request",
        });
        return writeEnqueuedTask(call, task_uid, body.uid, "indexCreation", now_s);
    }
    if (namespace.max_collections != 0 and namespace.collections.count() >= namespace.max_collections) {
        return error.QuotaExceeded;
    }

    _ = try createIndexLocked(call.arena, node, namespace, body.uid, body.primaryKey, now_s);
    const details = try std.fmt.allocPrint(call.arena, "{{\"primaryKey\":{s}}}", .{
        if (body.primaryKey) |pk| try std.json.Stringify.valueAlloc(call.arena, pk, .{}) else "null",
    });
    const task_uid = try recordIn(call, extras, body.uid, "indexCreation", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, body.uid, "indexCreation", now_s);
}

fn createIndexLocked(arena: Allocator, node: *Node, namespace: *Namespace, uid: []const u8, primary_key: ?[]const u8, now_s: i64) !*Entry {
    const declared = Declared{
        .uid = uid,
        .primary_key = primary_key,
        .created_at = now_s,
        .updated_at = now_s,
    };
    const json = try std.json.Stringify.valueAlloc(arena, declared, .{});
    const schema = try schemaOf(arena, declared);
    const meta = try Meta.create(node.gpa, json);
    var meta_given = false;
    errdefer if (!meta_given) meta.destroy(node.gpa);

    try namespace.checkWhole(uid);
    if (namespace.clash(uid) != null) return error.Exists;
    var ns_dir = try node.dir.openDir(node.io, namespace.name, .{});
    defer ns_dir.close(node.io);
    var collection = try Collection.create(node.gpa, node.io, ns_dir, uid, schema, .{ .sync = node.options.sync });
    var col_given = false;
    errdefer if (!col_given) {
        collection.close();
        ns_dir.deleteTree(node.io, uid) catch {};
    };
    try keep(node, namespace.name, uid, json);
    const entry = try node.addEntry(namespace, uid, collection);
    col_given = true;
    entry.ms.store(meta, .release);
    meta_given = true;
    return entry;
}

fn getIndex(call: *Call, uid: []const u8) !void {
    const entry = call.enter(uid, .read, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    return writeIndexInfo(call, entry);
}

fn updateIndex(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const Body = struct { primaryKey: ?[]const u8 = null };
    const body = std.json.parseFromSliceLeaky(Body, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidBody, "bad_request", "Invalid JSON body.", .{}),
    };
    const entry = call.enter(uid, .admin, null) catch |err| return noIndex(call, uid, err);
    var held: *Entry = entry;
    defer held.release();
    try call.lockWriter(held);
    defer held.writer.unlock(call.node.io);
    if (held.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    const now_s = nowSeconds(call.node);
    var dec = try declaredOf(call.arena, held);
    if (body.primaryKey) |pk| {
        if (dec.primary_key != null and !eql(u8, dec.primary_key.?, pk) and held.collection.stats().documents > 0) {
            const msg = try std.fmt.allocPrint(call.arena, "Index `{s}`: primary key cannot be changed once documents exist.", .{uid});
            const task_uid = try recordNsTask(call, uid, "indexUpdate", try std.fmt.allocPrint(call.arena, "{{\"primaryKey\":{s}}}", .{
                try std.json.Stringify.valueAlloc(call.arena, pk, .{}),
            }), now_s, started_ns, .{
                .code = "index_primary_key_already_exists",
                .message = msg,
                .err_type = "invalid_request",
            });
            return writeEnqueuedTask(call, task_uid, uid, "indexUpdate", now_s);
        }
        dec.primary_key = pk;
    }
    dec.updated_at = now_s;
    const saved_pk: ?[]const u8 = if (dec.primary_key) |pk| try call.arena.dupe(u8, pk) else null;
    const updated = try applyDeclared(call, held, dec);
    if (updated != held) {
        updated.release();
    }

    const task_uid = try recordNsTask(call, uid, "indexUpdate", try std.fmt.allocPrint(call.arena, "{{\"primaryKey\":{s}}}", .{
        if (saved_pk) |pk| try std.json.Stringify.valueAlloc(call.arena, pk, .{}) else "null",
    }), now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "indexUpdate", now_s);
}

fn deleteIndex(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const node = call.node;
    const io = node.io;
    const now_s = nowSeconds(node);

    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role != .admin or !server.allows(access.collections, uid)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const extras = try getExtras(node, namespace);

    try namespace.checkWhole(uid);
    const entry = namespace.collections.get(uid) orelse {
        const msg = try std.fmt.allocPrint(call.arena, "Index `{s}` not found.", .{uid});
        const task_uid = try recordIn(call, extras, uid, "indexDeletion", "{}", now_s, started_ns, .{
            .code = "index_not_found",
            .message = msg,
            .err_type = "invalid_request",
        });
        return writeEnqueuedTask(call, task_uid, uid, "indexDeletion", now_s);
    };
    const deleted_docs = entry.collection.stats().documents;
    _ = namespace.collections.remove(uid);
    // Clean up any aliases pointing at this index.
    var gone: std.ArrayList([]const u8) = .empty;
    var all_aliases = namespace.aliases.iterator();
    while (all_aliases.next()) |alias| {
        if (eql(u8, alias.value_ptr.*, uid)) try gone.append(call.arena, alias.key_ptr.*);
    }
    for (gone.items) |alias| {
        const pair = namespace.aliases.fetchRemove(alias).?;
        node.gpa.free(pair.key);
        node.gpa.free(pair.value);
    }
    if (gone.items.len > 0) node.save() catch {};
    node.retireEntryLocked(entry);

    const details = try std.fmt.allocPrint(call.arena, "{{\"deletedDocuments\":{d}}}", .{deleted_docs});
    const task_uid = try recordIn(call, extras, uid, "indexDeletion", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "indexDeletion", now_s);
}

fn swapIndexes(call: *Call) !void {
    const started_ns = http.io.monotonicNs();
    const Pair = struct { indexes: []const []const u8 = &.{}, rename: bool = false };
    const pairs = std.json.parseFromSliceLeaky([]const Pair, call.arena, call.req.body, .{ .ignore_unknown_fields = true }) catch {
        return refuse(call, error.InvalidBody, "bad_request", "Expected an array of index pairs to swap.", .{});
    };
    const node = call.node;
    const io = node.io;
    const now_s = nowSeconds(node);

    // Verify admin auth and snapshot target namespace name before taking per-entry writer locks
    // (preserving global lock order: entry.writer -> node.lock).
    var missing: ?[]const u8 = null;
    const ns_name = blk: {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        // Every pair is looked at before any is swapped: it is all of them or none.
        var named: std.StringHashMapUnmanaged(void) = .empty;
        for (pairs) |pair| {
            if (pair.indexes.len != 2) return refuse(call, error.InvalidBody, "invalid_swap_indexes", "Each swap requires exactly two index uids.", .{});
            for (pair.indexes, 0..) |uid, at| {
                if (!server.validName(uid)) return error.InvalidName;
                if (!server.allows(access.collections, uid)) return error.Forbidden;
                try namespace.checkWhole(uid);
                if ((try named.getOrPut(call.arena, uid)).found_existing) return refuse(call, error.InvalidParameter, "invalid_swap_duplicate_index_found", "Index `{s}` is in the swaps more than once.", .{uid});
                // Only a rename may name an index that is not there, as what it is to be called.
                if (missing == null and !(pair.rename and at == 1) and !namespace.collections.contains(uid)) missing = try call.arena.dupe(u8, uid);
            }
        }
        break :blk try call.arena.dupe(u8, access.namespace);
    };

    const details = try std.fmt.allocPrint(call.arena, "{{\"swaps\":{s}}}", .{try std.json.Stringify.valueAlloc(call.arena, pairs, .{})});
    if (missing) |uid| {
        const task_uid = try recordNsTask(call, null, "indexSwap", details, now_s, started_ns, .{
            .code = "index_not_found",
            .message = try std.fmt.allocPrint(call.arena, "Index `{s}` not found.", .{uid}),
            .err_type = "invalid_request",
        });
        return writeEnqueuedTask(call, task_uid, null, "indexSwap", now_s);
    }

    for (pairs) |pair| {
        const a_name = pair.indexes[0];
        const b_name = pair.indexes[1];
        if (!server.validName(a_name) or !server.validName(b_name)) return error.InvalidName;
        if (eql(u8, a_name, b_name)) continue;

        // Retain refs under shared lock so we can acquire writer mutexes in deterministic address order.
        var a_held: ?*Entry = null;
        var b_held: ?*Entry = null;
        {
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            try call.notForgotten();
            const namespace = node.namespaces.get(ns_name) orelse return error.NotFound;
            if (namespace.collections.get(a_name)) |e| {
                _ = e.refs.fetchAdd(1, .acq_rel);
                a_held = e;
            }
            if (namespace.collections.get(b_name)) |e| {
                _ = e.refs.fetchAdd(1, .acq_rel);
                b_held = e;
            }
        }
        defer if (a_held) |e| e.release();
        defer if (b_held) |e| e.release();
        if (a_held == null and b_held == null) {
            return refuse(call, error.NotFound, "index_not_found", "Index `{s}` not found.", .{a_name});
        }

        // Acquire writer mutexes in deterministic pointer order (prevents AB-BA deadlocks).
        var first_w: ?*Entry = null;
        var second_w: ?*Entry = null;
        if (a_held != null and b_held != null) {
            if (@intFromPtr(a_held.?) < @intFromPtr(b_held.?)) {
                first_w = a_held;
                second_w = b_held;
            } else {
                first_w = b_held;
                second_w = a_held;
            }
        } else {
            first_w = a_held orelse b_held;
        }
        if (first_w) |fw| try call.lockWriter(fw);
        defer if (first_w) |fw| fw.writer.unlock(io);
        if (second_w) |sw| try call.lockWriter(sw);
        defer if (second_w) |sw| sw.writer.unlock(io);

        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        try call.notForgotten();
        const namespace = node.namespaces.get(ns_name) orelse return error.NotFound;
        const a_entry = namespace.collections.get(a_name);
        const b_entry = namespace.collections.get(b_name);
        if (a_entry != a_held or b_entry != b_held) return error.Busy;
        if (a_entry != null and a_entry.?.dropped.load(.acquire)) return error.NotFound;
        if (b_entry != null and b_entry.?.dropped.load(.acquire)) return error.NotFound;

        var ns_dir = try node.dir.openDir(io, namespace.name, .{});
        defer ns_dir.close(io);
        var tmp_buf: [160]u8 = undefined;
        // Both names are in it, for `typesense.tidy` to finish or undo half a swap.
        const tmp_name = try std.fmt.bufPrint(&tmp_buf, ".trade-{s}.{s}", .{ a_name, b_name });
        ns_dir.deleteTree(io, tmp_name) catch {};
        if (a_entry != null and b_entry != null) {
            const new_a = try node.gpa.dupe(u8, b_name);
            errdefer node.gpa.free(new_a);
            const new_b = try node.gpa.dupe(u8, a_name);
            errdefer node.gpa.free(new_b);
            try a_entry.?.retired_names.ensureUnusedCapacity(node.gpa, 1);
            try b_entry.?.retired_names.ensureUnusedCapacity(node.gpa, 1);
            try a_entry.?.retired_boxes.ensureUnusedCapacity(node.gpa, 1);
            try b_entry.?.retired_boxes.ensureUnusedCapacity(node.gpa, 1);
            try ns_dir.rename(a_name, ns_dir, tmp_name, io);
            try ns_dir.rename(b_name, ns_dir, a_name, io);
            try ns_dir.rename(tmp_name, ns_dir, b_name, io);
            _ = namespace.collections.remove(a_name);
            _ = namespace.collections.remove(b_name);
            try a_entry.?.updateNameLocked(new_a);
            try b_entry.?.updateNameLocked(new_b);
            try namespace.collections.put(node.gpa, a_entry.?.name, a_entry.?);
            try namespace.collections.put(node.gpa, b_entry.?.name, b_entry.?);
            server.add(&a_entry.?.generation, 1);
            server.add(&b_entry.?.generation, 1);
        } else if (a_entry) |ae| {
            const new_name = try node.gpa.dupe(u8, b_name);
            errdefer node.gpa.free(new_name);
            try ae.retired_names.ensureUnusedCapacity(node.gpa, 1);
            try ae.retired_boxes.ensureUnusedCapacity(node.gpa, 1);
            try ns_dir.rename(a_name, ns_dir, b_name, io);
            _ = namespace.collections.remove(a_name);
            try ae.updateNameLocked(new_name);
            try namespace.collections.put(node.gpa, ae.name, ae);
            server.add(&ae.generation, 1);
        } else if (b_entry) |be| {
            const new_name = try node.gpa.dupe(u8, a_name);
            errdefer node.gpa.free(new_name);
            try be.retired_names.ensureUnusedCapacity(node.gpa, 1);
            try be.retired_boxes.ensureUnusedCapacity(node.gpa, 1);
            try ns_dir.rename(b_name, ns_dir, a_name, io);
            _ = namespace.collections.remove(b_name);
            try be.updateNameLocked(new_name);
            try namespace.collections.put(node.gpa, be.name, be);
            server.add(&be.generation, 1);
        }
    }
    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    try call.notForgotten();
    const namespace = node.namespaces.get(ns_name) orelse return error.NotFound;
    const extras = try getExtras(node, namespace);
    const task_uid = try recordIn(call, extras, null, "indexSwap", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, null, "indexSwap", now_s);
}

fn noIndex(call: *Call, uid: []const u8, err: anyerror) anyerror {
    if (err == error.NotFound) return refuse(call, error.NotFound, "index_not_found", "Index `{s}` not found.", .{uid});
    return err;
}

fn recordNsTask(
    call: *Call,
    index_uid: ?[]const u8,
    kind: []const u8,
    details_json: []const u8,
    enqueued_at: i64,
    started_ns: u64,
    err_info: ?TaskError,
) !u64 {
    const node = call.node;
    {
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const access = try call.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        if (namespace.meili) |extras| {
            return recordIn(call, extras, index_uid, kind, details_json, enqueued_at, started_ns, err_info);
        }
    }
    node.lock.lockUncancelable(node.io);
    defer node.lock.unlock(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const extras = try getExtras(node, namespace);
    return recordIn(call, extras, index_uid, kind, details_json, enqueued_at, started_ns, err_info);
}

/// Records what was done as a task: a new one, or the one it was put off as.
fn recordIn(
    call: *Call,
    extras: *Extras,
    index_uid: ?[]const u8,
    kind: []const u8,
    details_json: []const u8,
    enqueued_at: i64,
    started_ns: u64,
    err_info: ?TaskError,
) !u64 {
    const later = call.later orelse return extras.record(call.node, index_uid, kind, details_json, enqueued_at, started_ns, err_info);
    var failed = err_info;
    // Done before the node stopped, which was before it could say so.
    if (later.again) if (err_info) |e| {
        if (eql(u8, kind, "indexCreation") and eql(u8, e.code, "index_already_exists")) failed = null;
        if (eql(u8, kind, "indexDeletion") and eql(u8, e.code, "index_not_found")) failed = null;
    };
    try extras.finish(call.node, later.task, details_json, started_ns, failed);
    return later.task;
}

// ---- Stats ----

fn dirBytes(io: Io, parent: Io.Dir, sub: []const u8) u64 {
    var dir = parent.openDir(io, sub, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file) {
            const st = dir.statFile(io, entry.name, .{}) catch continue;
            total += st.size;
        } else if (entry.kind == .directory) {
            total += dirBytes(io, dir, entry.name);
        }
    }
    return total;
}

fn globalStats(call: *Call) !void {
    const node = call.node;
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const db_size = dirBytes(node.io, node.dir, namespace.name);
    var last_update: i64 = 0;
    var entries: std.ArrayList(*Entry) = .empty;
    var it = namespace.collections.valueIterator();
    while (it.next()) |slot| {
        if (!server.allows(access.collections, slot.*.name)) continue;
        try entries.append(call.arena, slot.*);
        if (slot.*.ms.load(.acquire)) |m| {
            if (m.declared.updated_at > last_update) last_update = m.declared.updated_at;
        }
    }
    try server.print(call.res, "{{\"databaseSize\":{d},\"usedDatabaseSize\":{d},\"lastUpdate\":", .{ db_size, db_size });
    if (last_update > 0) {
        var iso: [32]u8 = undefined;
        try server.print(call.res, "\"{s}\"", .{formatIso(&iso, last_update)});
    } else {
        try server.text(call.res, "null");
    }
    try server.text(call.res, ",\"indexes\":{");
    for (entries.items, 0..) |entry, i| {
        if (i > 0) try server.text(call.res, ",");
        try server.string(call.res, entry.name);
        const docs = entry.collection.stats().documents;
        try server.print(call.res, ":{{\"numberOfDocuments\":{d},\"isIndexing\":{},\"fieldDistribution\":{{}}}}", .{ docs, if (namespace.meili) |extras| extras.indexing(node, entry.name) else false });
    }
    try server.text(call.res, "}}");
}

fn writeFieldDistribution(arena: Allocator, res: *http.Response, entry: *Entry) !void {
    const docs = entry.collection.stats().documents;
    var counts: std.StringHashMapUnmanaged(u64) = .empty;
    var order: std.ArrayList([]const u8) = .empty;
    if (docs > 0 and docs <= 5000) {
        var cursor: ?search.collection.Cursor = null;
        while (true) {
            const pg = try entry.collection.page(arena, cursor, 1000, 4 << 20);
            for (pg.documents) |raw| {
                const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch continue;
                if (parsed != .object) continue;
                var it = parsed.object.iterator();
                while (it.next()) |kv| {
                    const gop = try counts.getOrPut(arena, kv.key_ptr.*);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = 1;
                        try order.append(arena, kv.key_ptr.*);
                    } else {
                        gop.value_ptr.* += 1;
                    }
                }
            }
            cursor = pg.next orelse break;
        }
    } else if (docs > 0) {
        const dec = try declaredOf(arena, entry);
        for (dec.discovered) |d| {
            try counts.put(arena, d.name, docs);
            try order.append(arena, d.name);
        }
    }
    try server.text(res, "{");
    for (order.items, 0..) |fname, i| {
        if (i > 0) try server.text(res, ",");
        try server.string(res, fname);
        try server.print(res, ":{d}", .{counts.get(fname).?});
    }
    try server.text(res, "}");
}

fn indexStats(call: *Call, uid: []const u8) !void {
    const entry = call.enter(uid, .read, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const docs = entry.collection.stats().documents;
    const indexing = busy: {
        const node = call.node;
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const namespace = node.namespaces.get(entry.namespace) orelse break :busy false;
        break :busy if (namespace.meili) |extras| extras.indexing(node, uid) else false;
    };
    try server.print(call.res, "{{\"numberOfDocuments\":{d},\"isIndexing\":{},\"fieldDistribution\":", .{ docs, indexing });
    try writeFieldDistribution(call.arena, call.res, entry);
    try server.text(call.res, "}");
}

// ---- Tasks ----

/// Which tasks a request is about.
const TaskFilter = struct {
    uids: ?[]const u8 = null,
    statuses: ?[]const u8 = null,
    types: ?[]const u8 = null,
    indexes: ?[]const u8 = null,
    canceled_by: ?[]const u8 = null,
    /// Before and after, for when a task was enqueued, started and finished.
    times: [6]?i64 = @splat(null),
    given: bool = false,

    const time_names = [_][]const u8{ "beforeEnqueuedAt", "afterEnqueuedAt", "beforeStartedAt", "afterStartedAt", "beforeFinishedAt", "afterFinishedAt" };

    /// Refuses what it does not know: a filter that was left out would let every task pass.
    fn of(call: *Call, also: []const []const u8) !TaskFilter {
        var self = TaskFilter{};
        next: for (call.req.query) |one| {
            for (also) |name| if (eql(u8, one.key, name)) continue :next;
            const value = std.mem.trim(u8, one.value, " ");
            if (eql(u8, one.key, "uids")) {
                self.uids = value;
                if (!eql(u8, value, "*")) {
                    var parts = std.mem.tokenizeAny(u8, value, ", ");
                    while (parts.next()) |part| _ = std.fmt.parseInt(u64, part, 10) catch return refuse(call, error.InvalidParameter, "invalid_task_uids", "`{s}` is not a task uid.", .{part});
                }
            } else if (eql(u8, one.key, "statuses")) {
                self.statuses = value;
                var parts = std.mem.tokenizeAny(u8, value, ", ");
                while (parts.next()) |part| {
                    for ([_][]const u8{ "enqueued", "processing", "succeeded", "failed", "canceled", "*" }) |known| {
                        if (eql(u8, part, known)) break;
                    } else return refuse(call, error.InvalidParameter, "invalid_task_statuses", "`{s}` is not a task status.", .{part});
                }
            } else if (eql(u8, one.key, "types")) {
                self.types = value;
            } else if (eql(u8, one.key, "indexUids")) {
                self.indexes = value;
            } else if (eql(u8, one.key, "canceledBy")) {
                self.canceled_by = value;
            } else for (time_names, &self.times) |name, *slot| {
                if (!eql(u8, one.key, name)) continue;
                slot.* = parseIso(value) orelse return refuse(call, error.InvalidParameter, "invalid_task_date", "`{s}` is not a date.", .{name});
                break;
            } else return refuse(call, error.InvalidParameter, "bad_request", "Unknown parameter `{s}`.", .{one.key});
            self.given = true;
        }
        return self;
    }

    fn passes(self: *const TaskFilter, task: *const Task) bool {
        if (self.canceled_by) |list| if (task.canceled_by == null or !csvContainsU64(list, task.canceled_by.?)) return false;
        if (self.uids) |list| if (!eql(u8, list, "*") and !csvContainsU64(list, task.uid)) return false;
        if (self.statuses) |list| if (!csvContains(list, "*") and !csvContains(list, task.status)) return false;
        if (self.types) |list| if (!csvContains(list, "*") and !csvContains(list, task.kind)) return false;
        if (self.indexes) |list| if (!csvContains(list, "*")) {
            if (task.index_uid == null or !csvContains(list, task.index_uid.?)) return false;
        };
        for ([_]i64{ task.enqueued_at, task.started_at, task.finished_at }, 0..) |at, i| {
            // Not started or not finished, which is before and after nothing.
            const never = at == 0 and task.open();
            if (self.times[i * 2]) |before| if (never or at >= before) return false;
            if (self.times[i * 2 + 1]) |after| if (never or at <= after) return false;
        }
        return true;
    }
};

fn tasksRoute(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const method = call.req.method;
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const extras = namespace.meili;

    if (rest.len == 0 and method == .GET) {
        const limit = paramUsize(call, "limit", 20);
        const from_param = param(call, "from");
        const from_uid: ?u64 = if (from_param) |s| std.fmt.parseInt(u64, s, 10) catch null else null;
        const filter = try TaskFilter.of(call, &.{ "limit", "from", "reverse" });

        try server.text(call.res, "{\"results\":[");
        var matched: usize = 0;
        var emitted: usize = 0;
        var next_uid: ?u64 = null;
        if (extras) |ex| {
            ex.mutex.lockUncancelable(node.io);
            defer ex.mutex.unlock(node.io);
            var idx: usize = ex.tasks.items.len;
            while (idx > 0) {
                idx -= 1;
                const t = &ex.tasks.items[idx];
                if (t.index_uid) |tuid| {
                    if (!server.allows(access.collections, tuid)) continue;
                } else if (access.role != .admin and !server.allows(access.collections, "*")) continue;
                if (from_uid) |f| if (t.uid > f) continue;
                if (!filter.passes(t)) continue;
                matched += 1;
                if (emitted < limit) {
                    if (emitted > 0) try server.text(call.res, ",");
                    try writeTask(call.res, t);
                    emitted += 1;
                } else if (next_uid == null) {
                    next_uid = t.uid;
                }
            }
        }
        try server.print(call.res, "],\"total\":{d},\"limit\":{d},\"from\":", .{ matched, limit });
        if (from_uid) |f| try server.print(call.res, "{d}", .{f}) else try server.text(call.res, "null");
        try server.text(call.res, ",\"next\":");
        if (next_uid) |n| try server.print(call.res, "{d}", .{n}) else try server.text(call.res, "null");
        return server.text(call.res, "}");
    }
    if (rest.len == 1 and method == .GET) {
        const want = std.fmt.parseInt(u64, rest[0], 10) catch return refuse(call, error.InvalidParameter, "invalid_task_uid", "Invalid task uid.", .{});
        if (extras) |ex| {
            ex.mutex.lockUncancelable(node.io);
            defer ex.mutex.unlock(node.io);
            // From the newest: a client asks after the task it has just been given.
            var at = ex.tasks.items.len;
            while (at > 0) {
                at -= 1;
                const t = &ex.tasks.items[at];
                if (t.uid == want) {
                    if (t.index_uid) |tuid| {
                        if (!server.allows(access.collections, tuid)) return error.Forbidden;
                    } else if (access.role != .admin and !server.allows(access.collections, "*")) return error.Forbidden;
                    return writeTask(call.res, t);
                }
            }
        }
        return refuse(call, error.NotFound, "task_not_found", "Task `{d}` not found.", .{want});
    }
    if (rest.len == 0 and method == .DELETE) {
        if (access.role != .admin) return error.Forbidden;
        const now_s = nowSeconds(node);
        const started_ns = http.io.monotonicNs();
        const filter = try TaskFilter.of(call, &.{});
        if (!filter.given) return refuse(call, error.InvalidParameter, "missing_task_filters", "Query parameters to filter the tasks to delete are missing. `uids=*` is every task.", .{});
        var deleted: usize = 0;
        if (extras) |ex| {
            ex.mutex.lockUncancelable(node.io);
            defer ex.mutex.unlock(node.io);
            var i: usize = 0;
            while (i < ex.tasks.items.len) {
                const t = &ex.tasks.items[i];
                // Of those the key may see, as when they are listed.
                const seen = if (t.index_uid) |tuid| server.allows(access.collections, tuid) else server.allows(access.collections, "*");
                const match = seen and !t.open() and filter.passes(t);
                if (match) {
                    var removed = ex.tasks.orderedRemove(i);
                    removed.deinit(node.gpa);
                    deleted += 1;
                } else {
                    i += 1;
                }
            }
            if (deleted > 0) ex.saveLocked(node);
        }
        const details = try std.fmt.allocPrint(call.arena, "{{\"matchedTasks\":{d},\"deletedTasks\":{d}}}", .{ deleted, deleted });
        const uid = if (extras) |ex| try ex.record(node, null, "taskDeletion", details, now_s, started_ns, null) else 0;
        return writeEnqueuedTask(call, uid, null, "taskDeletion", now_s);
    }
    if (rest.len == 1 and eql(u8, rest[0], "cancel") and method == .POST) {
        if (access.role != .admin) return error.Forbidden;
        const filter = try TaskFilter.of(call, &.{});
        if (!filter.given) return refuse(call, error.InvalidParameter, "missing_task_filters", "Query parameters to filter the tasks to cancel are missing. `uids=*` is every task.", .{});
        const now_s = nowSeconds(node);
        const uid = if (extras) |ex| uid: {
            const started_ns = http.io.monotonicNs();
            ex.mutex.lockUncancelable(node.io);
            defer ex.mutex.unlock(node.io);
            const number = ex.numberLocked();
            var matched: usize = 0;
            var canceled: usize = 0;
            for (ex.tasks.items) |*t| {
                if (!t.open() or !seesTask(access, t) or !filter.passes(t)) continue;
                matched += 1;
                // What has begun is done to its end.
                if (!node.meili_queue.take(node.gpa, namespace.name, t.uid)) continue;
                canceled += 1;
                t.status = "canceled";
                t.canceled_by = number;
                t.finished_at = now_s;
                t.started_at = now_s;
                ex.noteLocked(node, t, true);
                Queue.discard(node, namespace.name, t.uid);
            }
            const details = try std.fmt.allocPrint(call.arena, "{{\"matchedTasks\":{d},\"canceledTasks\":{d}}}", .{ matched, canceled });
            try ex.recordLocked(node, number, null, "taskCancelation", details, now_s, started_ns, null);
            break :uid number;
        } else 0;
        return writeEnqueuedTask(call, uid, null, "taskCancelation", now_s);
    }
    return error.MethodNotAllowed;
}

fn csvContains(csv: []const u8, needle: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, csv, ',');
    while (it.next()) |part| {
        if (eql(u8, std.mem.trim(u8, part, " "), needle)) return true;
    }
    return false;
}

fn csvContainsU64(csv: []const u8, needle: u64) bool {
    var it = std.mem.tokenizeScalar(u8, csv, ',');
    while (it.next()) |part| {
        const parsed = std.fmt.parseInt(u64, std.mem.trim(u8, part, " "), 10) catch continue;
        if (parsed == needle) return true;
    }
    return false;
}

// ---- Documents ----

fn documentsRoute(call: *Call, uid: []const u8, rest: []const []const u8) !void {
    const method = call.req.method;
    if (rest.len == 0) return switch (method) {
        .POST => addOrUpdateDocuments(call, uid, false),
        .PUT => addOrUpdateDocuments(call, uid, true),
        .GET => listDocuments(call, uid),
        .DELETE => deleteAllDocuments(call, uid),
        else => error.MethodNotAllowed,
    };
    if (rest.len == 1 and eql(u8, rest[0], "delete-batch")) {
        return if (method == .POST) deleteBatchDocuments(call, uid) else error.MethodNotAllowed;
    }
    if (rest.len == 1 and eql(u8, rest[0], "delete")) {
        return if (method == .POST) deleteByFilterDocuments(call, uid) else error.MethodNotAllowed;
    }
    if (rest.len == 1 and eql(u8, rest[0], "fetch")) {
        return if (method == .POST) fetchDocuments(call, uid) else error.MethodNotAllowed;
    }
    if (rest.len == 1) return switch (method) {
        .GET => getDocument(call, uid, rest[0]),
        .DELETE => deleteOneDocument(call, uid, rest[0]),
        else => error.MethodNotAllowed,
    };
    return error.NotFound;
}

fn inferFieldKind(val: Value, name: []const u8) ?FieldKind {
    if (eql(u8, name, "_geo")) return .geo;
    return switch (val) {
        .null => null,
        .bool => .bool,
        .integer => .int,
        .float => .float,
        .string, .number_string => .text,
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .object) if (inferFieldKind(item, "") == .geo) break :blk .geo;
            }
            // A column of numbers holds one for each document, so a list of them is kept as
            // text: see `numberOp`.
            break :blk .text;
        },
        .object => |obj| if (obj.get("lat") != null and obj.get("lng") != null) .geo else .text,
    };
}

fn mergeFieldKind(existing: FieldKind, incoming: FieldKind) FieldKind {
    if (existing == incoming) return existing;
    if ((existing == .int and incoming == .float) or (existing == .float and incoming == .int)) return .float;
    if (existing == .geo or incoming == .geo) return .geo;
    return .text;
}

fn inferPrimaryKey(docs: []const Value) ?[]const u8 {
    if (docs.len == 0 or docs[0] != .object) return null;
    const obj = docs[0].object;
    if (obj.contains("id")) return "id";
    var candidate: ?[]const u8 = null;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        if (k.len >= 2 and std.ascii.eqlIgnoreCase(k[k.len - 2 ..], "id")) {
            if (candidate != null) return null; // ambiguous
            candidate = k;
        }
    }
    return candidate;
}

fn docIdString(arena: Allocator, obj: std.json.ObjectMap, pk: []const u8) !?[]const u8 {
    const val = obj.get(pk) orelse return null;
    return switch (val) {
        .string => |s| if (s.len == 0) null else s,
        .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
        .number_string => |s| s,
        else => null,
    };
}

/// How many of the documents would be more than there are, and not in the place of one.
fn countNew(arena: Allocator, entry: *Entry, ids: []const []const u8) !u64 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var new: u64 = 0;
    for (ids) |id| {
        if ((try seen.getOrPut(arena, id)).found_existing) continue;
        if (try entry.collection.get(arena, id) == null) new += 1;
    }
    return new;
}

fn ensureIndexForWrite(call: *Call, uid: []const u8, primary_key: ?[]const u8, room_for: *u64) !*Entry {
    return ensureIndexForUse(call, uid, .write, primary_key, room_for);
}

fn ensureIndexForUse(call: *Call, uid: []const u8, use: server.Call.Use, primary_key: ?[]const u8, room_for: *u64) !*Entry {
    if (call.enter(uid, use, room_for)) |entry| return entry else |err| {
        if (err != error.NotFound) return err;
    }
    if (!server.validName(uid)) return refuse(call, error.InvalidName, "invalid_index_uid", "Index uid `{s}` is invalid.", .{uid});
    const node = call.node;
    const io = node.io;
    node.lock.lockUncancelable(io);
    defer node.lock.unlock(io);
    const access = try call.accessLocked(null);
    if (access.role == .search or (use == .admin and access.role != .admin) or !server.allows(access.collections, uid)) return error.Forbidden;
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    if (namespace.collections.get(uid)) |existing| {
        room_for.* = call.roomIn(namespace, existing);
        _ = existing.refs.fetchAdd(1, .acq_rel);
        return existing;
    }
    if (namespace.max_collections != 0 and namespace.collections.count() >= namespace.max_collections) return error.QuotaExceeded;
    const entry = try createIndexLocked(call.arena, node, namespace, uid, primary_key, nowSeconds(node));
    room_for.* = call.roomIn(namespace, entry);
    _ = entry.refs.fetchAdd(1, .acq_rel);
    return entry;
}

/// Fast zero-DOM JSON array/object scanner for `addOrUpdateDocuments` when `!partial_merge`.
/// Slices out each raw `{...}` JSON object verbatim from `body`, discovers field kinds in
/// O(1) via a hash map, and checks primary key presence without building `std.json.Value` DOMs
/// or re-serializing with `Stringify.valueAlloc`. Returns `null` on any edge case to fall back
/// to the full DOM path.
/// The kinds of what is inside the objects of documents, by path.
const NestedKinds = struct {
    arena: Allocator,
    kinds: std.StringArrayHashMapUnmanaged(FieldKind) = .empty,
    /// Where the reading is: `price.amount`.
    path: std.ArrayList(u8) = .empty,
    changed: bool = false,

    /// Documents with more names than this inside them use names as values.
    const most = 1000;

    fn init(arena: Allocator, known: []const DiscoveredField) !NestedKinds {
        var self = NestedKinds{ .arena = arena };
        for (known) |one| try self.kinds.put(arena, one.name, one.kind);
        return self;
    }

    fn found(self: *NestedKinds, kind: FieldKind) !void {
        if (self.kinds.getPtr(self.path.items)) |have| {
            const merged = mergeFieldKind(have.*, kind);
            if (merged == have.*) return;
            have.* = merged;
        } else {
            if (self.kinds.count() >= most) return;
            try self.kinds.put(self.arena, try self.arena.dupe(u8, self.path.items), kind);
        }
        self.changed = true;
    }

    /// Reads the members of an object that is at `name`.
    fn read(self: *NestedKinds, name: []const u8, object: std.json.ObjectMap, depth: usize) !void {
        if (depth > 32) return;
        const before = self.path.items.len;
        defer self.path.shrinkRetainingCapacity(before);
        if (before > 0) try self.path.append(self.arena, '.');
        try self.path.appendSlice(self.arena, name);
        var members = object.iterator();
        while (members.next()) |member| {
            if (member.value_ptr.* == .object) {
                try self.read(member.key_ptr.*, member.value_ptr.object, depth + 1);
                continue;
            }
            const kind = inferFieldKind(member.value_ptr.*, "") orelse continue;
            const here = self.path.items.len;
            defer self.path.shrinkRetainingCapacity(here);
            try self.path.append(self.arena, '.');
            try self.path.appendSlice(self.arena, member.key_ptr.*);
            try self.found(kind);
        }
    }

    fn list(self: *const NestedKinds) ![]const DiscoveredField {
        const all = try self.arena.alloc(DiscoveredField, self.kinds.count());
        for (all, self.kinds.keys(), self.kinds.values()) |*slot, name, kind| slot.* = .{ .name = name, .kind = kind };
        return all;
    }
};

const FastMeiliScan = struct {
    s: []const u8,
    pos: usize = 0,
    /// Told of what is inside objects, when its `path` is where the reading is.
    nested: ?*NestedKinds = null,

    inline fn ws(self: *FastMeiliScan) void {
        while (self.pos < self.s.len) : (self.pos += 1) {
            switch (self.s[self.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    inline fn take(self: *FastMeiliScan, c: u8) bool {
        if (self.pos >= self.s.len or self.s[self.pos] != c) return false;
        self.pos += 1;
        return true;
    }

    fn plainString(self: *FastMeiliScan) ?[]const u8 {
        if (!self.take('"')) return null;
        const start = self.pos;
        const s = self.s;
        var pos = self.pos;
        const v_q: @Vector(16, u8) = @splat('"');
        const v_b: @Vector(16, u8) = @splat('\\');
        const v_c: @Vector(16, u8) = @splat(0x20);
        while (pos + 16 <= s.len) {
            const chunk: @Vector(16, u8) = s[pos..][0..16].*;
            const mask: u16 = @bitCast((chunk == v_q) | (chunk == v_b) | (chunk < v_c));
            if (mask != 0) {
                pos += @ctz(mask);
                if (s[pos] == '"') {
                    self.pos = pos + 1;
                    return s[start..pos];
                }
                return null;
            }
            pos += 16;
        }
        while (pos < s.len) : (pos += 1) {
            const c = s[pos];
            if (c == '"') {
                self.pos = pos + 1;
                return s[start..pos];
            }
            if (c == '\\' or c < 0x20) return null;
        }
        return null;
    }

    fn skipString(self: *FastMeiliScan) bool {
        if (!self.take('"')) return false;
        const s = self.s;
        const v_q: @Vector(16, u8) = @splat('"');
        const v_b: @Vector(16, u8) = @splat('\\');
        const v_c: @Vector(16, u8) = @splat(0x20);
        while (self.pos < s.len) {
            while (self.pos + 16 <= s.len) {
                const chunk: @Vector(16, u8) = s[self.pos..][0..16].*;
                const mask: u16 = @bitCast((chunk == v_q) | (chunk == v_b) | (chunk < v_c));
                if (mask != 0) {
                    self.pos += @ctz(mask);
                    break;
                }
                self.pos += 16;
            }
            if (self.pos >= s.len) return false;
            const c = s[self.pos];
            if (c == '"') {
                self.pos += 1;
                return true;
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= s.len) return false;
                const esc = s[self.pos];
                switch (esc) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => self.pos += 1,
                    'u' => {
                        if (self.pos + 5 > s.len) return false;
                        for (s[self.pos + 1 .. self.pos + 5]) |h| {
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

    fn skipNumber(self: *FastMeiliScan) ?enum { int, float } {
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
        if (!is_float and self.pos - start >= 19) {
            _ = std.fmt.parseInt(i64, self.s[start..self.pos], 10) catch return null;
        }
        return if (is_float) .float else .int;
    }

    fn skipLiteral(self: *FastMeiliScan, lit: []const u8) bool {
        if (self.pos + lit.len > self.s.len) return false;
        if (!std.mem.eql(u8, self.s[self.pos..][0..lit.len], lit)) return false;
        self.pos += lit.len;
        return true;
    }

    /// Skips a JSON value and returns its inferred `FieldKind` (or `null` for JSON null),
    /// or `error.Fallback` if invalid/too deep.
    fn startsObject(self: *FastMeiliScan) bool {
        self.ws();
        return self.pos < self.s.len and self.s[self.pos] == '{';
    }

    fn scanValueKind(self: *FastMeiliScan, name: []const u8, depth: u8) error{Fallback}!?FieldKind {
        if (depth > 32) return error.Fallback;
        self.ws();
        if (self.pos >= self.s.len) return error.Fallback;
        const c = self.s[self.pos];
        switch (c) {
            '"' => {
                if (!self.skipString()) return error.Fallback;
                return if (eql(u8, name, "_geo")) .geo else .text;
            },
            't' => {
                if (!self.skipLiteral("true")) return error.Fallback;
                return if (eql(u8, name, "_geo")) .geo else .bool;
            },
            'f' => {
                if (!self.skipLiteral("false")) return error.Fallback;
                return if (eql(u8, name, "_geo")) .geo else .bool;
            },
            'n' => {
                if (!self.skipLiteral("null")) return error.Fallback;
                return if (eql(u8, name, "_geo")) .geo else null;
            },
            '-', '0'...'9' => {
                const nk = self.skipNumber() orelse return error.Fallback;
                return if (eql(u8, name, "_geo")) .geo else if (nk == .int) .int else .float;
            },
            '[' => {
                self.pos += 1;
                self.ws();
                if (self.take(']')) return if (eql(u8, name, "_geo")) .geo else .text;
                var first_kind: ?FieldKind = null;
                while (true) {
                    // What is inside a list is read as one with the others: it has no path.
                    const nested = self.nested;
                    self.nested = null;
                    defer self.nested = nested;
                    const elem_kind = try self.scanValueKind("", depth + 1);
                    if (first_kind == null and elem_kind != null and elem_kind.? != .bool) {
                        first_kind = elem_kind;
                    }
                    self.ws();
                    if (self.take(']')) break;
                    if (!self.take(',')) return error.Fallback;
                }
                if (eql(u8, name, "_geo")) return .geo;
                return if (first_kind == .geo) .geo else .text;
            },
            '{' => {
                self.pos += 1;
                self.ws();
                if (self.take('}')) return if (eql(u8, name, "_geo")) .geo else .text;
                var has_lat = false;
                var has_lng = false;
                while (true) {
                    self.ws();
                    const k = self.plainString() orelse {
                        // Fall back on escaped key inside nested object.
                        return error.Fallback;
                    };
                    if (eql(u8, k, "lat")) has_lat = true else if (eql(u8, k, "lng")) has_lng = true;
                    self.ws();
                    if (!self.take(':')) return error.Fallback;
                    if (self.nested) |nested| {
                        const before = nested.path.items.len;
                        defer nested.path.shrinkRetainingCapacity(before);
                        nested.path.append(nested.arena, '.') catch return error.Fallback;
                        nested.path.appendSlice(nested.arena, k) catch return error.Fallback;
                        const object = self.startsObject();
                        const kind = try self.scanValueKind("", depth + 1);
                        if (kind) |known| if (!object) nested.found(known) catch return error.Fallback;
                    } else _ = try self.scanValueKind("", depth + 1);
                    self.ws();
                    if (self.take('}')) break;
                    if (!self.take(',')) return error.Fallback;
                }
                if (eql(u8, name, "_geo") or (has_lat and has_lng)) return .geo;
                return .text;
            },
            else => return error.Fallback,
        }
    }
};

fn addDocumentsFast(call: *Call, uid: []const u8, pk_param: ?[]const u8, started_ns: u64, now_s: i64) !bool {
    const a = call.arena;
    var p = FastMeiliScan{ .s = call.req.body };
    p.ws();
    if (p.pos >= p.s.len) return false;
    const is_array = p.s[p.pos] == '[';
    if (!is_array and p.s[p.pos] != '{') return false;

    var room: u64 = 0;
    var entry = try ensureIndexForWrite(call, uid, pk_param, &room);
    defer entry.release();
    try call.lockWriter(entry);
    var writer_locked = true;
    defer if (writer_locked) entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var dec = try declaredOf(a, entry);
    var changed_meta = false;

    // Build O(1) lookup table of discovered fields.
    var disc: std.ArrayList(DiscoveredField) = .empty;
    try disc.appendSlice(a, dec.discovered);
    var disc_idx: std.StringHashMapUnmanaged(usize) = .empty;
    try disc_idx.ensureTotalCapacity(a, @intCast(disc.items.len + 16));
    for (disc.items, 0..) |d, i| disc_idx.putAssumeCapacity(d.name, i);
    var nested = try NestedKinds.init(a, dec.nested);
    p.nested = &nested;

    const pk: []const u8 = dec.primary_key orelse pk_param orelse return false;
    if (dec.primary_key == null and pk_param != null) {
        dec.primary_key = pk_param;
        changed_meta = true;
    }

    // Pass 1: slice every raw JSON object, validate structure, verify PK, and discover fields.
    const RawDoc = struct { json: []const u8, id: ?[]const u8 };
    var raw_docs: std.ArrayList(RawDoc) = .empty;
    if (is_array) {
        p.pos += 1;
        p.ws();
        if (p.take(']')) {
            p.ws();
            if (p.pos != p.s.len) return false;
        } else {
            while (true) {
                p.ws();
                const obj_start = p.pos;
                if (!p.take('{')) return false;
                p.ws();
                var has_pk = false;
                var pk_slice: ?[]const u8 = null;
                if (!p.take('}')) {
                    var field_idx: usize = 0;
                    while (true) {
                        p.ws();
                        const fname = p.plainString() orelse return false;
                        p.ws();
                        if (!p.take(':')) return false;
                        p.ws();
                        const val_start = p.pos;
                        nested.path.clearRetainingCapacity();
                        try nested.path.appendSlice(a, fname);
                        const fkind = p.scanValueKind(fname, 0) catch return false;
                        if (eql(u8, fname, pk)) {
                            // Must be non-empty string or integer.
                            const vc = p.s[val_start];
                            if (vc == '"') {
                                if (p.pos - val_start <= 2) return false; // empty string id
                                has_pk = true;
                                const inner = p.s[val_start + 1 .. p.pos - 1];
                                if (!search.document.addressable(inner)) return false;
                                if (std.mem.indexOfScalar(u8, inner, '\\') == null) pk_slice = inner;
                            } else if (vc == '-' or (vc >= '0' and vc <= '9')) {
                                if (fkind != .int) return false;
                                has_pk = true;
                                pk_slice = p.s[val_start..p.pos];
                            } else return false;
                        }
                        if (fkind) |fk| {
                            // Fast field-order hit: bulk JSON docs emit fields in consistent order,
                            // skipping Wyhash map lookups on ~99% of fields.
                            const hit_idx: ?usize = if (field_idx < disc.items.len and eql(u8, disc.items[field_idx].name, fname))
                                field_idx
                            else
                                disc_idx.get(fname);
                            field_idx += 1;
                            if (hit_idx) |idx| {
                                const merged = mergeFieldKind(disc.items[idx].kind, fk);
                                if (merged != disc.items[idx].kind) {
                                    disc.items[idx].kind = merged;
                                    changed_meta = true;
                                }
                            } else {
                                try disc_idx.put(a, fname, disc.items.len);
                                try disc.append(a, .{ .name = fname, .kind = fk });
                                changed_meta = true;
                            }
                        }
                        p.ws();
                        if (p.take('}')) break;
                        if (!p.take(',')) return false;
                    }
                }
                if (!has_pk) return false;
                try raw_docs.append(a, .{ .json = p.s[obj_start..p.pos], .id = pk_slice });
                p.ws();
                if (p.take(']')) break;
                if (!p.take(',')) return false;
            }
            p.ws();
            if (p.pos != p.s.len) return false;
        }
    } else {
        // Single object: fall back to DOM path (trivial cost for 1 doc).
        return false;
    }

    if (raw_docs.items.len > room) {
        const ids = try a.alloc([]const u8, raw_docs.items.len);
        for (ids, raw_docs.items) |*slot, one| slot.* = one.id orelse try search.document.idOf(a, .{ .id = pk, .fields = &.{} }, one.json) orelse "";
        if (try countNew(a, entry, ids) > room) return error.QuotaExceeded;
    }

    dec.discovered = disc.items;
    if (nested.changed) {
        dec.nested = try nested.list();
        changed_meta = true;
    }
    dec.updated_at = now_s;
    if (changed_meta) {
        const next_entry = try applyDeclared(call, entry, dec);
        if (next_entry != entry) {
            entry.writer.unlock(call.node.io);
            writer_locked = false;
            entry.release();
            entry = next_entry;
            try call.lockWriter(entry);
            writer_locked = true;
        }
    }

    var indexed: u64 = 0;
    {
        var batch = entry.collection.beginBatch();
        defer batch.end();
        for (raw_docs.items) |raw_doc| {
            if (raw_doc.id) |id| {
                try batch.putValidated(id, raw_doc.json);
            } else {
                try batch.put(raw_doc.json);
            }
            indexed += 1;
        }
        batch.end();
    }
    if (indexed > 0) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, indexed, 0);
    }

    const details = try std.fmt.allocPrint(a, "{{\"receivedDocuments\":{d},\"indexedDocuments\":{d}}}", .{ raw_docs.items.len, indexed });
    const task_uid = try recordNsTask(call, uid, "documentAdditionOrUpdate", details, now_s, started_ns, null);
    try writeEnqueuedTask(call, task_uid, uid, "documentAdditionOrUpdate", now_s);
    return true;
}

fn addOrUpdateDocuments(call: *Call, uid: []const u8, partial_merge: bool) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const pk_param = param(call, "primaryKey");

    if (!partial_merge) {
        if (try addDocumentsFast(call, uid, pk_param, started_ns, now_s)) return;
    }

    // One deeper than a document: they come in a list.
    if (search.document.nestedDeeper(call.req.body, search.document.max_depth + 1)) return refuse(call, error.InvalidBody, "malformed_payload", "A document is nested too deep.", .{});
    var docs_slice: []const Value = &.{};
    var single_buf: [1]Value = undefined;
    var ndjson_docs: std.ArrayList(Value) = .empty;
    const ct = call.req.header("Content-Type") orelse "";
    const is_ndjson = std.mem.indexOf(u8, ct, "ndjson") != null;
    const trimmed_body = std.mem.trim(u8, call.req.body, " \t\r\n");
    if (is_ndjson or (trimmed_body.len > 0 and trimmed_body[0] == '{' and std.mem.indexOfScalar(u8, trimmed_body, '\n') != null and
        (std.json.parseFromSliceLeaky(Value, call.arena, trimmed_body, .{}) catch null) == null))
    {
        var lines = std.mem.splitScalar(u8, call.req.body, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const item = std.json.parseFromSliceLeaky(Value, call.arena, line, .{}) catch {
                return refuse(call, error.InvalidBody, "malformed_payload", "Document NDJSON line must be a valid JSON object.", .{});
            };
            if (item != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Each NDJSON line must be a JSON object.", .{});
            try ndjson_docs.append(call.arena, item);
        }
        docs_slice = ndjson_docs.items;
    } else {
        const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
            return refuse(call, error.InvalidBody, "malformed_payload", "Document payload must be valid JSON.", .{});
        };
        switch (parsed) {
            .array => |arr| docs_slice = arr.items,
            .object => {
                single_buf[0] = parsed;
                docs_slice = &single_buf;
            },
            else => return refuse(call, error.InvalidBody, "malformed_payload", "Expected a JSON document object or array of objects.", .{}),
        }
    }

    var room: u64 = 0;
    var entry = try ensureIndexForWrite(call, uid, pk_param, &room);
    defer entry.release();
    try call.lockWriter(entry);
    var writer_locked = true;
    defer if (writer_locked) entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var dec = try declaredOf(call.arena, entry);
    var changed_meta = false;

    // Resolve primary key.
    if (dec.primary_key == null) {
        if (pk_param) |pk| {
            dec.primary_key = pk;
            changed_meta = true;
        } else if (inferPrimaryKey(docs_slice)) |pk| {
            dec.primary_key = pk;
            changed_meta = true;
        } else if (docs_slice.len > 0) {
            const details = try std.fmt.allocPrint(call.arena, "{{\"receivedDocuments\":{d},\"indexedDocuments\":0}}", .{docs_slice.len});
            const task_uid = try recordNsTask(call, uid, "documentAdditionOrUpdate", details, now_s, started_ns, .{
                .code = "index_primary_key_no_candidate_found",
                .message = "The primary key inference failed as the engine did not find any field ending with `id`.",
                .err_type = "invalid_request",
            });
            return writeEnqueuedTask(call, task_uid, uid, "documentAdditionOrUpdate", now_s);
        }
    }
    const pk = try call.arena.dupe(u8, dec.primary_key orelse "id");

    // Discover fields and types across incoming documents.
    var disc: std.ArrayList(DiscoveredField) = .empty;
    try disc.appendSlice(call.arena, dec.discovered);
    var nested = try NestedKinds.init(call.arena, dec.nested);
    for (docs_slice) |doc| {
        if (doc != .object) continue;
        var it = doc.object.iterator();
        while (it.next()) |kv| {
            const fname = kv.key_ptr.*;
            if (kv.value_ptr.* == .object) try nested.read(fname, kv.value_ptr.object, 0);
            const fkind = inferFieldKind(kv.value_ptr.*, fname) orelse continue;
            var found_idx: ?usize = null;
            for (disc.items, 0..) |existing, i| {
                if (eql(u8, existing.name, fname)) {
                    found_idx = i;
                    break;
                }
            }
            if (found_idx) |idx| {
                const merged = mergeFieldKind(disc.items[idx].kind, fkind);
                if (merged != disc.items[idx].kind) {
                    disc.items[idx].kind = merged;
                    changed_meta = true;
                }
            } else {
                try disc.append(call.arena, .{ .name = fname, .kind = fkind });
                changed_meta = true;
            }
        }
    }
    dec.discovered = disc.items;
    if (nested.changed) {
        dec.nested = try nested.list();
        changed_meta = true;
    }
    dec.updated_at = now_s;

    if (changed_meta) {
        const next_entry = try applyDeclared(call, entry, dec);
        if (next_entry != entry) {
            entry.writer.unlock(call.node.io);
            writer_locked = false;
            entry.release();
            entry = next_entry;
            try call.lockWriter(entry);
            writer_locked = true;
        }
    }

    // Pre-validate every document in the batch before mutating the collection (atomic batch semantics).
    var valid_ids: std.ArrayList([]const u8) = .empty;
    try valid_ids.ensureTotalCapacity(call.arena, docs_slice.len);
    var doc_count: u64 = 0;
    for (docs_slice) |doc| {
        if (doc != .object) continue;
        const id = (try docIdString(call.arena, doc.object, pk)) orelse {
            const details = try std.fmt.allocPrint(call.arena, "{{\"receivedDocuments\":{d},\"indexedDocuments\":0}}", .{docs_slice.len});
            const task_uid = try recordNsTask(call, uid, "documentAdditionOrUpdate", details, now_s, started_ns, .{
                .code = "missing_document_id",
                .message = "Document does not have a valid primary key.",
                .err_type = "invalid_request",
            });
            return writeEnqueuedTask(call, task_uid, uid, "documentAdditionOrUpdate", now_s);
        };
        if (!search.document.addressable(id)) {
            const details = try std.fmt.allocPrint(call.arena, "{{\"receivedDocuments\":{d},\"indexedDocuments\":0}}", .{docs_slice.len});
            const task_uid = try recordNsTask(call, uid, "documentAdditionOrUpdate", details, now_s, started_ns, .{
                .code = "invalid_document_id",
                .message = "Document identifier cannot be `.` or `..`: no address can name such a document.",
                .err_type = "invalid_request",
            });
            return writeEnqueuedTask(call, task_uid, uid, "documentAdditionOrUpdate", now_s);
        }
        valid_ids.appendAssumeCapacity(id);
        doc_count += 1;
    }

    if (doc_count > room and try countNew(call.arena, entry, valid_ids.items) > room) return error.QuotaExceeded;

    // What each document comes to is made before the collection is held for writing: reading
    // one waits for that. The same id twice in a request is laid over what the first made.
    var finals: std.ArrayList([]const u8) = .empty;
    try finals.ensureTotalCapacity(call.arena, valid_ids.items.len);
    var laid: std.StringHashMapUnmanaged(Value) = .empty;
    for (docs_slice) |doc| {
        if (doc != .object) continue;
        const id = valid_ids.items[finals.items.len];
        var final = doc;
        if (partial_merge) {
            const before: ?Value = laid.get(id) orelse if (try entry.collection.get(call.arena, id)) |bytes|
                std.json.parseFromSliceLeaky(Value, call.arena, bytes, .{}) catch null
            else
                null;
            if (before) |have| if (have == .object) {
                var merged = have.object;
                var it = doc.object.iterator();
                while (it.next()) |kv| try merged.put(call.arena, kv.key_ptr.*, kv.value_ptr.*);
                final = .{ .object = merged };
            };
            try laid.put(call.arena, id, final);
        }
        finals.appendAssumeCapacity(try std.json.Stringify.valueAlloc(call.arena, final, .{}));
    }

    var indexed: u64 = 0;
    var batch = entry.collection.beginBatch();
    defer batch.end();
    for (finals.items) |json| {
        try batch.put(json);
        indexed += 1;
    }
    batch.end();
    if (indexed > 0) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, indexed, 0);
    }

    const details = try std.fmt.allocPrint(call.arena, "{{\"receivedDocuments\":{d},\"indexedDocuments\":{d}}}", .{ docs_slice.len, indexed });
    const task_uid = try recordNsTask(call, uid, "documentAdditionOrUpdate", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "documentAdditionOrUpdate", now_s);
}

fn projectDocument(arena: Allocator, raw: []const u8, fields: []const []const u8) ![]const u8 {
    if (fields.len == 0 or isStar(fields)) return raw;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch return raw;
    if (parsed != .object) return raw;
    return std.json.Stringify.valueAlloc(arena, Value{ .object = try search.document.shaped(arena, parsed.object, "", fields, &.{}) }, .{});
}

fn getDocument(call: *Call, uid: []const u8, id: []const u8) !void {
    const entry = call.enter(uid, .document, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const raw = (try entry.collection.get(call.arena, id)) orelse {
        return refuse(call, error.NotFound, "document_not_found", "Document `{s}` not found.", .{id});
    };
    if (param(call, "fields")) |csv| {
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, csv, ',');
        while (it.next()) |f| try list.append(call.arena, std.mem.trim(u8, f, " "));
        return server.text(call.res, try projectDocument(call.arena, raw, list.items));
    }
    return server.text(call.res, raw);
}

fn listDocuments(call: *Call, uid: []const u8) !void {
    const entry = call.enter(uid, .documents, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const offset = paramUsize(call, "offset", 0);
    const limit = paramUsize(call, "limit", 20);
    var fields_list: std.ArrayList([]const u8) = .empty;
    if (param(call, "fields")) |csv| {
        var it = std.mem.tokenizeScalar(u8, csv, ',');
        while (it.next()) |f| try fields_list.append(call.arena, std.mem.trim(u8, f, " "));
    }
    return emitDocumentList(call, entry, offset, limit, fields_list.items, null);
}

fn fetchDocuments(call: *Call, uid: []const u8) !void {
    const entry = call.enter(uid, .documents, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const parsed = if (call.req.body.len == 0) Value{ .object = .empty } else std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
    const offset: usize = if (parsed.object.get("offset")) |v| (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0) else 0;
    const limit: usize = if (parsed.object.get("limit")) |v| (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 20) else 20;
    var fields_list: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("fields")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |item| if (item == .string) try fields_list.append(call.arena, item.string);
        }
    }
    return emitDocumentList(call, entry, offset, limit, fields_list.items, parsed.object.get("filter"));
}

fn emitDocumentList(call: *Call, entry: *Entry, offset: usize, limit: usize, fields: []const []const u8, filter_val: ?Value) !void {
    if (filter_val) |fv| {
        if (fv != .null) {
            const dec = try declaredOf(call.arena, entry);
            const expr = try translateFilterValue(call, fv, dec);
            const res = try entry.collection.find(call.arena, "", .{
                .filter = expr,
                .offset = offset,
                .limit = limit,
                .count = true,
            });
            try server.text(call.res, "{\"results\":[");
            for (res.hits, 0..) |hit, i| {
                if (i > 0) try server.text(call.res, ",");
                try server.text(call.res, try projectDocument(call.arena, hit.document, fields));
            }
            return server.print(call.res, "],\"offset\":{d},\"limit\":{d},\"total\":{d}}}", .{ offset, limit, res.found });
        }
    }
    const total = entry.collection.stats().documents;
    try server.text(call.res, "{\"results\":[");
    var cursor: ?search.collection.Cursor = null;
    var seen: usize = 0;
    var emitted: usize = 0;
    while (emitted < limit) {
        const page = try entry.collection.page(call.arena, cursor, 1024, 4 << 20);
        for (page.documents) |doc| {
            if (seen >= offset and emitted < limit) {
                if (emitted > 0) try server.text(call.res, ",");
                try server.text(call.res, try projectDocument(call.arena, doc, fields));
                emitted += 1;
            }
            seen += 1;
        }
        cursor = page.next orelse break;
    }
    try server.print(call.res, "],\"offset\":{d},\"limit\":{d},\"total\":{d}}}", .{ offset, limit, total });
}

fn deleteOneDocument(call: *Call, uid: []const u8, id: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const entry = call.enter(uid, .write, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    const existed = try entry.collection.delete(id);
    if (existed) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, 0, 1);
    }
    const deleted: u64 = if (existed) 1 else 0;
    const details = try std.fmt.allocPrint(call.arena, "{{\"providedIds\":1,\"deletedDocuments\":{d}}}", .{deleted});
    const task_uid = try recordNsTask(call, uid, "documentDeletion", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "documentDeletion", now_s);
}

fn deleteBatchDocuments(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Expected a JSON array of document ids.", .{});
    };
    if (parsed != .array) return refuse(call, error.InvalidBody, "malformed_payload", "Expected a JSON array of document ids.", .{});

    const entry = call.enter(uid, .write, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var deleted: u64 = 0;
    for (parsed.array.items) |item| {
        const id: []const u8 = switch (item) {
            .string => |s| s,
            .integer => |n| try std.fmt.allocPrint(call.arena, "{d}", .{n}),
            else => continue,
        };
        if (try entry.collection.delete(id)) {
            deleted += 1;
        }
    }
    if (deleted > 0) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, 0, deleted);
    }
    const details = try std.fmt.allocPrint(call.arena, "{{\"providedIds\":{d},\"deletedDocuments\":{d}}}", .{ parsed.array.items.len, deleted });
    const task_uid = try recordNsTask(call, uid, "documentDeletion", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "documentDeletion", now_s);
}

fn deleteByFilterDocuments(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object with `filter`.", .{});
    const filter_val = parsed.object.get("filter") orelse return refuse(call, error.InvalidBody, "missing_document_filter", "Parameter `filter` is required.", .{});
    // An empty filter passes every document, which is what a search wants of it. Here it is
    // far likelier a filter that was built wrong than a wish to delete them all.
    if (isEmptyFilter(filter_val)) return refuse(call, error.InvalidBody, "invalid_document_filter", "Parameter `filter` is empty. To delete every document, use `DELETE /indexes/{s}/documents`.", .{uid});

    const entry = call.enter(uid, .write, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    const dec = try declaredOf(call.arena, entry);
    const expr = try translateFilterValue(call, filter_val, dec);
    const res = try entry.collection.search(call.arena, "", .{
        .filter = expr,
        .limit = std.math.maxInt(usize) / 2,
    });
    const pk = dec.primary_key orelse entry.collection.schema.id;
    var deleted: u64 = 0;
    for (res.hits) |hit| {
        if (try search.document.idOf(call.arena, .{ .id = pk, .fields = &.{} }, hit.document)) |id| {
            if (try entry.collection.delete(id)) deleted += 1;
        }
    }
    if (deleted > 0) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, 0, deleted);
    }
    const details = try std.fmt.allocPrint(call.arena, "{{\"deletedDocuments\":{d}}}", .{deleted});
    const task_uid = try recordNsTask(call, uid, "documentDeletion", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "documentDeletion", now_s);
}

fn deleteAllDocuments(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const entry = call.enter(uid, .write, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    const dec = try declaredOf(call.arena, entry);
    const pk = dec.primary_key orelse entry.collection.schema.id;
    var ids: std.ArrayList([]const u8) = .empty;
    var cursor: ?search.collection.Cursor = null;
    while (true) {
        const page = try entry.collection.page(call.arena, cursor, 10_000, 8 << 20);
        for (page.documents) |doc| {
            if (try search.document.idOf(call.arena, .{ .id = pk, .fields = &.{} }, doc)) |id| {
                try ids.append(call.arena, id);
            }
        }
        cursor = page.next orelse break;
    }
    for (ids.items) |id| _ = try entry.collection.delete(id);
    if (ids.items.len > 0) {
        try entry.collection.commit();
        try entry.collection.refresh();
        server.add(&entry.generation, 1);
        call.counted(entry.namespace, 0, ids.items.len);
    }
    const details = try std.fmt.allocPrint(call.arena, "{{\"deletedDocuments\":{d}}}", .{ids.items.len});
    const task_uid = try recordNsTask(call, uid, "documentDeletion", details, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "documentDeletion", now_s);
}

// ---- Settings ----

fn settingsRoute(call: *Call, uid: []const u8, rest: []const []const u8) !void {
    const method = call.req.method;
    if (rest.len == 0) return switch (method) {
        .GET => getSettings(call, uid),
        .PATCH => updateSettings(call, uid),
        .DELETE => resetSettings(call, uid),
        else => error.MethodNotAllowed,
    };
    if (rest.len != 1) return error.NotFound;
    const sub = rest[0];
    return switch (method) {
        .GET => getSubSetting(call, uid, sub),
        .PUT, .POST, .PATCH => updateSubSetting(call, uid, sub),
        .DELETE => resetSubSetting(call, uid, sub),
        else => error.MethodNotAllowed,
    };
}

fn writeStringArray(res: *http.Response, items: []const []const u8) !void {
    try server.text(res, "[");
    for (items, 0..) |item, i| {
        if (i > 0) try server.text(res, ",");
        try server.string(res, item);
    }
    try server.text(res, "]");
}

fn writeSynonyms(res: *http.Response, syns: []const SynonymEntry) !void {
    try server.text(res, "{");
    for (syns, 0..) |entry, i| {
        if (i > 0) try server.text(res, ",");
        try server.string(res, entry.word);
        try server.text(res, ":");
        try writeStringArray(res, entry.words);
    }
    try server.text(res, "}");
}

fn writeTypoTolerance(res: *http.Response, tt: TypoTolerance) !void {
    try server.print(res, "{{\"enabled\":{},\"minWordSizeForTypos\":{{\"oneTypo\":{d},\"twoTypos\":{d}}},\"disableOnWords\":", .{
        tt.enabled, tt.minWordSizeForTypos.oneTypo, tt.minWordSizeForTypos.twoTypos,
    });
    try writeStringArray(res, tt.disableOnWords);
    try server.text(res, ",\"disableOnAttributes\":");
    try writeStringArray(res, tt.disableOnAttributes);
    try server.text(res, "}");
}

fn getSettings(call: *Call, uid: []const u8) !void {
    const entry = call.enter(uid, .read, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const d = try declaredOf(call.arena, entry);
    try server.text(call.res, "{\"displayedAttributes\":");
    try writeStringArray(call.res, d.displayed_attributes);
    try server.text(call.res, ",\"searchableAttributes\":");
    try writeStringArray(call.res, d.searchable_attributes);
    try server.text(call.res, ",\"filterableAttributes\":");
    try writeStringArray(call.res, d.filterable_attributes);
    try server.text(call.res, ",\"sortableAttributes\":");
    try writeStringArray(call.res, d.sortable_attributes);
    try server.text(call.res, ",\"rankingRules\":");
    try writeStringArray(call.res, d.ranking_rules);
    try server.text(call.res, ",\"stopWords\":");
    try writeStringArray(call.res, d.stop_words);
    try server.text(call.res, ",\"synonyms\":");
    try writeSynonyms(call.res, d.synonyms);
    try server.text(call.res, ",\"distinctAttribute\":");
    if (d.distinct_attribute) |da| try server.string(call.res, da) else try server.text(call.res, "null");
    try server.text(call.res, ",\"typoTolerance\":");
    try writeTypoTolerance(call.res, d.typo_tolerance);
    try server.print(call.res, ",\"faceting\":{{\"maxValuesPerFacet\":{d}}},\"pagination\":{{\"maxTotalHits\":{d}}},\"dictionary\":", .{
        d.faceting.maxValuesPerFacet, d.pagination.maxTotalHits,
    });
    try writeStringArray(call.res, d.dictionary);
    try server.text(call.res, ",\"separatorTokens\":");
    try writeStringArray(call.res, d.separator_tokens);
    try server.text(call.res, ",\"nonSeparatorTokens\":");
    try writeStringArray(call.res, d.non_separator_tokens);
    try server.text(call.res, ",\"localizedAttributes\":");
    try writeLocalizedAttributes(call.res, d.localized_attributes);
    try server.text(call.res, ",\"embedders\":");
    try writeEmbedders(call.res, d.embedders);
    try server.text(call.res, ",\"searchCutoffMs\":");
    if (d.search_cutoff_ms > 0) try server.print(call.res, "{d}", .{d.search_cutoff_ms}) else try server.text(call.res, "null");
    try server.text(call.res, "}");
}

fn writeEmbedders(res: *http.Response, items: []const Embedder) !void {
    try server.text(res, "{");
    for (items, 0..) |emb, i| {
        if (i > 0) try server.text(res, ",");
        try server.string(res, emb.name);
        try server.print(res, ":{{\"source\":\"userProvided\",\"dimensions\":{d},\"metric\":", .{emb.dimensions});
        try server.string(res, emb.metric);
        try server.text(res, "}");
    }
    try server.text(res, "}");
}

/// The embedders there are, with those given in the place of any of the same name. One given
/// as null goes, and so does every one when null is all that is given.
fn parseEmbedders(call: *Call, have: []const Embedder, val: Value) ![]const Embedder {
    const arena = call.arena;
    if (val == .null) return &.{};
    if (val != .object) return error.InvalidBody;
    var out: std.ArrayList(Embedder) = .empty;
    for (have) |one| if (!val.object.contains(one.name)) try out.append(arena, one);
    var it = val.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* == .null) continue;
        if (kv.value_ptr.* != .object) return error.InvalidBody;
        if (kv.value_ptr.object.get("source")) |source| {
            // Nothing here makes vectors, and to take the setting would be to say so.
            if (source != .string or !eql(u8, source.string, "userProvided")) return refuse(call, error.InvalidBody, "invalid_settings_embedders", "Embedder `{s}`: only the source `userProvided` is supported.", .{kv.key_ptr.*});
        }
        const dims_v = kv.value_ptr.object.get("dimensions") orelse return error.InvalidBody;
        if (dims_v != .integer or dims_v.integer <= 0 or dims_v.integer > 65535) return error.InvalidBody;
        const metric: []const u8 = if (kv.value_ptr.object.get("metric")) |mv| (if (mv == .string) mv.string else "cosine") else "cosine";
        try out.append(arena, .{ .name = kv.key_ptr.*, .dimensions = @intCast(dims_v.integer), .metric = metric });
    }
    return out.items;
}

fn writeLocalizedAttributes(res: *http.Response, items: []const LocalizedAttribute) !void {
    if (items.len == 0) {
        try server.text(res, "null");
        return;
    }
    try server.text(res, "[");
    for (items, 0..) |item, idx| {
        if (idx > 0) try server.text(res, ",");
        try server.text(res, "{\"locales\":");
        try writeStringArray(res, item.locales);
        try server.text(res, ",\"attributePatterns\":");
        try writeStringArray(res, item.attributePatterns);
        try server.text(res, "}");
    }
    try server.text(res, "]");
}

fn parseLocalizedAttributes(arena: Allocator, val: Value) ![]const LocalizedAttribute {
    if (val == .null) return &.{};
    if (val != .array) return error.InvalidBody;
    var out: std.ArrayList(LocalizedAttribute) = .empty;
    for (val.array.items) |item| {
        if (item != .object) return error.InvalidBody;
        const locales = if (item.object.get("locales")) |lv| try parseStringList(arena, lv, &.{}) else &.{};
        const patterns = if (item.object.get("attributePatterns")) |pv| try parseStringList(arena, pv, &star_list) else &star_list;
        try out.append(arena, .{ .locales = locales, .attributePatterns = patterns });
    }
    return out.items;
}

fn parseStringList(arena: Allocator, val: Value, default_val: []const []const u8) ![]const []const u8 {
    if (val == .null) return default_val;
    if (val != .array) return error.InvalidBody;
    var out: std.ArrayList([]const u8) = .empty;
    for (val.array.items) |item| {
        if (item == .string) {
            try out.append(arena, item.string);
        } else if (item == .object) {
            // Meilisearch 1.13+ granular filterable attribute rules `{ attributePatterns: [...] }`
            if (item.object.get("attributePatterns")) |pats| {
                if (pats == .array) {
                    for (pats.array.items) |p| if (p == .string) try out.append(arena, p.string);
                }
            }
        }
    }
    return out.items;
}

fn parseRankingRules(call: *Call, value: Value) ![]const []const u8 {
    const rules = try parseStringList(call.arena, value, &default_ranking_rules);
    for (rules) |rule| {
        for (default_ranking_rules ++ [_][]const u8{ "attributeRank", "wordPosition" }) |known| {
            if (eql(u8, rule, known)) break;
        } else {
            const colon = std.mem.lastIndexOfScalar(u8, rule, ':') orelse 0;
            if (colon > 0 and (eql(u8, rule[colon..], ":asc") or eql(u8, rule[colon..], ":desc"))) continue;
            return refuse(call, error.InvalidBody, "invalid_settings_ranking_rules", "`{s}` ranking rule is invalid. Valid ranking rules are words, typo, sort, proximity, attribute, exactness and custom ranking rules.", .{rule});
        }
    }
    return rules;
}

fn parseSynonymsMap(arena: Allocator, val: Value) ![]const SynonymEntry {
    if (val == .null) return &.{};
    if (val != .object) return error.InvalidBody;
    var out: std.ArrayList(SynonymEntry) = .empty;
    var it = val.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .array) return error.InvalidBody;
        var words: std.ArrayList([]const u8) = .empty;
        for (kv.value_ptr.array.items) |w| {
            if (w == .string) try words.append(arena, w.string);
        }
        try out.append(arena, .{ .word = kv.key_ptr.*, .words = words.items });
    }
    return out.items;
}

fn applyTypoTolerance(arena: Allocator, cur: TypoTolerance, val: Value) !TypoTolerance {
    if (val == .null) return .{};
    if (val != .object) return error.InvalidBody;
    var out = cur;
    if (val.object.get("enabled")) |v| {
        if (v == .bool) out.enabled = v.bool else if (v == .null) out.enabled = true;
    }
    if (val.object.get("minWordSizeForTypos")) |v| {
        if (v == .null) {
            out.minWordSizeForTypos = .{};
        } else if (v == .object) {
            if (v.object.get("oneTypo")) |one| {
                if (one == .integer and one.integer >= 0 and one.integer <= 255) out.minWordSizeForTypos.oneTypo = @intCast(one.integer);
            }
            if (v.object.get("twoTypos")) |two| {
                if (two == .integer and two.integer >= 0 and two.integer <= 255) out.minWordSizeForTypos.twoTypos = @intCast(two.integer);
            }
        }
    }
    if (val.object.get("disableOnWords")) |v| out.disableOnWords = try parseStringList(arena, v, &.{});
    if (val.object.get("disableOnAttributes")) |v| out.disableOnAttributes = try parseStringList(arena, v, &.{});
    return out;
}

fn updateSettings(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Settings must be a JSON object.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Settings must be a JSON object.", .{});

    var room: u64 = 0;
    const entry = try ensureIndexForUse(call, uid, .admin, null, &room);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var dec = try declaredOf(call.arena, entry);
    const obj = parsed.object;
    if (obj.get("displayedAttributes")) |v| dec.displayed_attributes = try parseStringList(call.arena, v, &star_list);
    if (obj.get("searchableAttributes")) |v| dec.searchable_attributes = try parseStringList(call.arena, v, &star_list);
    if (obj.get("filterableAttributes")) |v| dec.filterable_attributes = try parseStringList(call.arena, v, &.{});
    if (obj.get("sortableAttributes")) |v| dec.sortable_attributes = try parseStringList(call.arena, v, &.{});
    if (obj.get("rankingRules")) |v| dec.ranking_rules = try parseRankingRules(call, v);
    if (obj.get("stopWords")) |v| dec.stop_words = try parseStringList(call.arena, v, &.{});
    if (obj.get("synonyms")) |v| dec.synonyms = try parseSynonymsMap(call.arena, v);
    if (obj.get("distinctAttribute")) |v| {
        dec.distinct_attribute = if (v == .string) v.string else if (v == .null) null else return error.InvalidBody;
    }
    if (obj.get("typoTolerance")) |v| dec.typo_tolerance = try applyTypoTolerance(call.arena, dec.typo_tolerance, v);
    if (obj.get("faceting")) |v| {
        if (v == .null) dec.faceting = .{} else if (v == .object) {
            if (v.object.get("maxValuesPerFacet")) |m| {
                if (m == .integer and m.integer > 0) dec.faceting.maxValuesPerFacet = @intCast(m.integer);
            }
        }
    }
    if (obj.get("pagination")) |v| {
        if (v == .null) dec.pagination = .{} else if (v == .object) {
            if (v.object.get("maxTotalHits")) |m| {
                if (m == .integer and m.integer > 0) dec.pagination.maxTotalHits = @intCast(m.integer);
            }
        }
    }
    if (obj.get("dictionary")) |v| dec.dictionary = try parseStringList(call.arena, v, &.{});
    if (obj.get("separatorTokens")) |v| dec.separator_tokens = try parseStringList(call.arena, v, &.{});
    if (obj.get("nonSeparatorTokens")) |v| dec.non_separator_tokens = try parseStringList(call.arena, v, &.{});
    if (obj.get("localizedAttributes")) |v| dec.localized_attributes = try parseLocalizedAttributes(call.arena, v);
    if (obj.get("embedders")) |v| dec.embedders = try parseEmbedders(call, dec.embedders, v);
    if (obj.get("searchCutoffMs")) |v| {
        if (v == .null) dec.search_cutoff_ms = 0 else if (v == .integer and v.integer >= 0) dec.search_cutoff_ms = @intCast(v.integer);
    }
    dec.updated_at = now_s;

    const next_entry = try applyDeclared(call, entry, dec);
    if (next_entry != entry) next_entry.release();

    const task_uid = try recordNsTask(call, uid, "settingsUpdate", call.req.body, now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "settingsUpdate", now_s);
}

fn resetSettings(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const entry = call.enter(uid, .admin, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    const cur = try declaredOf(call.arena, entry);
    const dec = Declared{
        .uid = cur.uid,
        .primary_key = cur.primary_key,
        .created_at = cur.created_at,
        .updated_at = now_s,
        .discovered = cur.discovered,
        .nested = cur.nested,
    };
    const next_entry = try applyDeclared(call, entry, dec);
    if (next_entry != entry) next_entry.release();

    const task_uid = try recordNsTask(call, uid, "settingsUpdate", "{}", now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "settingsUpdate", now_s);
}

fn getSubSetting(call: *Call, uid: []const u8, sub: []const u8) !void {
    const entry = call.enter(uid, .read, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const d = try declaredOf(call.arena, entry);
    if (eql(u8, sub, "displayed-attributes")) return writeStringArray(call.res, d.displayed_attributes);
    if (eql(u8, sub, "searchable-attributes")) return writeStringArray(call.res, d.searchable_attributes);
    if (eql(u8, sub, "filterable-attributes")) return writeStringArray(call.res, d.filterable_attributes);
    if (eql(u8, sub, "sortable-attributes")) return writeStringArray(call.res, d.sortable_attributes);
    if (eql(u8, sub, "ranking-rules")) return writeStringArray(call.res, d.ranking_rules);
    if (eql(u8, sub, "stop-words")) return writeStringArray(call.res, d.stop_words);
    if (eql(u8, sub, "synonyms")) return writeSynonyms(call.res, d.synonyms);
    if (eql(u8, sub, "distinct-attribute")) {
        if (d.distinct_attribute) |da| return server.string(call.res, da);
        return server.text(call.res, "null");
    }
    if (eql(u8, sub, "typo-tolerance")) return writeTypoTolerance(call.res, d.typo_tolerance);
    if (eql(u8, sub, "faceting")) return server.print(call.res, "{{\"maxValuesPerFacet\":{d}}}", .{d.faceting.maxValuesPerFacet});
    if (eql(u8, sub, "pagination")) return server.print(call.res, "{{\"maxTotalHits\":{d}}}", .{d.pagination.maxTotalHits});
    if (eql(u8, sub, "dictionary")) return writeStringArray(call.res, d.dictionary);
    if (eql(u8, sub, "separator-tokens")) return writeStringArray(call.res, d.separator_tokens);
    if (eql(u8, sub, "non-separator-tokens")) return writeStringArray(call.res, d.non_separator_tokens);
    if (eql(u8, sub, "localized-attributes")) return writeLocalizedAttributes(call.res, d.localized_attributes);
    if (eql(u8, sub, "embedders")) return writeEmbedders(call.res, d.embedders);
    if (eql(u8, sub, "search-cutoff-ms")) {
        if (d.search_cutoff_ms > 0) return server.print(call.res, "{d}", .{d.search_cutoff_ms});
        return server.text(call.res, "null");
    }
    return error.NotFound;
}

fn updateSubSetting(call: *Call, uid: []const u8, sub: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const val = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Invalid JSON setting value.", .{});
    };
    var room: u64 = 0;
    const entry = try ensureIndexForUse(call, uid, .admin, null, &room);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var dec = try declaredOf(call.arena, entry);
    if (eql(u8, sub, "displayed-attributes")) dec.displayed_attributes = try parseStringList(call.arena, val, &star_list) else if (eql(u8, sub, "searchable-attributes")) dec.searchable_attributes = try parseStringList(call.arena, val, &star_list) else if (eql(u8, sub, "filterable-attributes")) dec.filterable_attributes = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "sortable-attributes")) dec.sortable_attributes = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "ranking-rules")) dec.ranking_rules = try parseRankingRules(call, val) else if (eql(u8, sub, "stop-words")) dec.stop_words = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "synonyms")) dec.synonyms = try parseSynonymsMap(call.arena, val) else if (eql(u8, sub, "distinct-attribute")) {
        dec.distinct_attribute = if (val == .string) val.string else if (val == .null) null else return error.InvalidBody;
    } else if (eql(u8, sub, "typo-tolerance")) dec.typo_tolerance = try applyTypoTolerance(call.arena, dec.typo_tolerance, val) else if (eql(u8, sub, "faceting")) {
        if (val == .null) dec.faceting = .{} else if (val == .object) {
            if (val.object.get("maxValuesPerFacet")) |m| {
                if (m == .integer and m.integer > 0) dec.faceting.maxValuesPerFacet = @intCast(m.integer);
            }
        } else return error.InvalidBody;
    } else if (eql(u8, sub, "pagination")) {
        if (val == .null) dec.pagination = .{} else if (val == .object) {
            if (val.object.get("maxTotalHits")) |m| {
                if (m == .integer and m.integer > 0) dec.pagination.maxTotalHits = @intCast(m.integer);
            }
        } else return error.InvalidBody;
    } else if (eql(u8, sub, "dictionary")) dec.dictionary = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "separator-tokens")) dec.separator_tokens = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "non-separator-tokens")) dec.non_separator_tokens = try parseStringList(call.arena, val, &.{}) else if (eql(u8, sub, "localized-attributes")) dec.localized_attributes = try parseLocalizedAttributes(call.arena, val) else if (eql(u8, sub, "embedders")) dec.embedders = try parseEmbedders(call, dec.embedders, val) else if (eql(u8, sub, "search-cutoff-ms")) {
        if (val == .null) dec.search_cutoff_ms = 0 else if (val == .integer and val.integer >= 0) dec.search_cutoff_ms = @intCast(val.integer) else return error.InvalidBody;
    } else return error.NotFound;

    dec.updated_at = now_s;
    const next_entry = try applyDeclared(call, entry, dec);
    if (next_entry != entry) next_entry.release();

    const task_uid = try recordNsTask(call, uid, "settingsUpdate", "{}", now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "settingsUpdate", now_s);
}

fn resetSubSetting(call: *Call, uid: []const u8, sub: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const now_s = nowSeconds(call.node);
    const entry = call.enter(uid, .admin, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    try call.lockWriter(entry);
    defer entry.writer.unlock(call.node.io);
    if (entry.dropped.load(.acquire)) return noIndex(call, uid, error.NotFound);

    var dec = try declaredOf(call.arena, entry);
    if (eql(u8, sub, "displayed-attributes")) dec.displayed_attributes = &star_list else if (eql(u8, sub, "searchable-attributes")) dec.searchable_attributes = &star_list else if (eql(u8, sub, "filterable-attributes")) dec.filterable_attributes = &.{} else if (eql(u8, sub, "sortable-attributes")) dec.sortable_attributes = &.{} else if (eql(u8, sub, "ranking-rules")) dec.ranking_rules = &default_ranking_rules else if (eql(u8, sub, "stop-words")) dec.stop_words = &.{} else if (eql(u8, sub, "synonyms")) dec.synonyms = &.{} else if (eql(u8, sub, "distinct-attribute")) dec.distinct_attribute = null else if (eql(u8, sub, "typo-tolerance")) dec.typo_tolerance = .{} else if (eql(u8, sub, "faceting")) dec.faceting = .{} else if (eql(u8, sub, "pagination")) dec.pagination = .{} else if (eql(u8, sub, "dictionary")) dec.dictionary = &.{} else if (eql(u8, sub, "separator-tokens")) dec.separator_tokens = &.{} else if (eql(u8, sub, "non-separator-tokens")) dec.non_separator_tokens = &.{} else if (eql(u8, sub, "localized-attributes")) dec.localized_attributes = &.{} else if (eql(u8, sub, "embedders")) dec.embedders = &.{} else if (eql(u8, sub, "search-cutoff-ms")) dec.search_cutoff_ms = 0 else return error.NotFound;

    dec.updated_at = now_s;
    const next_entry = try applyDeclared(call, entry, dec);
    if (next_entry != entry) next_entry.release();

    const task_uid = try recordNsTask(call, uid, "settingsUpdate", "{}", now_s, started_ns, null);
    return writeEnqueuedTask(call, task_uid, uid, "settingsUpdate", now_s);
}

// ---- Meilisearch Filter Translation ----

/// Whether nothing is left of a filter once what `buildFilterExpr` passes over is gone.
fn isEmptyFilter(val: Value) bool {
    return switch (val) {
        .null => true,
        .string => |s| std.mem.trim(u8, s, &std.ascii.whitespace).len == 0,
        .array => |arr| for (arr.items) |elem| {
            if (!isEmptyFilter(elem)) break false;
        } else true,
        else => false,
    };
}

/// Reads a filter to its end by itself. Filters are only put together as text once each has
/// been read like this: one that closes a parenthesis it did not open would otherwise reach
/// out of the pair put around it.
fn checkFilter(call: *Call, text: []const u8) !void {
    _ = search.filter.parse(call.arena, text, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Invalid filter expression.", .{}),
    };
}

/// The filter of a search, with a tenant token's own added to it. Null when there is neither.
fn searchFilterOf(call: *Call, asked: ?Value, tenant: ?Value, dec: Declared) !?search.filter.Expr {
    var own: std.ArrayList(u8) = .empty;
    if (asked) |fv| try buildFilterExpr(call, &own, fv, dec);
    var fixed: std.ArrayList(u8) = .empty;
    if (tenant) |tf| try buildFilterExpr(call, &fixed, tf, dec);
    if (own.items.len == 0 and fixed.items.len == 0) return null;
    var text = if (own.items.len > 0) own.items else fixed.items;
    if (own.items.len > 0 and fixed.items.len > 0) {
        try checkFilter(call, own.items);
        try checkFilter(call, fixed.items);
        text = try std.fmt.allocPrint(call.arena, "({s}) AND ({s})", .{ own.items, fixed.items });
    }
    return search.filter.parse(call.arena, text, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Invalid filter expression.", .{}),
    };
}

fn translateFilterValue(call: *Call, val: Value, dec: Declared) !search.filter.Expr {
    var buf: std.ArrayList(u8) = .empty;
    try buildFilterExpr(call, &buf, val, dec);
    if (buf.items.len == 0) return search.filter.Expr.everything;
    return search.filter.parse(call.arena, buf.items, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Invalid filter expression.", .{}),
    };
}

fn buildFilterExpr(call: *Call, out: *std.ArrayList(u8), val: Value, dec: Declared) !void {
    switch (val) {
        .null => {},
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) return;
            try translateFilterString(call, out, trimmed, dec);
        },
        .array => |arr| {
            // Outer array is AND; inner arrays are OR.
            var first = true;
            for (arr.items) |elem| {
                var part: std.ArrayList(u8) = .empty;
                switch (elem) {
                    .string => |s| {
                        const trimmed = std.mem.trim(u8, s, " \t\r\n");
                        if (trimmed.len == 0) continue;
                        try translateFilterString(call, &part, trimmed, dec);
                        try checkFilter(call, part.items);
                    },
                    .array => |or_arr| {
                        var first_or = true;
                        for (or_arr.items) |or_item| {
                            if (or_item != .string) return refuse(call, error.InvalidParameter, "invalid_search_filter", "Nested filter arrays may only contain strings.", .{});
                            const trimmed = std.mem.trim(u8, or_item.string, " \t\r\n");
                            if (trimmed.len == 0) continue;
                            if (!first_or) try part.appendSlice(call.arena, " OR ");
                            first_or = false;
                            try part.append(call.arena, '(');
                            const from = part.items.len;
                            try translateFilterString(call, &part, trimmed, dec);
                            try checkFilter(call, part.items[from..]);
                            try part.append(call.arena, ')');
                        }
                    },
                    else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Filter array elements must be strings or arrays of strings.", .{}),
                }
                if (part.items.len == 0) continue;
                if (!first) try out.appendSlice(call.arena, " AND ");
                first = false;
                try out.append(call.arena, '(');
                try out.appendSlice(call.arena, part.items);
                try out.append(call.arena, ')');
            }
        },
        else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Parameter `filter` must be a string or an array.", .{}),
    }
}

/// Translates a Meilisearch filter string into `search.filter` syntax:
/// - `_geoRadius(lat, lng, m)` -> `geo_radius(_geo, lat, lng, m)`
/// - `_geoBoundingBox([n, e], [s, w])` -> `geo_box(_geo, s, w, n, e)`
/// - `field IS NULL`, `field IS EMPTY`, `field EXISTS` -> `is_null(field)`, `is_empty(field)`,
///   `has_member(field)`, and with a `NOT` those the other does not pass
/// - `field NOT IN [...]` -> `(NOT field IN [...])`
/// - `field a TO b` -> `(field >= a AND field <= b)`
/// Also checks that referenced fields are in `dec.filterable_attributes`.
fn translateFilterString(call: *Call, out: *std.ArrayList(u8), input: []const u8, dec: Declared) !void {
    const a = call.arena;
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (std.ascii.isWhitespace(c)) {
            try out.append(a, c);
            i += 1;
            continue;
        }
        // Quoted string literal: copy verbatim, unless it is the name of an attribute.
        if ((c == '\'' or c == '"') and !quotedName(input, i)) {
            try out.append(a, c);
            i += 1;
            while (i < input.len) {
                const ch = input[i];
                try out.append(a, ch);
                i += 1;
                if (ch == '\\' and i < input.len) {
                    try out.append(a, input[i]);
                    i += 1;
                } else if (ch == c) break;
            }
            continue;
        }
        // Punctuation / operators: copy verbatim.
        if (std.mem.indexOfScalar(u8, "()[],=!<>", c) != null) {
            try out.append(a, c);
            i += 1;
            continue;
        }
        // Read word token.
        const start = i;
        const named = c == '\'' or c == '"';
        if (named) {
            i = scanFilterLiteralEnd(input, i);
        } else while (i < input.len and !std.ascii.isWhitespace(input[i]) and
            std.mem.indexOfScalar(u8, "()[],=!<>'\"", input[i]) == null) i += 1;
        const word = if (named) input[start + 1 .. i - 1] else input[start..i];
        // A name that may not be one word: quoted there too, in its own way.
        if (named) {
            if (std.mem.indexOfAny(u8, word, "`\\") != null) return refuse(call, error.InvalidParameter, "invalid_search_filter", "Attribute `{s}` cannot be filtered by for the signs in its name.", .{word});
        }
        const shown = if (named) try std.fmt.allocPrint(a, "`{s}`", .{word}) else word;

        // Geo functions
        if (std.ascii.eqlIgnoreCase(word, "_geoRadius")) {
            if (!dec.isFilterable("_geo")) return refuse(call, error.InvalidParameter, "invalid_search_filter", "Attribute `_geo` is not filterable.", .{});
            i = skipWs(input, i);
            if (i >= input.len or input[i] != '(') return refuse(call, error.InvalidParameter, "invalid_search_filter", "Expected `(` after `_geoRadius`.", .{});
            i += 1;
            const close = std.mem.indexOfScalarPos(u8, input, i, ')') orelse return refuse(call, error.InvalidParameter, "invalid_search_filter", "Unclosed `_geoRadius`.", .{});
            try out.appendSlice(a, "geo_radius(_geo, ");
            try out.appendSlice(a, input[i..close]);
            try out.append(a, ')');
            i = close + 1;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(word, "_geoBoundingBox")) {
            if (!dec.isFilterable("_geo")) return refuse(call, error.InvalidParameter, "invalid_search_filter", "Attribute `_geo` is not filterable.", .{});
            i = skipWs(input, i);
            if (i >= input.len or input[i] != '(') return refuse(call, error.InvalidParameter, "invalid_search_filter", "Expected `(` after `_geoBoundingBox`.", .{});
            i += 1;
            const close = std.mem.indexOfScalarPos(u8, input, i, ')') orelse return refuse(call, error.InvalidParameter, "invalid_search_filter", "Unclosed `_geoBoundingBox`.", .{});
            const inner = input[i..close];
            // Parse `[north, east], [south, west]` -> `geo_box(_geo, south, west, north, east)`
            var nums: [4][]const u8 = undefined;
            var ncount: usize = 0;
            var it = std.mem.tokenizeAny(u8, inner, "[] ,\t\r\n");
            while (it.next()) |tok| {
                if (ncount == 4) return refuse(call, error.InvalidParameter, "invalid_search_filter", "Too many coordinates in `_geoBoundingBox`.", .{});
                nums[ncount] = tok;
                ncount += 1;
            }
            if (ncount != 4) return refuse(call, error.InvalidParameter, "invalid_search_filter", "`_geoBoundingBox` requires 4 coordinates.", .{});
            try out.print(a, "geo_box(_geo, {s}, {s}, {s}, {s})", .{ nums[2], nums[3], nums[0], nums[1] });
            i = close + 1;
            continue;
        }

        // Logical keywords pass straight through.
        if (std.ascii.eqlIgnoreCase(word, "AND") or std.ascii.eqlIgnoreCase(word, "OR") or std.ascii.eqlIgnoreCase(word, "NOT")) {
            try out.appendSlice(a, word);
            continue;
        }

        // Peek next token after `word` to see if `word` is a field name followed by an operator / special form.
        const after_ws = skipWs(input, i);
        if (after_ws < input.len) {
            const next_word = peekWord(input, after_ws);
            if (next_word.len > 0) {
                // `field IS NULL` / `field IS NOT NULL` / `field IS EMPTY` / `field IS NOT EMPTY`
                if (std.ascii.eqlIgnoreCase(next_word, "IS")) {
                    try checkFilterable(call, dec, word);
                    var pos = skipWs(input, after_ws + next_word.len);
                    const w2 = peekWord(input, pos);
                    if (std.ascii.eqlIgnoreCase(w2, "NOT")) {
                        pos = skipWs(input, pos + w2.len);
                        const w3 = peekWord(input, pos);
                        if (std.ascii.eqlIgnoreCase(w3, "NULL") or std.ascii.eqlIgnoreCase(w3, "EMPTY")) {
                            try out.print(a, "(NOT {s}({s}))", .{ if (std.ascii.eqlIgnoreCase(w3, "NULL")) "is_null" else "is_empty", shown });
                            i = pos + w3.len;
                            continue;
                        }
                    } else if (std.ascii.eqlIgnoreCase(w2, "NULL") or std.ascii.eqlIgnoreCase(w2, "EMPTY")) {
                        try out.print(a, "{s}({s})", .{ if (std.ascii.eqlIgnoreCase(w2, "NULL")) "is_null" else "is_empty", shown });
                        i = pos + w2.len;
                        continue;
                    }
                }
                // `field NOT EXISTS` / `field NOT IN [...]`
                if (std.ascii.eqlIgnoreCase(next_word, "NOT")) {
                    const pos2 = skipWs(input, after_ws + next_word.len);
                    const w2 = peekWord(input, pos2);
                    if (std.ascii.eqlIgnoreCase(w2, "EXISTS")) {
                        try checkFilterable(call, dec, word);
                        try out.print(a, "(NOT has_member({s}))", .{shown});
                        i = pos2 + w2.len;
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(w2, "IN")) {
                        try checkFilterable(call, dec, word);
                        const pos3 = skipWs(input, pos2 + w2.len);
                        if (pos3 < input.len and input[pos3] == '[') {
                            if (findMatchingBracket(input, pos3)) |end_br| {
                                try out.print(a, "(NOT {s} IN {s})", .{ shown, input[pos3 .. end_br + 1] });
                                i = end_br + 1;
                                continue;
                            }
                        }
                    }
                    if (std.ascii.eqlIgnoreCase(w2, "CONTAINS")) {
                        try checkFilterable(call, dec, word);
                        const pos3 = skipWs(input, pos2 + w2.len);
                        const lit_end = scanFilterLiteralEnd(input, pos3);
                        if (lit_end > pos3) {
                            try out.print(a, "(NOT {s} CONTAINS {s})", .{ shown, input[pos3..lit_end] });
                            i = lit_end;
                            continue;
                        }
                    }
                    if (std.ascii.eqlIgnoreCase(w2, "STARTS")) {
                        try checkFilterable(call, dec, word);
                        const pos3 = skipWs(input, pos2 + w2.len);
                        const w3 = peekWord(input, pos3);
                        if (std.ascii.eqlIgnoreCase(w3, "WITH")) {
                            const pos4 = skipWs(input, pos3 + w3.len);
                            const lit_end = scanFilterLiteralEnd(input, pos4);
                            if (lit_end > pos4) {
                                try out.print(a, "(NOT {s} STARTS WITH {s})", .{ shown, input[pos4..lit_end] });
                                i = lit_end;
                                continue;
                            }
                        }
                    }
                }
                // `field EXISTS` / `field IN` / `field CONTAINS` / `field STARTS WITH`
                if (std.ascii.eqlIgnoreCase(next_word, "EXISTS") or std.ascii.eqlIgnoreCase(next_word, "IN") or
                    std.ascii.eqlIgnoreCase(next_word, "CONTAINS") or std.ascii.eqlIgnoreCase(next_word, "STARTS"))
                {
                    try checkFilterable(call, dec, word);
                    if (std.ascii.eqlIgnoreCase(next_word, "EXISTS")) {
                        try out.print(a, "has_member({s})", .{shown});
                        i = after_ws + next_word.len;
                        continue;
                    }
                    try out.appendSlice(a, shown);
                    continue;
                }
                // `field low TO high`
                const after_low = skipWs(input, after_ws + next_word.len);
                const maybe_to = peekWord(input, after_low);
                if (std.ascii.eqlIgnoreCase(maybe_to, "TO")) {
                    try checkFilterable(call, dec, word);
                    const pos_hi = skipWs(input, after_low + maybe_to.len);
                    const hi = peekWord(input, pos_hi);
                    if (hi.len > 0) {
                        if (isKept(dec, word) and isNumber(next_word) and isNumber(hi)) {
                            try out.print(a, "number({s}, {s}, {s})", .{ shown, next_word, hi });
                        } else try out.print(a, "({s} >= {s} AND {s} <= {s})", .{ shown, next_word, shown, hi });
                        i = pos_hi + hi.len;
                        continue;
                    }
                }
            } else if (input[after_ws] == '=' or input[after_ws] == '!' or input[after_ws] == '<' or input[after_ws] == '>') {
                try checkFilterable(call, dec, word);
                var at = after_ws + 1;
                if (at < input.len and input[at] == '=') at += 1;
                const op = input[after_ws..at];
                const from = skipWs(input, at);
                const end = scanFilterLiteralEnd(input, from);
                const given = input[from..end];
                if (try numberOp(a, dec, word, shown, op, given)) |made| {
                    try out.appendSlice(a, made);
                    i = end;
                    continue;
                }
            }
        }
        try out.appendSlice(a, shown);
    }
}

/// Whether the quoted text at `at` is what is compared, and not what it is compared with.
fn quotedName(input: []const u8, at: usize) bool {
    const end = scanFilterLiteralEnd(input, at);
    const next = skipWs(input, end);
    if (next >= input.len) return false;
    if (std.mem.indexOfScalar(u8, "=!<>", input[next]) != null) return true;
    const word = peekWord(input, next);
    for ([_][]const u8{ "IS", "IN", "NOT", "EXISTS", "CONTAINS", "STARTS" }) |known| {
        if (std.ascii.eqlIgnoreCase(word, known)) return true;
    }
    return std.ascii.eqlIgnoreCase(peekWord(input, skipWs(input, next + word.len)), "TO");
}

fn isNumber(text: []const u8) bool {
    const number = std.fmt.parseFloat(f64, text) catch return false;
    return std.math.isFinite(number);
}

/// Whether an attribute is kept as text: lists of numbers are, and what is a number in one
/// document and text in another.
fn isKept(dec: Declared, name: []const u8) bool {
    return (dec.discoveredKind(name) orelse .text) == .text and !eql(u8, name, "_geo");
}

/// A comparison with a number, written for how the attribute is kept. Null when it can stay
/// as it was given.
fn numberOp(arena: Allocator, dec: Declared, name: []const u8, shown: []const u8, op: []const u8, given: []const u8) !?[]const u8 {
    if (given.len == 0) return null;
    const quoted = given.len >= 2 and (given[0] == '"' or given[0] == '\'');
    const inner = if (quoted) given[1 .. given.len - 1] else given;
    if (!isNumber(inner)) return null;
    const equal = eql(u8, op, "=") or eql(u8, op, "!=");
    if (!isKept(dec, name)) {
        // `id = "1"` is asked of a number too.
        return if (quoted) try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ shown, op, inner }) else null;
    }
    // `10` is found as it is written, and only what is greater or less needs the numbers.
    return if (equal or quoted) null else try std.fmt.allocPrint(arena, "number({s}) {s} {s}", .{ shown, op, inner });
}

fn checkFilterable(call: *Call, dec: Declared, field: []const u8) !void {
    if (!dec.isFilterable(field)) {
        return refuse(call, error.InvalidParameter, "invalid_search_filter", "Attribute `{s}` is not filterable.", .{field});
    }
}

fn skipWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    return i;
}

fn peekWord(s: []const u8, start: usize) []const u8 {
    var i = start;
    while (i < s.len and !std.ascii.isWhitespace(s[i]) and
        std.mem.indexOfScalar(u8, "()[],=!<>'\"", s[i]) == null) i += 1;
    return s[start..i];
}

fn scanFilterLiteralEnd(s: []const u8, start: usize) usize {
    if (start >= s.len) return start;
    const c = s[start];
    if (c == '"' or c == '\'') {
        var i = start + 1;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (s[i] == c) return i + 1;
        }
        return s.len;
    }
    return start + peekWord(s, start).len;
}

fn findMatchingBracket(s: []const u8, open_pos: usize) ?usize {
    var i = open_pos + 1;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\'' or c == '"') {
            i += 1;
            while (i < s.len) : (i += 1) {
                if (s[i] == '\\') {
                    i += 1;
                } else if (s[i] == c) break;
            }
        } else if (c == ']') return i;
    }
    return null;
}

// ---- Search, Highlighting, Geo Distance, Multi-Search & Federation ----

const SearchReq = struct {
    q: []const u8 = "",
    offset: usize = 0,
    limit: usize = 20,
    page: ?usize = null,
    hits_per_page: ?usize = null,
    filter: ?Value = null,
    facets: []const []const u8 = &.{},
    sort: []const []const u8 = &.{},
    attributes_to_retrieve: []const []const u8 = &star_list,
    attributes_to_search_on: []const []const u8 = &star_list,
    attributes_to_highlight: []const []const u8 = &.{},
    attributes_to_crop: []const []const u8 = &.{},
    crop_length: usize = 10,
    crop_marker: []const u8 = "\xe2\x80\xa6",
    highlight_pre_tag: []const u8 = "<em>",
    highlight_post_tag: []const u8 = "</em>",
    show_matches_position: bool = false,
    show_ranking_score: bool = false,
    distinct: ?[]const u8 = null,
    /// Nothing that scores less is found.
    least_score: ?f64 = null,
    matching_strategy: []const u8 = "last",
    vector: ?[]const f32 = null,
    hybrid_ratio: ?f32 = null,
    hybrid_embedder: []const u8 = "default",
    retrieve_vectors: bool = false,
    /// Values of each facet, in place of what the index is set to.
    facet_values: ?usize = null,
};

fn parseSearchReqFast(arena: Allocator, raw: []const u8) !?SearchReq {
    var i: usize = 0;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
    if (i >= raw.len or raw[i] != '{') return null;
    i += 1;
    var r = SearchReq{};
    while (true) {
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;
        if (raw[i] == '}') {
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            return if (i == raw.len) r else null;
        }
        if (raw[i] != '"') return null;
        i += 1;
        const ks = i;
        while (i < raw.len and raw[i] != '"' and raw[i] != '\\') : (i += 1) {}
        if (i >= raw.len or raw[i] == '\\') return null;
        const key = raw[ks..i];
        i += 1;
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len or raw[i] != ':') return null;
        i += 1;
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;

        if (raw[i] == '"') {
            i += 1;
            const vs = i;
            var has_esc = false;
            while (i < raw.len) : (i += 1) {
                const c = raw[i];
                if (c == '"') break;
                if (c == '\\') {
                    has_esc = true;
                    i += 1;
                    if (i >= raw.len) return null;
                    if (raw[i] != '"' and raw[i] != '\\') return null;
                } else if (c < 0x20) return null;
            }
            if (i >= raw.len or raw[i] != '"') return null;
            const sv: []const u8 = if (!has_esc) raw[vs..i] else blk: {
                var unesc: std.ArrayList(u8) = .empty;
                try unesc.ensureTotalCapacity(arena, i - vs);
                var p = vs;
                while (p < i) : (p += 1) {
                    if (raw[p] == '\\') {
                        p += 1;
                        unesc.appendAssumeCapacity(raw[p]);
                    } else {
                        unesc.appendAssumeCapacity(raw[p]);
                    }
                }
                break :blk unesc.items;
            };
            i += 1;
            if (eql(u8, key, "q")) {
                r.q = sv;
            } else if (eql(u8, key, "filter")) {
                r.filter = .{ .string = sv };
            } else if (eql(u8, key, "cropMarker")) {
                r.crop_marker = sv;
            } else if (eql(u8, key, "highlightPreTag")) {
                r.highlight_pre_tag = sv;
            } else if (eql(u8, key, "highlightPostTag")) {
                r.highlight_post_tag = sv;
            } else if (eql(u8, key, "distinct")) {
                r.distinct = sv;
            } else if (eql(u8, key, "matchingStrategy")) {
                r.matching_strategy = sv;
            } else return null;
        } else if (raw[i] == '[') {
            if (eql(u8, key, "filter")) return null;
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            while (true) {
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                if (i >= raw.len) return null;
                if (raw[i] == ']') {
                    i += 1;
                    break;
                }
                if (raw[i] != '"') return null;
                i += 1;
                const es = i;
                while (i < raw.len and raw[i] != '"' and raw[i] != '\\' and raw[i] >= 0x20) : (i += 1) {}
                if (i >= raw.len or raw[i] != '"') return null;
                try list.append(arena, raw[es..i]);
                i += 1;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                if (i >= raw.len) return null;
                if (raw[i] == ',') {
                    i += 1;
                    continue;
                }
                if (raw[i] == ']') {
                    i += 1;
                    break;
                }
                return null;
            }
            if (eql(u8, key, "facets")) {
                r.facets = list.items;
            } else if (eql(u8, key, "sort")) {
                r.sort = list.items;
            } else if (eql(u8, key, "attributesToRetrieve")) {
                r.attributes_to_retrieve = list.items;
            } else if (eql(u8, key, "attributesToSearchOn")) {
                r.attributes_to_search_on = list.items;
            } else if (eql(u8, key, "attributesToHighlight")) {
                r.attributes_to_highlight = list.items;
            } else if (eql(u8, key, "attributesToCrop")) {
                r.attributes_to_crop = list.items;
            } else return null;
        } else if (raw[i] >= '0' and raw[i] <= '9') {
            const ns = i;
            while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
            const num = std.fmt.parseInt(usize, raw[ns..i], 10) catch return null;
            if (eql(u8, key, "offset")) {
                r.offset = num;
            } else if (eql(u8, key, "limit")) {
                r.limit = num;
            } else if (eql(u8, key, "page")) {
                if (num >= 1) r.page = num;
            } else if (eql(u8, key, "hitsPerPage")) {
                r.hits_per_page = num;
            } else if (eql(u8, key, "cropLength")) {
                if (num > 0) r.crop_length = num;
            } else return null;
        } else if (std.mem.startsWith(u8, raw[i..], "true")) {
            i += 4;
            if (eql(u8, key, "showMatchesPosition")) {
                r.show_matches_position = true;
            } else if (eql(u8, key, "showRankingScore")) {
                r.show_ranking_score = true;
            } else return null;
        } else if (std.mem.startsWith(u8, raw[i..], "false")) {
            i += 5;
            if (eql(u8, key, "showMatchesPosition")) {
                r.show_matches_position = false;
            } else if (eql(u8, key, "showRankingScore")) {
                r.show_ranking_score = false;
            } else return null;
        } else return null;

        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;
        if (raw[i] == ',') {
            i += 1;
            continue;
        }
        if (raw[i] == '}') {
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            return if (i == raw.len) r else null;
        }
        return null;
    }
}

fn parseSearchReq(call: *Call, obj: std.json.ObjectMap) !SearchReq {
    var r = SearchReq{};
    if (obj.get("q")) |v| if (v == .string) {
        r.q = v.string;
    };
    if (obj.get("offset")) |v| if (v == .integer and v.integer >= 0) {
        r.offset = @intCast(v.integer);
    };
    if (obj.get("limit")) |v| if (v == .integer and v.integer >= 0) {
        r.limit = @intCast(v.integer);
    };
    if (obj.get("page")) |v| if (v == .integer and v.integer >= 1) {
        r.page = @intCast(v.integer);
    };
    if (obj.get("hitsPerPage")) |v| if (v == .integer and v.integer >= 0) {
        r.hits_per_page = @intCast(v.integer);
    };
    if (obj.get("filter")) |v| r.filter = v;
    if (obj.get("facets")) |v| r.facets = try parseStringList(call.arena, v, &.{});
    if (obj.get("sort")) |v| r.sort = try parseStringList(call.arena, v, &.{});
    if (obj.get("attributesToRetrieve")) |v| r.attributes_to_retrieve = try parseStringList(call.arena, v, &star_list);
    if (obj.get("attributesToSearchOn")) |v| r.attributes_to_search_on = try parseStringList(call.arena, v, &star_list);
    if (obj.get("attributesToHighlight")) |v| r.attributes_to_highlight = try parseStringList(call.arena, v, &.{});
    if (obj.get("attributesToCrop")) |v| r.attributes_to_crop = try parseStringList(call.arena, v, &.{});
    if (obj.get("cropLength")) |v| if (v == .integer and v.integer > 0) {
        r.crop_length = @intCast(v.integer);
    };
    if (obj.get("cropMarker")) |v| if (v == .string) {
        r.crop_marker = v.string;
    };
    if (obj.get("highlightPreTag")) |v| if (v == .string) {
        r.highlight_pre_tag = v.string;
    };
    if (obj.get("highlightPostTag")) |v| if (v == .string) {
        r.highlight_post_tag = v.string;
    };
    if (obj.get("retrieveVectors")) |v| if (v == .bool) {
        r.retrieve_vectors = v.bool;
    };
    if (obj.get("showMatchesPosition")) |v| if (v == .bool) {
        r.show_matches_position = v.bool;
    };
    if (obj.get("showRankingScore")) |v| if (v == .bool) {
        r.show_ranking_score = v.bool;
    };
    if (obj.get("distinct")) |v| if (v == .string) {
        r.distinct = v.string;
    };
    if (obj.get("rankingScoreThreshold")) |v| if (v != .null) {
        r.least_score = try leastScore(call, jsonFloat(v));
    };
    if (obj.get("matchingStrategy")) |v| if (v == .string) {
        r.matching_strategy = v.string;
    };
    if (obj.get("vector")) |v| if (v == .array and v.array.items.len > 0) {
        var vec_vals = try call.arena.alloc(f32, v.array.items.len);
        for (v.array.items, 0..) |item, idx| {
            vec_vals[idx] = switch (item) {
                .float => |f| @floatCast(f),
                .integer => |n| @floatFromInt(n),
                else => return refuse(call, error.InvalidParameter, "invalid_search_vector", "Parameter `vector` must be an array of numbers.", .{}),
            };
        }
        r.vector = vec_vals;
    };
    if (obj.get("hybrid")) |v| if (v == .object) {
        if (v.object.get("semanticRatio")) |sr| {
            if (jsonFloat(sr)) |f| r.hybrid_ratio = std.math.clamp(@as(f32, @floatCast(f)), 0.0, 1.0);
        }
        if (v.object.get("embedder")) |emb| {
            if (emb == .string and emb.string.len > 0) r.hybrid_embedder = emb.string;
        }
    };
    return r;
}

fn parseSearchReqFromQuery(call: *Call) !SearchReq {
    var r = SearchReq{};
    if (param(call, "q")) |v| r.q = v;
    r.offset = paramUsize(call, "offset", 0);
    r.limit = paramUsize(call, "limit", 20);
    if (param(call, "page")) |v| r.page = std.fmt.parseInt(usize, v, 10) catch null;
    if (param(call, "hitsPerPage")) |v| r.hits_per_page = std.fmt.parseInt(usize, v, 10) catch null;
    if (param(call, "filter")) |v| r.filter = .{ .string = v };
    if (param(call, "facets")) |v| r.facets = try splitCsv(call.arena, v);
    if (param(call, "sort")) |v| r.sort = try splitOutside(call.arena, v);
    if (param(call, "attributesToRetrieve")) |v| r.attributes_to_retrieve = try splitCsv(call.arena, v);
    if (param(call, "attributesToSearchOn")) |v| r.attributes_to_search_on = try splitCsv(call.arena, v);
    if (param(call, "attributesToHighlight")) |v| r.attributes_to_highlight = try splitCsv(call.arena, v);
    if (param(call, "attributesToCrop")) |v| r.attributes_to_crop = try splitCsv(call.arena, v);
    r.crop_length = paramUsize(call, "cropLength", r.crop_length);
    if (param(call, "cropMarker")) |v| r.crop_marker = v;
    if (param(call, "retrieveVectors")) |v| r.retrieve_vectors = eql(u8, v, "true");
    if (param(call, "highlightPreTag")) |v| r.highlight_pre_tag = v;
    if (param(call, "highlightPostTag")) |v| r.highlight_post_tag = v;
    if (param(call, "distinct")) |v| r.distinct = v;
    if (param(call, "matchingStrategy")) |v| r.matching_strategy = v;
    if (param(call, "rankingScoreThreshold")) |v| r.least_score = try leastScore(call, std.fmt.parseFloat(f64, v) catch null);
    if (param(call, "showMatchesPosition")) |v| r.show_matches_position = eql(u8, v, "true");
    if (param(call, "showRankingScore")) |v| r.show_ranking_score = eql(u8, v, "true");
    return r;
}

/// As `splitCsv`, but not at a comma between brackets: `_geoPoint(50.1,2.0):asc` is one.
fn splitOutside(arena: Allocator, csv: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (csv, 0..) |c, at| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) {
            try out.append(arena, std.mem.trim(u8, csv[start..at], " "));
            start = at + 1;
        },
        else => {},
    };
    try out.append(arena, std.mem.trim(u8, csv[start..], " "));
    return out.items;
}

fn splitCsv(arena: Allocator, csv: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, csv, ',');
    while (it.next()) |p| try out.append(arena, std.mem.trim(u8, p, " "));
    return out.items;
}

/// The synonyms as the words of the index are: folded, and cut to their stem.
const SynonymLookup = struct {
    entries: []const SynonymEntry,

    fn init(arena: Allocator, config: search.analysis.Config, given: []const SynonymEntry) !SynonymLookup {
        var entries: std.ArrayList(SynonymEntry) = .empty;
        for (given) |entry| {
            const word = try oneToken(arena, config, entry.word) orelse continue;
            var words: std.ArrayList([]const u8) = .empty;
            for (entry.words) |other| {
                if (try oneToken(arena, config, other)) |single| try words.append(arena, single);
            }
            if (words.items.len > 0) try entries.append(arena, .{ .word = word, .words = words.items });
        }
        return .{ .entries = entries.items };
    }

    fn oneToken(arena: Allocator, config: search.analysis.Config, text: []const u8) !?[]const u8 {
        const all = try tokens(arena, config, text);
        return if (all.len == 1) all[0].text else null;
    }

    const Token = struct { text: []const u8, start: usize, end: usize };

    fn tokens(arena: Allocator, config: search.analysis.Config, text: []const u8) ![]const Token {
        var all: std.ArrayList(Token) = .empty;
        var buf: [search.analysis.max_token_len]u8 = undefined;
        var words = search.analysis.Tokenizer.init(text, config);
        while (words.next(&buf)) |word| try all.append(arena, .{ .text = try arena.dupe(u8, word.text), .start = word.start, .end = word.end });
        return all.items;
    }

    /// The query with a synonym in the place of what it is one of, where either is more than
    /// one word: `new york` for `ny`.
    fn variants(arena: Allocator, config: search.analysis.Config, given: []const SynonymEntry, q: []const u8) ![]const []const u8 {
        const most = 16;
        const asked = try tokens(arena, config, q);
        var all: std.ArrayList([]const u8) = .empty;
        for (given) |entry| {
            const of_entry = try tokens(arena, config, entry.word);
            if (of_entry.len == 0 or of_entry.len > asked.len) continue;
            for (0..asked.len - of_entry.len + 1) |at| {
                for (of_entry, asked[at..][0..of_entry.len]) |a, b| {
                    if (!eql(u8, a.text, b.text)) break;
                } else for (entry.words) |other| {
                    if (of_entry.len == 1 and (try tokens(arena, config, other)).len <= 1) continue;
                    if (all.items.len == most) return all.items;
                    try all.append(arena, try std.mem.concat(arena, u8, &.{ q[0..asked[at].start], other, q[asked[at + of_entry.len - 1].end..] }));
                }
            }
        }
        return all.items;
    }

    fn of(context: *const anyopaque, word: []const u8) []const []const u8 {
        const self: *const @This() = @ptrCast(@alignCast(context));
        for (self.entries) |e| {
            if (eql(u8, e.word, word)) return e.words;
        }
        return &.{};
    }
};

fn parseGeoPointSort(spec: []const u8) ?struct { lat: f64, lng: f64, descending: bool } {
    if (!std.mem.startsWith(u8, spec, "_geoPoint(")) return null;
    const close = std.mem.indexOfScalar(u8, spec, ')') orelse return null;
    const inner = spec[10..close];
    const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return null;
    const lat = std.fmt.parseFloat(f64, std.mem.trim(u8, inner[0..comma], " ")) catch return null;
    const lng = std.fmt.parseFloat(f64, std.mem.trim(u8, inner[comma + 1 ..], " ")) catch return null;
    const rest = spec[close + 1 ..];
    const desc = eql(u8, rest, ":desc");
    if (!desc and !eql(u8, rest, ":asc")) return null;
    return .{ .lat = lat, .lng = lng, .descending = desc };
}

fn haversineMeters(lat1: f64, lng1: f64, lat2: f64, lng2: f64) i64 {
    const r: f64 = 6_371_000.0;
    const dlat = (lat2 - lat1) * std.math.pi / 180.0;
    const dlng = (lng2 - lng1) * std.math.pi / 180.0;
    const a_lat = lat1 * std.math.pi / 180.0;
    const b_lat = lat2 * std.math.pi / 180.0;
    const s1 = @sin(dlat / 2.0);
    const s2 = @sin(dlng / 2.0);
    const h = s1 * s1 + @cos(a_lat) * @cos(b_lat) * s2 * s2;
    const dist = 2.0 * r * std.math.asin(@sqrt(@min(1.0, h)));
    return std.math.lossyCast(i64, @round(dist));
}

fn extractGeo(obj: std.json.ObjectMap) ?[2]f64 {
    const g = obj.get("_geo") orelse return null;
    switch (g) {
        .object => |go| {
            const lat = jsonFloat(go.get("lat") orelse return null) orelse return null;
            const lng = jsonFloat(go.get("lng") orelse return null) orelse return null;
            return .{ lat, lng };
        },
        .array => |arr| {
            if (arr.items.len != 2) return null;
            const lat = jsonFloat(arr.items[0]) orelse return null;
            const lng = jsonFloat(arr.items[1]) orelse return null;
            return .{ lat, lng };
        },
        else => return null,
    }
}

fn jsonFloat(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn ruleOf(name: []const u8) ?search.segment.Rule {
    const names = [_][]const u8{ "typo", "proximity", "attribute", "exactness" };
    const rules = [_]search.segment.Rule{ .typos, .proximity, .attribute, .exactness };
    for (names, rules) |known, rule| if (eql(u8, name, known)) return rule;
    return null;
}

/// The rules by which matches are told apart, those of the list first and in its order.
fn matchRules(list: []const []const u8) [5]search.segment.Rule {
    var out: [5]search.segment.Rule = undefined;
    var count: usize = 0;
    var seen: [5]bool = @splat(false);
    for (list) |name| {
        const rule = ruleOf(name) orelse continue;
        if (seen[@backingInt(rule)]) continue;
        seen[@backingInt(rule)] = true;
        out[count] = rule;
        count += 1;
    }
    for (search.segment.default_rules) |rule| {
        if (seen[@backingInt(rule)]) continue;
        out[count] = rule;
        count += 1;
    }
    return out;
}

/// The whole order: what `sort` asks for and rules such as `year:desc` go where the list has
/// them among the rules of how well a document matches.
fn orderBy(arena: Allocator, sorts: *std.ArrayList(search.query.SortBy), list: []const []const u8, asked: []const search.query.SortBy, has_query: bool) !void {
    var by_match: usize = 0;
    var total: usize = 0;
    for (list) |name| total += @intFromBool(ruleOf(name) != null);
    var words = false;
    var done = !has_query;
    var asked_there = false;
    for (list) |name| {
        if (ruleOf(name) != null) by_match += 1;
        if (eql(u8, name, "words")) words = true;
        const own: ?search.query.SortBy = if (std.mem.lastIndexOfScalar(u8, name, ':')) |colon| own: {
            const direction = name[colon + 1 ..];
            if (!eql(u8, direction, "asc") and !eql(u8, direction, "desc")) break :own null;
            break :own .{ .column = .{ .name = name[0..colon], .descending = eql(u8, direction, "desc") } };
        } else null;
        const here: []const search.query.SortBy = if (own) |*one| one[0..1] else if (eql(u8, name, "sort")) asked else continue;
        asked_there = asked_there or own == null;
        if (here.len == 0) continue;
        if (!done and (by_match > 0 or words)) {
            // With none of the rules after it, all of how well it matches comes first.
            done = by_match == total;
            try sorts.append(arena, if (done) .relevance else .{ .relevance_by = @intCast(by_match) });
        }
        try sorts.appendSlice(arena, here);
    }
    if (!done) try sorts.append(arena, .relevance);
    if (!asked_there) try sorts.appendSlice(arena, asked);
}

fn stripStopWords(arena: Allocator, text: []const u8, stop_words: []const []const u8) ![]const u8 {
    if (stop_words.len == 0 or text.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |w| {
        var skip = false;
        for (stop_words) |sw| {
            if (std.ascii.eqlIgnoreCase(w, sw)) {
                skip = true;
                break;
            }
        }
        if (skip) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, w);
    }
    return out.items;
}

/// Checks tenant token `searchRules` for `uid` and resolved `canonical_uid` (so aliases
/// cannot bypass per-index tenant filters), returning any mandatory tenant filter.
fn tenantRuleFor(call: *Call, uid: []const u8, canonical_uid: []const u8) !?Value {
    const scope = call.scope orelse return null;
    if (scope.embedded.len == 0) return null;
    const payload = std.json.parseFromSliceLeaky(Value, call.arena, scope.embedded, .{}) catch return error.Forbidden;
    if (payload != .object) return error.Forbidden;
    const rules = payload.object.get("searchRules") orelse return error.Forbidden;
    switch (rules) {
        .array => |arr| {
            for (arr.items) |item| {
                if (item == .string and (eql(u8, item.string, "*") or eql(u8, item.string, canonical_uid) or eql(u8, item.string, uid))) return null;
            }
            return refuse(call, error.Forbidden, "invalid_api_key", "Tenant token does not allow searching index `{s}`.", .{uid});
        },
        .object => |obj| {
            const rule = obj.get(canonical_uid) orelse obj.get(uid) orelse obj.get("*") orelse {
                return refuse(call, error.Forbidden, "invalid_api_key", "Tenant token does not allow searching index `{s}`.", .{uid});
            };
            if (rule == .null) return null;
            if (rule == .object) return rule.object.get("filter");
            return null;
        },
        else => return error.Forbidden,
    }
}

fn rankingScoreOf(score: search.segment.Score, has_query: bool) f64 {
    if (!has_query) return 1.0;
    const penalty: f64 = @as(f64, @floatFromInt(score.missing)) * 0.35 +
        @as(f64, @floatFromInt(score.typos)) * 0.15 +
        @as(f64, @floatFromInt(@min(score.proximity, 20))) * 0.005 +
        @as(f64, @floatFromInt(@min(score.attribute, 10))) * 0.02 +
        @as(f64, @floatFromInt(score.inexact)) * 0.03;
    return @max(0.05, 1.0 - penalty);
}

/// The words of a query as the index has them, to be found again in a text.
const Terms = struct {
    config: search.analysis.Config = .{},
    words: []const []const u8 = &.{},
    /// The last word may be the start of one.
    prefix: bool = false,
    one_typo: usize = 5,
    two_typos: usize = 9,

    fn of(arena: Allocator, exec: SearchExecution) !Terms {
        const all = try SynonymLookup.tokens(arena, exec.text, exec.effective_q);
        const words = try arena.alloc([]const u8, all.len);
        for (words, all) |*slot, token| slot.* = token.text;
        const tolerance = exec.declared.typo_tolerance;
        const never = std.math.maxInt(usize);
        return .{
            .config = exec.text,
            .words = words,
            .prefix = exec.effective_q.len > 0 and !std.ascii.isWhitespace(exec.effective_q[exec.effective_q.len - 1]),
            .one_typo = if (tolerance.enabled) tolerance.minWordSizeForTypos.oneTypo else never,
            .two_typos = if (tolerance.enabled) tolerance.minWordSizeForTypos.twoTypos else never,
        };
    }

    fn has(self: *const Terms, word: []const u8) bool {
        for (self.words, 0..) |term, at| {
            if (eql(u8, term, word)) return true;
            if (self.prefix and at + 1 == self.words.len and std.mem.startsWith(u8, word, term)) return true;
            const chars = std.unicode.utf8CountCodepoints(term) catch term.len;
            const most: usize = if (chars >= self.two_typos) 2 else if (chars >= self.one_typo) 1 else 0;
            if (most > 0 and within(term, word, most)) return true;
        }
        return false;
    }

    /// Whether no more than `most` letters are put in, left out, changed or swapped.
    fn within(a: []const u8, b: []const u8, most: usize) bool {
        const longest = 64;
        if (a.len > longest or b.len > longest or @max(a.len, b.len) - @min(a.len, b.len) > most * 4) return false;
        var x: [longest]u21 = undefined;
        var y: [longest]u21 = undefined;
        const m = letters(a, &x) orelse return false;
        const n = letters(b, &y) orelse return false;
        var rows: [3][longest + 1]usize = undefined;
        for (0..n + 1) |j| rows[0][j] = j;
        for (1..m + 1) |i| {
            const row = &rows[i % 3];
            const above = &rows[(i + 2) % 3];
            const before = &rows[(i + 1) % 3];
            row[0] = i;
            for (1..n + 1) |j| {
                row[j] = @min(above[j] + 1, row[j - 1] + 1, above[j - 1] + @intFromBool(x[i - 1] != y[j - 1]));
                if (i > 1 and j > 1 and x[i - 1] == y[j - 2] and x[i - 2] == y[j - 1]) row[j] = @min(row[j], before[j - 2] + 1);
            }
        }
        return rows[m % 3][n] <= most;
    }

    fn letters(text: []const u8, out: *[64]u21) ?usize {
        var all = (std.unicode.Utf8View.init(text) catch return null).iterator();
        var n: usize = 0;
        while (all.nextCodepoint()) |letter| : (n += 1) out[n] = letter;
        return n;
    }
};

/// Marks and cuts the texts of a document, however deep in it they are.
const Marker = struct {
    arena: Allocator,
    req: SearchReq,
    terms: Terms,

    /// `title:20` is `title`, cut to 20 words.
    fn cropName(asked: []const u8) []const u8 {
        const colon = std.mem.lastIndexOfScalar(u8, asked, ':') orelse return asked;
        _ = std.fmt.parseInt(usize, asked[colon + 1 ..], 10) catch return asked;
        return asked[0..colon];
    }

    fn covers(asked: []const u8, path: []const u8) bool {
        if (eql(u8, asked, "*") or eql(u8, asked, path)) return true;
        return path.len > asked.len and path[asked.len] == '.' and std.mem.startsWith(u8, path, asked);
    }

    fn value(self: *const Marker, path: []const u8, given: Value, depth: usize) Allocator.Error!Value {
        if (depth > search.document.max_depth) return given;
        switch (given) {
            .string => |text| {
                var made = text;
                for (self.req.attributes_to_crop) |asked| {
                    const name = cropName(asked);
                    if (!covers(name, path)) continue;
                    const length = if (name.len < asked.len) std.fmt.parseInt(usize, asked[name.len + 1 ..], 10) catch self.req.crop_length else self.req.crop_length;
                    made = try cropString(self.arena, made, self.terms, length, self.req.crop_marker);
                    break;
                }
                for (self.req.attributes_to_highlight) |asked| {
                    if (!covers(asked, path)) continue;
                    made = try highlightString(self.arena, made, self.terms, self.req.highlight_pre_tag, self.req.highlight_post_tag, null);
                    break;
                }
                return .{ .string = made };
            },
            .array => |items| {
                var made = std.json.Array.init(self.arena);
                for (items.items) |item| try made.append(try self.value(path, item, depth + 1));
                return .{ .array = made };
            },
            .object => |object| {
                var made: std.json.ObjectMap = .empty;
                var members = object.iterator();
                while (members.next()) |member| {
                    const inner = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, member.key_ptr.* });
                    try made.put(self.arena, member.key_ptr.*, try self.value(inner, member.value_ptr.*, depth + 1));
                }
                return .{ .object = made };
            },
            else => return given,
        }
    }
};

fn leastScore(call: *Call, given: ?f64) !f64 {
    if (given) |score| if (score >= 0 and score <= 1) return score;
    return refuse(call, error.InvalidParameter, "invalid_search_ranking_score_threshold", "Invalid value for `rankingScoreThreshold`: it is a number from `0.0` to `1.0`.", .{});
}

const SearchExecution = struct {
    /// How the index reads text.
    text: search.analysis.Config,
    /// For a search by vector: how near each hit is, in the order of the hits.
    nearness: ?[]const f64 = null,

    result: search.collection.Result,
    geo_point: ?[2]f64,
    declared: Declared,
    effective_q: []const u8,
    limit: usize,
    offset: usize,
    numbered: bool,
    page: usize,
    hits_per_page: usize,
    elapsed_ms: u64,

    fn scoreOf(self: *const SearchExecution, at: usize, hit: search.collection.Hit, req: SearchReq) f64 {
        if (self.nearness) |all| return all[at];
        return rankingScoreOf(hit.score, req.q.len > 0);
    }

    /// How many there are to page through: of one kind each when hits are made distinct.
    fn total(self: *const SearchExecution, req: SearchReq) usize {
        const distinct = req.distinct != null or self.declared.distinct_attribute != null;
        const found = if (distinct) self.result.found_groups else self.result.found;
        return @min(found, self.declared.pagination.maxTotalHits);
    }
};

fn executeSearch(call: *Call, uid: []const u8, req: SearchReq, override_limit: ?usize, override_offset: ?usize) !SearchExecution {
    const entry = call.enter(uid, .search, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    const exec = try executeSearchEntry(call, entry, uid, req, override_limit, override_offset);
    try call.countSearch(entry);
    return exec;
}

/// A search by vector, or by vector and words together.
fn executeVector(call: *Call, entry: *Entry, uid: []const u8, req: SearchReq, vector: []const f32, override_limit: ?usize, override_offset: ?usize) !SearchExecution {
    const started_ns = http.io.monotonicNs();
    const a = call.arena;
    const node = call.node;
    const dec = try declaredOf(a, entry);
    const filter = try searchFilterOf(call, req.filter, try tenantRuleFor(call, uid, entry.currentName()), dec);
    const field = try std.fmt.allocPrint(a, "_vectors.{s}", .{req.hybrid_embedder});
    const page = try Page.of(call, req, dec, override_limit, override_offset);
    const cutoff_ms: u64 = if (dec.search_cutoff_ms > 0) @min(dec.search_cutoff_ms, node.options.max_search_timeout_ms) else node.options.search_timeout_ms;
    var throttled = server.Call.ThrottledDeadline{ .deadline = .{ .at_ns = started_ns +| cutoff_ms *| std.time.ns_per_ms } };
    const deadline: ?search.query.Deadline = if (cutoff_ms > 0) .{ .context = &throttled, .expired = server.Call.ThrottledDeadline.expired } else null;

    var hits: std.ArrayList(search.collection.Hit) = .empty;
    var nearness: std.ArrayList(f64) = .empty;
    var found: usize = 0;
    var found_groups: usize = 0;
    const distinct = req.distinct orelse dec.distinct_attribute;
    const depth = page.toScore(call, req, dec);
    var partial = false;
    if (req.q.len > 0 or req.hybrid_ratio != null) {
        const res = entry.collection.hybridFind(a, req.q, field, vector, .{
            .query = .{
                .search = .{ .fields = if (isStar(req.attributes_to_search_on)) &.{} else req.attributes_to_search_on },
                .filter = filter,
                .limit = depth.limit,
                .offset = depth.offset,
                .group_by = distinct,
                .deadline = deadline,
            },
            .fusion = .{ .alpha = req.hybrid_ratio orelse 0.5 },
        }) catch |err| return vectorTrouble(call, err);
        for (res.hits) |hit| {
            try hits.append(a, .{ .document = hit.document, .score = std.mem.zeroes(search.segment.Score) });
            try nearness.append(a, hit.score);
        }
        found = res.found;
        found_groups = res.found_groups;
        partial = res.partial;
    } else {
        const res = entry.collection.vectorFind(a, field, vector, .{
            .filter = filter,
            .k = depth.limit,
            .offset = depth.offset,
            .group_by_fields = if (distinct) |name| &.{name} else &.{},
            .deadline = deadline,
        }) catch |err| return vectorTrouble(call, err);
        for (res.hits) |hit| {
            try hits.append(a, .{ .document = hit.document, .score = std.mem.zeroes(search.segment.Score) });
            try nearness.append(a, std.math.clamp(1.0 - @as(f64, hit.distance), 0.0, 1.0));
        }
        found = res.found;
        found_groups = res.found_groups;
        partial = res.partial;
    }
    if (req.least_score) |least| {
        var kept: usize = 0;
        for (hits.items, nearness.items) |hit, near| {
            if (near < least) continue;
            hits.items[kept] = hit;
            nearness.items[kept] = near;
            kept += 1;
        }
        found = kept;
        found_groups = kept;
        const from = @min(page.offset, kept);
        const to = @min(from +| page.limit, kept);
        hits.items = hits.items[from..to];
        nearness.items = nearness.items[from..to];
    }
    var facets: []const search.query.Facet = &.{};
    if (req.facets.len > 0) {
        // Nearness leaves no document out, so what is counted is all the filter passes.
        const counted = entry.collection.find(a, "", .{ .filter = filter, .facets = try facetsOf(call, req, dec), .limit = 0, .count = true, .deadline = deadline }) catch |err| return vectorTrouble(call, err);
        facets = counted.facets;
        partial = partial or counted.partial;
    }
    const elapsed_ns = http.io.monotonicNs() -| started_ns;
    node.metrics.searched(call.ctx.worker_id, elapsed_ns);
    return .{
        .text = entry.collection.schema.text,
        .nearness = nearness.items,
        .result = .{ .hits = hits.items, .found = found, .found_groups = found_groups, .found_exact = !partial, .facets = facets, .partial = partial },
        .geo_point = null,
        .declared = dec,
        .effective_q = req.q,
        .limit = page.limit,
        .offset = page.offset,
        .numbered = page.numbered,
        .page = page.page,
        .hits_per_page = page.hits_per_page,
        .elapsed_ms = elapsed_ns / std.time.ns_per_ms,
    };
}

fn vectorTrouble(call: *Call, err: anyerror) anyerror {
    if (err == error.OutOfMemory) return err;
    return refuse(call, error.InvalidParameter, "invalid_search_vector", "Vector search failed: {s}.", .{@errorName(err)});
}

/// Which of the hits are asked for.
const Page = struct {
    limit: usize,
    offset: usize,
    numbered: bool,
    page: usize,
    hits_per_page: usize,

    fn of(call: *Call, req: SearchReq, dec: Declared, override_limit: ?usize, override_offset: ?usize) !Page {
        const numbered = req.page != null or req.hits_per_page != null;
        const hpp = req.hits_per_page orelse 20;
        const page = req.page orelse 1;
        const raw_limit = override_limit orelse if (numbered) hpp else req.limit;
        const raw_offset = override_offset orelse if (numbered) (page -| 1) *| hpp else req.offset;
        // Past the last hit there is to see, there is nothing: not the last page again.
        const last = @min(call.node.options.max_offset, dec.pagination.maxTotalHits);
        const offset = @min(raw_offset, last);
        const limit = if (raw_offset > last) 0 else @min(raw_limit, call.node.options.max_limit, dec.pagination.maxTotalHits -| offset);
        return .{ .limit = limit, .offset = offset, .numbered = numbered, .page = page, .hits_per_page = hpp };
    }

    /// What to ask for: this page, or, when what scores too little is taken out afterwards,
    /// everything there is to see.
    fn toScore(self: Page, call: *Call, req: SearchReq, dec: Declared) struct { limit: usize, offset: usize } {
        if (req.least_score == null) return .{ .limit = self.limit, .offset = self.offset };
        return .{ .limit = @min(call.node.options.max_offset +| call.node.options.max_limit, dec.pagination.maxTotalHits), .offset = 0 };
    }
};

fn facetsOf(call: *Call, req: SearchReq, dec: Declared) ![]const search.query.FacetRequest {
    var facets: std.ArrayList(search.query.FacetRequest) = .empty;
    const limit = req.facet_values orelse dec.faceting.maxValuesPerFacet;
    for (req.facets) |name| {
        if (eql(u8, name, "*")) {
            for (dec.filterable_attributes) |one| {
                if (eql(u8, one, "_geo") or eql(u8, one, "*")) continue;
                try facets.append(call.arena, .{ .column = one, .limit = limit });
            }
        } else if (dec.isFilterable(name)) {
            try facets.append(call.arena, .{ .column = name, .limit = limit });
        } else return refuse(call, error.InvalidParameter, "invalid_search_facets", "Attribute `{s}` is not filterable, so it is no facet.", .{name});
    }
    return facets.items;
}

fn executeSearchEntry(call: *Call, entry: *Entry, uid: []const u8, req: SearchReq, override_limit: ?usize, override_offset: ?usize) !SearchExecution {
    if (req.vector) |vector| return executeVector(call, entry, uid, req, vector, override_limit, override_offset);
    const started_ns = http.io.monotonicNs();
    const tenant_filter = try tenantRuleFor(call, uid, entry.currentName());

    const dec = try declaredOf(call.arena, entry);

    const filter_expr = try searchFilterOf(call, req.filter, tenant_filter, dec);

    var sorts: std.ArrayList(search.query.SortBy) = .empty;
    var geo_point: ?[2]f64 = null;

    for (req.sort) |s| {
        if (parseGeoPointSort(s)) |gp| {
            if (!dec.isSortable("_geo")) return refuse(call, error.InvalidParameter, "invalid_search_sort", "Attribute `_geo` is not sortable.", .{});
            geo_point = .{ gp.lat, gp.lng };
            try sorts.append(call.arena, .{ .distance = .{ .column = "_geo", .from = .{ gp.lat, gp.lng }, .descending = gp.descending } });
        } else if (std.mem.lastIndexOfScalar(u8, s, ':')) |colon| {
            const fname = s[0..colon];
            const dir = s[colon + 1 ..];
            if (!dec.isSortable(fname)) return refuse(call, error.InvalidParameter, "invalid_search_sort", "Attribute `{s}` is not sortable.", .{fname});
            const desc = eql(u8, dir, "desc");
            if (!desc and !eql(u8, dir, "asc")) return refuse(call, error.InvalidParameter, "invalid_search_sort", "Invalid sort direction `{s}`.", .{dir});
            try sorts.append(call.arena, .{ .column = .{ .name = fname, .descending = desc } });
        } else {
            return refuse(call, error.InvalidParameter, "invalid_search_sort", "Invalid sort syntax `{s}`.", .{s});
        }
    }
    const asked_sorts = try call.arena.dupe(search.query.SortBy, sorts.items);
    sorts.clearRetainingCapacity();
    try orderBy(call.arena, &sorts, dec.ranking_rules, asked_sorts, req.q.len > 0);

    const facets = try facetsOf(call, req, dec);

    // Searchable fields restriction (`attributesToSearchOn`).
    var search_fields: []const []const u8 = &.{};
    if (!isStar(req.attributes_to_search_on)) {
        search_fields = req.attributes_to_search_on;
    }

    if (req.q.len > 4096) return refuse(call, error.InvalidParameter, "invalid_search_q", "Parameter `q` exceeds maximum length of 4096 bytes.", .{});
    const page = try Page.of(call, req, dec, override_limit, override_offset);

    const effective_q = try stripStopWords(call.arena, req.q, dec.stop_words);
    const text_config = entry.collection.schema.text;
    const syn_ctx = try SynonymLookup.init(call.arena, text_config, dec.synonyms);

    // None in the attributes that are to be found as they are written.
    var typos_by_field: []const u8 = &.{};
    var typos_allowed: u8 = if (dec.typo_tolerance.enabled) 2 else 0;
    if (typos_allowed > 0 and dec.typo_tolerance.disableOnWords.len > 0 and effective_q.len > 0) {
        var q_it = std.mem.tokenizeAny(u8, effective_q, " \t\r\n,.;:!?");
        outer_dw: while (q_it.next()) |qw| {
            for (dec.typo_tolerance.disableOnWords) |dw| {
                if (std.ascii.eqlIgnoreCase(qw, dw)) {
                    typos_allowed = 0;
                    break :outer_dw;
                }
            }
        }
    }
    if (typos_allowed > 0 and dec.typo_tolerance.disableOnAttributes.len > 0) {
        const active_fields = if (search_fields.len > 0) search_fields else entry.collection.schema.fields;
        const each = try call.arena.alloc(u8, @min(active_fields.len, search.segment.max_search_fields));
        for (each, active_fields[0..each.len]) |*slot, name| slot.* = if (containsAttr(dec.typo_tolerance.disableOnAttributes, name)) 0 else typos_allowed;
        typos_by_field = each;
    }

    const depth = page.toScore(call, req, dec);
    var opts: search.query.Options = .{
        .search = .{
            .fields = search_fields,
            .prefix = true,
            .typos = typos_allowed,
            .min_len_one_typo = dec.typo_tolerance.minWordSizeForTypos.oneTypo,
            .min_len_two_typos = dec.typo_tolerance.minWordSizeForTypos.twoTypos,
            .drop_words = !eql(u8, req.matching_strategy, "all"),
            .bm25 = eql(u8, req.matching_strategy, "frequency"),
            .rules = matchRules(dec.ranking_rules),
            .drop_any = !eql(u8, req.matching_strategy, "last"),
            .field_typos = typos_by_field,
            .synonyms = if (syn_ctx.entries.len > 0) .{ .context = &syn_ctx, .of = SynonymLookup.of } else null,
        },
        .alternatives = if (dec.synonyms.len > 0 and effective_q.len > 0) try SynonymLookup.variants(call.arena, text_config, dec.synonyms, effective_q) else &.{},
        .filter = filter_expr,
        .sort = sorts.items,
        .facets = facets,
        .group_by = req.distinct orelse dec.distinct_attribute,
        .group_limit = 1,
        .offset = depth.offset,
        .limit = depth.limit,
        .count = true,
        // The answer tells of no more. Queries that are merged add up what each found.
        .count_up_to = if (override_limit == null and req.least_score == null) dec.pagination.maxTotalHits else std.math.maxInt(usize),
    };

    const cutoff_ms: u64 = if (dec.search_cutoff_ms > 0)
        @min(dec.search_cutoff_ms, call.node.options.max_search_timeout_ms)
    else
        call.node.options.search_timeout_ms;
    var throttled = server.Call.ThrottledDeadline{
        .deadline = .{ .at_ns = started_ns +| cutoff_ms *| std.time.ns_per_ms },
    };
    if (cutoff_ms > 0) {
        opts.deadline = .{ .context = &throttled, .expired = server.Call.ThrottledDeadline.expired };
    }

    var res = entry.collection.find(call.arena, effective_q, opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownColumn => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Unknown filter or sort attribute.", .{}),
        error.WrongType => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Filter value has wrong type for attribute.", .{}),
        else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Search failed: {s}.", .{@errorName(err)}),
    };

    if (req.least_score) |least| {
        const kept = try call.arena.dupe(search.collection.Hit, res.hits);
        var count: usize = 0;
        for (res.hits) |hit| {
            if (rankingScoreOf(hit.score, req.q.len > 0) < least) continue;
            kept[count] = hit;
            count += 1;
        }
        res.found = count;
        res.found_groups = count;
        const from = @min(page.offset, count);
        res.hits = kept[from..@min(from +| page.limit, count)];
    }

    const elapsed_ns = http.io.monotonicNs() -| started_ns;
    call.node.metrics.searched(call.ctx.worker_id, elapsed_ns);
    return .{
        .text = text_config,
        .result = res,
        .geo_point = geo_point,
        .declared = dec,
        .effective_q = effective_q,
        .limit = page.limit,
        .offset = page.offset,
        .numbered = page.numbered,
        .page = page.page,
        .hits_per_page = page.hits_per_page,
        .elapsed_ms = elapsed_ns / std.time.ns_per_ms,
    };
}

fn containsAttr(list: []const []const u8, name: []const u8) bool {
    for (list) |a| {
        if (eql(u8, a, "*") or eql(u8, a, name)) return true;
    }
    return false;
}

fn highlightString(arena: Allocator, text: []const u8, terms: Terms, pre: []const u8, post: []const u8, positions: ?*std.ArrayList([2]usize)) Allocator.Error![]const u8 {
    if (terms.words.len == 0 or text.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var buf: [search.analysis.max_token_len]u8 = undefined;
    var words = search.analysis.Tokenizer.init(text, terms.config);
    var done: usize = 0;
    // Tokens may lie over one another, as pairs of characters do: those are marked as one.
    var mark: ?[2]usize = null;
    while (true) {
        const word = words.next(&buf);
        if (word) |it| {
            if (!terms.has(it.text)) continue;
            if (mark) |*open| if (it.start < open[1]) {
                open[1] = @max(open[1], it.end);
                continue;
            };
        }
        if (mark) |span| {
            if (positions) |all| try all.append(arena, .{ span[0], span[1] - span[0] });
            try out.appendSlice(arena, text[done..span[0]]);
            try out.appendSlice(arena, pre);
            try out.appendSlice(arena, text[span[0]..span[1]]);
            try out.appendSlice(arena, post);
            done = span[1];
        }
        mark = if (word) |it| .{ it.start, it.end } else break;
    }
    try out.appendSlice(arena, text[done..]);
    return out.items;
}

/// Fast zero-DOM extraction of `_geo` coordinates (`{"lat":f,"lng":f}` or `[f,f]`) from raw JSON.
fn extractGeoFast(raw: []const u8) ?[2]f64 {
    const marker = std.mem.indexOf(u8, raw, "\"_geo\"") orelse return null;
    var i = marker + 6;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\n' or raw[i] == '\r')) i += 1;
    if (i >= raw.len or raw[i] != ':') return null;
    i += 1;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\n' or raw[i] == '\r')) i += 1;
    if (i >= raw.len) return null;
    const parseNum = struct {
        fn next(s: []const u8, pos: *usize) ?f64 {
            while (pos.* < s.len and (s[pos.*] == ' ' or s[pos.*] == '\t' or s[pos.*] == '\n' or s[pos.*] == '\r')) pos.* += 1;
            const start = pos.*;
            while (pos.* < s.len) {
                const c = s[pos.*];
                if ((c >= '0' and c <= '9') or c == '-' or c == '+' or c == '.' or c == 'e' or c == 'E') {
                    pos.* += 1;
                } else break;
            }
            if (pos.* == start) return null;
            return std.fmt.parseFloat(f64, s[start..pos.*]) catch null;
        }
    }.next;
    if (raw[i] == '[') {
        i += 1;
        const lat = parseNum(raw, &i) orelse return null;
        while (i < raw.len and raw[i] != ',') i += 1;
        if (i >= raw.len) return null;
        i += 1;
        const lng = parseNum(raw, &i) orelse return null;
        return .{ lat, lng };
    }
    if (raw[i] == '{') {
        const close = std.mem.indexOfScalarPos(u8, raw, i, '}') orelse return null;
        const sub = raw[i..close];
        const lat_k = std.mem.indexOf(u8, sub, "\"lat\"") orelse return null;
        const lng_k = std.mem.indexOf(u8, sub, "\"lng\"") orelse return null;
        var p_lat = lat_k + 5;
        while (p_lat < sub.len and sub[p_lat] != ':') p_lat += 1;
        if (p_lat >= sub.len) return null;
        p_lat += 1;
        const lat = parseNum(sub, &p_lat) orelse return null;
        var p_lng = lng_k + 5;
        while (p_lng < sub.len and sub[p_lng] != ':') p_lng += 1;
        if (p_lng >= sub.len) return null;
        p_lng += 1;
        const lng = parseNum(sub, &p_lng) orelse return null;
        return .{ lat, lng };
    }
    return null;
}

fn cropString(arena: Allocator, text: []const u8, terms: Terms, crop_len: usize, marker: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0 or crop_len == 0) return text;
    const WordSpan = struct { start: usize, end: usize };
    var words: std.ArrayList(WordSpan) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
        if (i >= text.len) break;
        const start = i;
        while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {}
        try words.append(arena, .{ .start = start, .end = i });
    }
    if (words.items.len <= crop_len) return text;

    var center: usize = 0;
    var buf: [search.analysis.max_token_len]u8 = undefined;
    find: for (words.items, 0..) |ws, wi| {
        var parts = search.analysis.Tokenizer.init(text[ws.start..ws.end], terms.config);
        while (parts.next(&buf)) |part| if (terms.has(part.text)) {
            center = wi;
            break :find;
        };
    }
    const half = crop_len / 2;
    var win_start = center -| half;
    const win_end = @min(words.items.len, win_start + crop_len);
    if (win_end - win_start < crop_len and win_end >= crop_len) {
        win_start = win_end - crop_len;
    }
    var out: std.ArrayList(u8) = .empty;
    if (win_start > 0 and marker.len > 0) try out.appendSlice(arena, marker);
    try out.appendSlice(arena, text[words.items[win_start].start..words.items[win_end - 1].end]);
    if (win_end < words.items.len and marker.len > 0) try out.appendSlice(arena, marker);
    return out.items;
}

fn writeHit(call: *Call, out: *std.ArrayList(u8), hit: search.collection.Hit, req: SearchReq, exec: SearchExecution, terms: Terms, at: usize, fed_meta: ?struct { index_uid: []const u8, pos: usize, score: f64 }) !void {
    const a = call.arena;
    const use_disp = !isStar(exec.declared.displayed_attributes);
    const use_ret = !isStar(req.attributes_to_retrieve);
    // Zero-copy fast path when no projection, highlight, score, or federation metadata is needed.
    if (!use_disp and !use_ret and !req.show_ranking_score and
        req.attributes_to_highlight.len == 0 and req.attributes_to_crop.len == 0 and
        !req.show_matches_position and fed_meta == null and
        (req.retrieve_vectors or std.mem.indexOf(u8, hit.document, "\"_vectors\"") == null))
    {
        if (exec.geo_point) |gp| {
            if (extractGeoFast(hit.document)) |doc_pt| {
                const trimmed = std.mem.trimEnd(u8, hit.document, " \t\r\n");
                if (trimmed.len >= 2 and trimmed[trimmed.len - 1] == '}') {
                    const dist = haversineMeters(gp[0], gp[1], doc_pt[0], doc_pt[1]);
                    try out.appendSlice(a, trimmed[0 .. trimmed.len - 1]);
                    try out.print(a, ",\"_geoDistance\":{d}}}", .{dist});
                    return;
                }
            }
        } else {
            try out.appendSlice(a, hit.document);
            return;
        }
    }

    const parsed = std.json.parseFromSliceLeaky(Value, a, hit.document, .{}) catch {
        try out.appendSlice(a, hit.document);
        return;
    };
    if (parsed != .object) {
        try out.appendSlice(a, hit.document);
        return;
    }

    // What the index lets anyone see, and of that what was asked for.
    var shown = if (use_disp) try search.document.shaped(a, parsed.object, "", exec.declared.displayed_attributes, &.{}) else parsed.object;
    if (!req.retrieve_vectors) shown = try search.document.shaped(a, shown, "", &.{}, &.{"_vectors"});
    var obj = if (use_ret) try search.document.shaped(a, shown, "", req.attributes_to_retrieve, &.{}) else try shown.clone(a);

    if (exec.geo_point) |gp| {
        if (extractGeo(parsed.object)) |doc_pt| {
            try obj.put(a, "_geoDistance", .{ .integer = haversineMeters(gp[0], gp[1], doc_pt[0], doc_pt[1]) });
        }
    }
    if (req.show_ranking_score) {
        try obj.put(a, "_rankingScore", .{ .float = exec.scoreOf(at, hit, req) });
    }
    if (req.attributes_to_highlight.len > 0 or req.attributes_to_crop.len > 0) {
        // What is marked or cut is in it, asked for or not.
        var wanted: std.ArrayList([]const u8) = .empty;
        if (use_ret) {
            try wanted.appendSlice(a, req.attributes_to_retrieve);
            for (req.attributes_to_highlight) |name| if (!eql(u8, name, "*")) try wanted.append(a, name);
            for (req.attributes_to_crop) |name| if (!eql(u8, name, "*")) try wanted.append(a, Marker.cropName(name));
        }
        const of = if (use_ret) try search.document.shaped(a, shown, "", wanted.items, &.{}) else shown;
        const marker = Marker{ .arena = a, .req = req, .terms = terms };
        var formatted: std.json.ObjectMap = .empty;
        var fit = of.iterator();
        while (fit.next()) |kv| {
            if (std.mem.startsWith(u8, kv.key_ptr.*, "_")) continue;
            try formatted.put(a, kv.key_ptr.*, try marker.value(kv.key_ptr.*, kv.value_ptr.*, 0));
        }
        try obj.put(a, "_formatted", .{ .object = formatted });
    }
    if (req.show_matches_position) {
        var matches: std.json.ObjectMap = .empty;
        var mit = shown.iterator();
        while (mit.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            var pos_list: std.ArrayList([2]usize) = .empty;
            _ = try highlightString(a, kv.value_ptr.string, terms, "", "", &pos_list);
            if (pos_list.items.len > 0) {
                var arr = std.json.Array.init(a);
                for (pos_list.items) |p| {
                    var entry_map: std.json.ObjectMap = .empty;
                    try entry_map.put(a, "start", .{ .integer = @intCast(p[0]) });
                    try entry_map.put(a, "length", .{ .integer = @intCast(p[1]) });
                    try arr.append(.{ .object = entry_map });
                }
                try matches.put(a, kv.key_ptr.*, .{ .array = arr });
            }
        }
        try obj.put(a, "_matchesPosition", .{ .object = matches });
    }
    if (fed_meta) |fm| {
        var fobj: std.json.ObjectMap = .empty;
        try fobj.put(a, "indexUid", .{ .string = fm.index_uid });
        try fobj.put(a, "queriesPosition", .{ .integer = @intCast(fm.pos) });
        try fobj.put(a, "weightedRankingScore", .{ .float = fm.score });
        try obj.put(a, "_federation", .{ .object = fobj });
    }

    const rendered = try std.json.Stringify.valueAlloc(a, Value{ .object = obj }, .{});
    try out.appendSlice(a, rendered);
}

fn writeSearchResponse(call: *Call, out: *std.ArrayList(u8), index_uid: ?[]const u8, req: SearchReq, exec: SearchExecution) !void {
    const a = call.arena;
    const need_terms = req.attributes_to_highlight.len > 0 or req.attributes_to_crop.len > 0 or req.show_matches_position;
    const terms: Terms = if (need_terms) try Terms.of(a, exec) else .{};
    try out.appendSlice(a, "{");
    if (index_uid) |u| {
        try out.appendSlice(a, "\"indexUid\":");
        try server.appendJsonString(a, out, u);
        try out.append(a, ',');
    }
    try out.appendSlice(a, "\"hits\":[");
    for (exec.result.hits, 0..) |hit, i| {
        if (i > 0) try out.append(a, ',');
        try writeHit(call, out, hit, req, exec, terms, i, null);
    }
    try out.appendSlice(a, "],\"query\":");
    try server.appendJsonString(a, out, req.q);
    try out.appendSlice(a, ",\"processingTimeMs\":");
    try server.appendU64(a, out, exec.elapsed_ms);
    if (exec.numbered) {
        const total = exec.total(req);
        const total_pages = if (exec.hits_per_page == 0) 0 else (total + exec.hits_per_page - 1) / exec.hits_per_page;
        try out.appendSlice(a, ",\"hitsPerPage\":");
        try server.appendU64(a, out, exec.hits_per_page);
        try out.appendSlice(a, ",\"page\":");
        try server.appendU64(a, out, exec.page);
        try out.appendSlice(a, ",\"totalPages\":");
        try server.appendU64(a, out, total_pages);
        try out.appendSlice(a, ",\"totalHits\":");
        try server.appendU64(a, out, total);
    } else {
        try out.appendSlice(a, ",\"limit\":");
        try server.appendU64(a, out, exec.limit);
        try out.appendSlice(a, ",\"offset\":");
        try server.appendU64(a, out, exec.offset);
        try out.appendSlice(a, ",\"estimatedTotalHits\":");
        try server.appendU64(a, out, exec.total(req));
    }
    if (exec.nearness != null) try out.print(a, ",\"semanticHitCount\":{d}", .{exec.result.hits.len});
    if (req.facets.len > 0) {
        try out.appendSlice(a, ",\"facetDistribution\":{");
        for (exec.result.facets, 0..) |facet, fi| {
            if (fi > 0) try out.append(a, ',');
            try server.appendJsonString(a, out, facet.column);
            try out.appendSlice(a, ":{");
            const yes_or_no = exec.declared.discoveredKind(facet.column) == .bool;
            for (facet.values, 0..) |fv, vi| {
                if (vi > 0) try out.append(a, ',');
                if (yes_or_no and fv.value == .int) {
                    try out.appendSlice(a, if (fv.value.int == 0) "\"false\"" else "\"true\"");
                } else switch (fv.value) {
                    .keyword => |s| try server.appendJsonString(a, out, s),
                    .int => |n| try out.print(a, "\"{d}\"", .{n}),
                    .float => |f| try out.print(a, "\"{d}\"", .{f}),
                }
                try out.append(a, ':');
                try server.appendU64(a, out, fv.count);
            }
            try out.append(a, '}');
        }
        try out.appendSlice(a, "},\"facetStats\":{");
        var first_stat = true;
        for (exec.result.facets) |facet| {
            if (facet.stats) |st| {
                if (st.count == 0 or exec.declared.discoveredKind(facet.column) == .bool) continue;
                if (!first_stat) try out.append(a, ',');
                first_stat = false;
                try server.appendJsonString(a, out, facet.column);
                try out.print(a, ":{{\"min\":{d},\"max\":{d}}}", .{ st.min, st.max });
            }
        }
        try out.append(a, '}');
    }
    try out.append(a, '}');
}

fn searchOne(call: *Call, uid: []const u8) !void {
    const node = call.node;
    const use_cache = node.options.cache_bytes > 0;
    const entry = call.enter(uid, .search, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();
    var generation: u64 = 0;
    var question: []const u8 = "";
    var hash: u64 = 0;
    if (use_cache) {
        generation = entry.generation.load(.monotonic);
        const asked_for = if (call.req.method == .POST) call.req.body else call.req.target[call.req.path.len..];
        const narrowed: []const u8 = if (call.scope) |scope| scope.embedded else "";
        question = try std.fmt.allocPrint(call.arena, "meili\x00{s}\x00{s}", .{ narrowed, asked_for });
        hash = std.hash.Wyhash.hash(@backingInt(call.req.method), question);
        if (try entry.cache.getInto(node.io, call.res.gpa, &call.res.body, hash, question, generation)) {
            node.metrics.recordCacheHit(call.ctx.worker_id);
            return call.countSearch(entry);
        }
    }
    const req = if (call.req.method == .GET) try parseSearchReqFromQuery(call) else blk: {
        if (call.req.body.len == 0) break :blk SearchReq{};
        if (try parseSearchReqFast(call.arena, call.req.body)) |fast| break :blk fast;
        const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
            return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON search body.", .{});
        };
        if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Search body must be a JSON object.", .{});
        break :blk try parseSearchReq(call, parsed.object);
    };
    const exec = try executeSearchEntry(call, entry, uid, req, null, null);
    var body_est: usize = 160;
    for (exec.result.hits) |hit| body_est += hit.document.len + 32;
    try call.res.body.ensureUnusedCapacity(call.res.gpa, body_est);
    try writeSearchResponse(call, &call.res.body, null, req, exec);
    if (use_cache and !exec.result.partial) entry.cache.put(node, hash, question, generation, call.res.body.items);
    try call.countSearch(entry);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn facetSearch(call: *Call, uid: []const u8) !void {
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
    const facet_name = if (parsed.object.get("facetName")) |v| (if (v == .string) v.string else "") else "";
    if (facet_name.len == 0) return refuse(call, error.InvalidParameter, "missing_facet_name", "Parameter `facetName` is required.", .{});
    const facet_q = if (parsed.object.get("facetQuery")) |v| (if (v == .string) v.string else "") else "";

    var req = try parseSearchReq(call, parsed.object);
    const facet_arr = [_][]const u8{facet_name};
    req.facets = &facet_arr;
    req.limit = 0;
    // The one looked for may be far down the list: they are cut after they are told apart.
    req.facet_values = 100_000;
    const exec = try executeSearch(call, uid, req, 0, 0);
    const yes_or_no = exec.declared.discoveredKind(facet_name) == .bool;
    var written: usize = 0;

    try server.text(call.res, "{\"facetHits\":[");
    var first = true;
    for (exec.result.facets) |facet| {
        if (!eql(u8, facet.column, facet_name)) continue;
        for (facet.values) |fv| {
            const label = switch (fv.value) {
                .keyword => |s| s,
                .int => |n| if (yes_or_no) (if (n == 0) "false" else "true") else try std.fmt.allocPrint(call.arena, "{d}", .{n}),
                .float => |f| try std.fmt.allocPrint(call.arena, "{d}", .{f}),
            };
            if (facet_q.len > 0 and !containsIgnoreCase(label, facet_q)) continue;
            if (written == exec.declared.faceting.maxValuesPerFacet) break;
            written += 1;
            if (!first) try server.text(call.res, ",");
            first = false;
            try server.text(call.res, "{\"value\":");
            try server.string(call.res, label);
            try server.print(call.res, ",\"count\":{d}}}", .{fv.count});
        }
    }
    try server.text(call.res, "],\"facetQuery\":");
    try server.string(call.res, facet_q);
    try server.print(call.res, ",\"processingTimeMs\":{d}}}", .{exec.elapsed_ms});
}

fn createDump(call: *Call) !void {
    return copyIndexes(call, "dump", "dumpCreation");
}

fn createSnapshot(call: *Call) !void {
    return copyIndexes(call, "snapshot", "snapshotCreation");
}

fn refuseCopy(call: *Call) anyerror {
    return refuse(call, error.Forbidden, "invalid_api_key", "Only the master key makes dumps and snapshots.", .{});
}

/// Snapshots every index of the namespace under `.snapshots/<namespace>/<uid>/<index>`, each
/// with its settings, and records the task. The task has failed if any index is not in it,
/// and nothing of it is left then. `zig-search restore` puts an index back while the node is
/// stopped. Keys and tasks are the node's, and are not in it.
///
/// Only the node's own key makes one, as with the other two APIs. No limit of a namespace
/// takes them in, so whoever could make them could fill the drive that all namespaces share;
/// and they are of use only to who can reach the data directory.
fn copyIndexes(call: *Call, prefix: []const u8, kind: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const node = call.node;
    const io = node.io;
    const now_s = nowSeconds(node);
    const ns_name = blk: {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        const access = try call.accessLocked(null);
        if (!access.root) return refuseCopy(call);
        if (!node.namespaces.contains(access.namespace)) return error.NotFound;
        break :blk try call.arena.dupe(u8, access.namespace);
    };
    const seq = node.aside_seq.fetchAdd(1, .monotonic) + 1;
    const uid = try std.fmt.allocPrint(call.arena, "{s}-{d}-{d}", .{ prefix, Io.Timestamp.now(io, .real).toMilliseconds(), seq });
    const path = try std.fmt.allocPrint(call.arena, server.snapshots_dir ++ "/{s}/{s}", .{ ns_name, uid });
    const details = try std.fmt.allocPrint(call.arena, "{{\"{s}Uid\":\"{s}\",\"path\":\"{s}\"}}", .{ prefix, uid, path });
    var failed: ?TaskError = null;
    copyIndexesTo(call, ns_name, path) catch |err| {
        if (err == error.OutOfMemory) return err;
        node.dir.deleteTree(io, path) catch {};
        failed = .{
            .code = "internal",
            .message = try std.fmt.allocPrint(call.arena, "{s}", .{call.detail orelse @errorName(err)}),
            .err_type = "internal",
        };
        call.detail = null;
    };
    const task_uid = try recordNsTask(call, null, kind, details, now_s, started_ns, failed);
    return writeEnqueuedTask(call, task_uid, null, kind, now_s);
}

fn copyIndexesTo(call: *Call, ns_name: []const u8, path: []const u8) !void {
    const node = call.node;
    const io = node.io;
    var held: std.ArrayList(*Entry) = .empty;
    defer for (held.items) |entry| entry.release();
    const life = life: {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        try call.notForgotten();
        const namespace = node.namespaces.get(ns_name) orelse return error.NotFound;
        if (namespace.damaged.count() > 0) {
            var names = namespace.damaged.keyIterator();
            return refuse(call, error.Unavailable, "internal", "Index `{s}` could not be opened, so it cannot be copied.", .{names.next().?.*});
        }
        try held.ensureTotalCapacity(call.arena, namespace.collections.count());
        var entries = namespace.collections.valueIterator();
        while (entries.next()) |slot| {
            _ = slot.*.refs.fetchAdd(1, .acq_rel);
            held.appendAssumeCapacity(slot.*);
        }
        break :life namespace.life.retain();
    };
    defer life.release(node.gpa);
    // Dropped with its namespace, or, if that was gone before it was made, here.
    defer if (life.dropped.load(.seq_cst)) node.takeBack(path);
    // There even when the namespace has no index in it.
    try node.dir.createDirPath(io, path);
    for (held.items) |entry| {
        call.lockWriter(entry) catch |err| switch (err) {
            // Deleted since they were listed.
            error.NotFound => continue,
            else => return err,
        };
        defer entry.writer.unlock(io);
        const to = try std.fmt.allocPrint(call.arena, "{s}/{s}", .{ path, entry.currentName() });
        _ = try search.snapshot.create(call.arena, io, &entry.collection, node.dir, to);
    }
}

/// Whether whoever asks may know of a task: what it says is of its index.
fn seesTask(access: server.Access, task: *const Task) bool {
    if (task.index_uid) |uid| return server.allows(access.collections, uid);
    return access.role == .admin or server.allows(access.collections, "*");
}

fn batchesRoute(call: *Call, rest: []const []const u8) !void {
    if (call.req.method != .GET) return error.MethodNotAllowed;
    const node = call.node;
    node.lock.lockSharedUncancelable(node.io);
    defer node.lock.unlockShared(node.io);
    const access = try call.accessLocked(null);
    const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
    const extras = namespace.meili;
    if (rest.len == 1) {
        const wanted = std.fmt.parseInt(u64, rest[0], 10) catch return refuse(call, error.InvalidParameter, "invalid_batch_uid", "Invalid batch uid.", .{});
        if (extras) |ex| {
            ex.mutex.lockUncancelable(node.io);
            defer ex.mutex.unlock(node.io);
            for (ex.tasks.items) |t| {
                if (t.uid == wanted and seesTask(access, &t) and !eql(u8, t.status, "enqueued")) {
                    const dur_ms = t.duration_ns / std.time.ns_per_ms;
                    return server.print(call.res, "{{\"uid\":{d},\"details\":{s},\"stats\":{{\"totalNbTasks\":1,\"status\":{{\"{s}\":1}},\"types\":{{\"{s}\":1}}}},\"duration\":\"PT{d}.{d:0>3}S\"}}", .{
                        t.uid, t.details_json, t.status, t.kind, dur_ms / 1000, dur_ms % 1000,
                    });
                }
            }
        }
        return refuse(call, error.NotFound, "batch_not_found", "Batch `{d}` not found.", .{wanted});
    }
    if (rest.len > 1) return error.NotFound;
    const limit = paramUsize(call, "limit", 20);
    try server.text(call.res, "{\"results\":[");
    var count: usize = 0;
    var total: usize = 0;
    if (extras) |ex| {
        ex.mutex.lockUncancelable(node.io);
        defer ex.mutex.unlock(node.io);
        var idx = ex.tasks.items.len;
        while (idx > 0) {
            idx -= 1;
            const t = ex.tasks.items[idx];
            // One that waits is in no batch yet.
            if (!seesTask(access, &t) or eql(u8, t.status, "enqueued")) continue;
            total += 1;
            if (count >= limit) continue;
            if (count > 0) try server.text(call.res, ",");
            const dur_ms = t.duration_ns / std.time.ns_per_ms;
            try server.print(call.res, "{{\"uid\":{d},\"details\":{s},\"stats\":{{\"totalNbTasks\":1,\"status\":{{\"{s}\":1}},\"types\":{{\"{s}\":1}}}},\"duration\":\"PT{d}.{d:0>3}S\"}}", .{
                t.uid, t.details_json, t.status, t.kind, dur_ms / 1000, dur_ms % 1000,
            });
            count += 1;
        }
    }
    return server.print(call.res, "],\"total\":{d},\"limit\":{d},\"from\":null,\"next\":null}}", .{ total, limit });
}

fn similarSearch(call: *Call, uid: []const u8) !void {
    const started_ns = http.io.monotonicNs();
    const entry = call.enter(uid, .search, null) catch |err| return noIndex(call, uid, err);
    defer entry.release();

    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON body.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
    const id_val = parsed.object.get("id") orelse return refuse(call, error.InvalidParameter, "missing_document_id", "Parameter `id` is required.", .{});
    const doc_id: []const u8 = switch (id_val) {
        .string => |s| s,
        .integer => |n| try std.fmt.allocPrint(call.arena, "{d}", .{n}),
        else => return refuse(call, error.InvalidParameter, "invalid_similar_id", "Parameter `id` must be a string or integer.", .{}),
    };
    const embedder: []const u8 = if (parsed.object.get("embedder")) |v| (if (v == .string and v.string.len > 0) v.string else "default") else "default";
    const limit: usize = if (parsed.object.get("limit")) |v| (if (v == .integer and v.integer >= 0) @min(@as(usize, @intCast(v.integer)), call.node.options.max_limit) else 20) else 20;
    const offset: usize = if (parsed.object.get("offset")) |v| (if (v == .integer and v.integer >= 0) @min(@as(usize, @intCast(v.integer)), call.node.options.max_offset) else 0) else 0;

    const target_json = (try entry.collection.get(call.arena, doc_id)) orelse {
        return refuse(call, error.NotFound, "document_not_found", "Document `{s}` not found.", .{doc_id});
    };
    const target_val = std.json.parseFromSliceLeaky(Value, call.arena, target_json, .{}) catch return error.InvalidBody;
    if (target_val != .object) return error.InvalidBody;

    // Extract vector from `_vectors.<embedder>` (Meilisearch standard) or direct vector field.
    var vec_arr: ?std.json.Array = null;
    if (target_val.object.get("_vectors")) |vecs_obj| {
        if (vecs_obj == .object) {
            if (vecs_obj.object.get(embedder)) |ev| {
                if (ev == .array) vec_arr = ev.array;
            }
        }
    }
    if (vec_arr == null) {
        if (target_val.object.get(embedder)) |ev| {
            if (ev == .array) vec_arr = ev.array;
        }
    }
    const raw_arr = vec_arr orelse return refuse(call, error.InvalidParameter, "invalid_similar_embedder", "Document `{s}` has no vector for embedder `{s}`.", .{ doc_id, embedder });
    const qvec = try call.arena.alloc(f32, raw_arr.items.len);
    for (raw_arr.items, qvec) |item, *slot| {
        slot.* = switch (item) {
            .float => |f| @floatCast(f),
            .integer => |n| @floatFromInt(n),
            else => return refuse(call, error.InvalidParameter, "invalid_vector", "Vector elements must be numbers.", .{}),
        };
    }

    const dec = try declaredOf(call.arena, entry);
    var filter_buf: std.ArrayList(u8) = .empty;
    if (parsed.object.get("filter")) |fv| try buildFilterExpr(call, &filter_buf, fv, dec);
    const filter_expr: ?search.filter.Expr = if (filter_buf.items.len > 0)
        search.filter.parse(call.arena, filter_buf.items, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse(call, error.InvalidParameter, "invalid_search_filter", "Invalid filter expression.", .{}),
        }
    else
        null;

    const vfield = try std.fmt.allocPrint(call.arena, "_vectors.{s}", .{embedder});
    const resolved_field: []const u8 = blk: {
        for (entry.collection.schema.vectors) |vs| {
            if (eql(u8, vs.name, vfield)) break :blk vfield;
            if (eql(u8, vs.name, embedder)) break :blk embedder;
        }
        if (entry.collection.schema.vectors.len > 0) break :blk entry.collection.schema.vectors[0].name;
        return refuse(call, error.InvalidParameter, "invalid_similar_embedder", "No vector field configured for embedder `{s}`.", .{embedder});
    };

    const vres = try entry.collection.vectorFind(call.arena, resolved_field, qvec, .{
        .filter = filter_expr,
        .k = offset +| limit +| 1,
        .offset = 0,
    });
    const elapsed_ms = (http.io.monotonicNs() -| started_ns) / std.time.ns_per_ms;

    try server.text(call.res, "{\"hits\":[");
    var emitted: usize = 0;
    var skipped: usize = 0;
    var total_other: usize = 0;
    const shape = try parseSearchReq(call, parsed.object);
    const exec = SearchExecution{
        .text = entry.collection.schema.text,
        .result = .{ .hits = &.{}, .found = 0, .found_exact = true },
        .geo_point = null,
        .declared = dec,
        .effective_q = "",
        .limit = limit,
        .offset = offset,
        .numbered = false,
        .page = 1,
        .hits_per_page = limit,
        .elapsed_ms = elapsed_ms,
        .nearness = blk: {
            const all = try call.arena.alloc(f64, vres.hits.len);
            for (all, vres.hits) |*slot, hit| slot.* = std.math.clamp(1.0 - @as(f64, hit.distance), 0.0, 1.0);
            break :blk all;
        },
    };
    for (vres.hits, 0..) |hit, at| {
        const hid = (try search.document.idOf(call.arena, entry.collection.schema, hit.document)) orelse "";
        if (eql(u8, hid, doc_id)) continue;
        total_other += 1;
        if (skipped < offset) {
            skipped += 1;
            continue;
        }
        if (emitted >= limit) continue;
        if (emitted > 0) try server.text(call.res, ",");
        try writeHit(call, &call.res.body, .{ .document = hit.document, .score = std.mem.zeroes(search.segment.Score) }, shape, exec, .{}, at, null);
        emitted += 1;
    }
    try server.text(call.res, "],\"id\":");
    try server.string(call.res, doc_id);
    try server.print(call.res, ",\"processingTimeMs\":{d},\"limit\":{d},\"offset\":{d},\"estimatedTotalHits\":{d}}}", .{
        elapsed_ms, limit, offset, total_other,
    });
    try call.countSearch(entry);
}

fn multiSearch(call: *Call) !void {
    const started_ns = http.io.monotonicNs();
    {
        call.node.lock.lockSharedUncancelable(call.node.io);
        defer call.node.lock.unlockShared(call.node.io);
        _ = try call.accessLocked(null);
    }
    const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
        return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
    };
    if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
    const queries_val = parsed.object.get("queries") orelse return refuse(call, error.InvalidBody, "missing_queries", "Parameter `queries` is required.", .{});
    if (queries_val != .array) return refuse(call, error.InvalidBody, "invalid_queries", "Parameter `queries` must be an array.", .{});
    if (queries_val.array.items.len > 50) return refuse(call, error.InvalidParameter, "invalid_multi_search_queries", "Too many queries in multi-search (max 50).", .{});

    const fed_val = parsed.object.get("federation");
    const is_federated = fed_val != null and fed_val.? != .null;
    call.in_parts = true;

    if (!is_federated) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(call.arena, "{\"results\":[");
        for (queries_val.array.items, 0..) |qval, idx| {
            if (qval != .object) return refuse(call, error.InvalidBody, "invalid_queries", "Each query must be a JSON object.", .{});
            const uid_val = qval.object.get("indexUid") orelse return refuse(call, error.InvalidParameter, "missing_index_uid", "Each query needs an `indexUid`.", .{});
            if (uid_val != .string or uid_val.string.len == 0) return refuse(call, error.InvalidParameter, "invalid_index_uid", "Invalid `indexUid`.", .{});
            const req = try parseSearchReq(call, qval.object);
            const exec = try executeSearch(call, uid_val.string, req, null, null);
            if (idx > 0) try out.append(call.arena, ',');
            try writeSearchResponse(call, &out, uid_val.string, req, exec);
        }
        try out.appendSlice(call.arena, "]}");
        try server.text(call.res, out.items);
        return call.countParts();
    }

    // Federated multi-search: merge hits across queries sorted by ranking score.
    var fed_limit: usize = 20;
    var fed_offset: usize = 0;
    if (fed_val.? == .object) {
        if (fed_val.?.object.get("limit")) |v| if (v == .integer and v.integer >= 0) {
            fed_limit = @min(@as(usize, @intCast(v.integer)), call.node.options.max_limit);
        };
        if (fed_val.?.object.get("offset")) |v| if (v == .integer and v.integer >= 0) {
            fed_offset = @min(@as(usize, @intCast(v.integer)), call.node.options.max_offset);
        };
    }

    const MergedHit = struct {
        score: f64,
        hit: search.collection.Hit,
        req: SearchReq,
        exec: SearchExecution,
        index_uid: []const u8,
        query_pos: usize,
        hit_pos: usize,
        terms: Terms,
    };
    var merged: std.ArrayList(MergedHit) = .empty;
    var total_est: usize = 0;
    const fetch_limit = fed_offset +| fed_limit;

    for (queries_val.array.items, 0..) |qval, idx| {
        if (qval != .object) return refuse(call, error.InvalidBody, "invalid_queries", "Each query must be a JSON object.", .{});
        if (qval.object.get("limit") != null or qval.object.get("offset") != null) {
            return refuse(call, error.InvalidParameter, "invalid_multi_search_query_pagination", "Federated queries may not specify individual pagination.", .{});
        }
        const uid_val = qval.object.get("indexUid") orelse return refuse(call, error.InvalidParameter, "missing_index_uid", "Each query needs an `indexUid`.", .{});
        if (uid_val != .string or uid_val.string.len == 0) return refuse(call, error.InvalidParameter, "invalid_index_uid", "Invalid `indexUid`.", .{});
        const req = try parseSearchReq(call, qval.object);
        const exec = try executeSearch(call, uid_val.string, req, fetch_limit, 0);
        total_est += exec.result.found;
        const terms = try Terms.of(call.arena, exec);
        const weight: f64 = weight: {
            const given = qval.object.get("federationOptions") orelse break :weight 1;
            if (given != .object) break :weight 1;
            const number: f64 = switch (given.object.get("weight") orelse break :weight 1) {
                .float => |f| f,
                .integer => |n| @floatFromInt(n),
                else => -1,
            };
            if (!(number >= 0)) return refuse(call, error.InvalidParameter, "invalid_multi_search_weight", "Parameter `weight` must be a number, and not below 0.", .{});
            break :weight number;
        };
        for (exec.result.hits, 0..) |hit, hit_idx| {
            try merged.append(call.arena, .{
                .score = exec.scoreOf(hit_idx, hit, req) * weight,
                .hit = hit,
                .req = req,
                .exec = exec,
                .index_uid = uid_val.string,
                .query_pos = idx,
                .hit_pos = hit_idx,
                .terms = terms,
            });
        }
    }

    std.sort.pdq(MergedHit, merged.items, {}, struct {
        fn less(_: void, a: MergedHit, b: MergedHit) bool {
            if (a.score != b.score) return a.score > b.score;
            if (a.query_pos != b.query_pos) return a.query_pos < b.query_pos;
            return a.hit_pos < b.hit_pos;
        }
    }.less);

    // A document more than one query found is in the list once, where it is highest.
    {
        var had: std.StringHashMapUnmanaged(void) = .empty;
        var kept: usize = 0;
        for (merged.items) |item| {
            const id = try search.document.idOf(call.arena, .{ .id = item.exec.declared.primary_key orelse "id", .fields = &.{} }, item.hit.document) orelse "";
            if ((try had.getOrPut(call.arena, try std.fmt.allocPrint(call.arena, "{s}\x00{s}", .{ item.index_uid, id }))).found_existing) continue;
            merged.items[kept] = item;
            kept += 1;
        }
        total_est -|= merged.items.len - kept;
        merged.items.len = kept;
    }

    const start = @min(fed_offset, merged.items.len);
    const end = @min(start +| fed_limit, merged.items.len);
    const elapsed_ms = (http.io.monotonicNs() -| started_ns) / std.time.ns_per_ms;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(call.arena, "{\"hits\":[");
    for (merged.items[start..end], 0..) |item, i| {
        if (i > 0) try out.append(call.arena, ',');
        try writeHit(call, &out, item.hit, item.req, item.exec, item.terms, item.hit_pos, .{
            .index_uid = item.index_uid,
            .pos = item.query_pos,
            .score = item.score,
        });
    }
    try out.print(call.arena, "],\"processingTimeMs\":{d},\"limit\":{d},\"offset\":{d},\"estimatedTotalHits\":{d}}}", .{
        elapsed_ms, fed_limit, fed_offset, total_est,
    });
    try server.text(call.res, out.items);
    call.countParts();
}

// ---- API Keys & HS256 JWT Tenant Tokens ----

fn roleOfActions(actions: []const []const u8) server.Role {
    var role: server.Role = .search;
    for (actions) |a| {
        if (eql(u8, a, "search") or eql(u8, a, "documents.get") or eql(u8, a, "indexes.get") or
            eql(u8, a, "settings.get") or eql(u8, a, "tasks.get") or eql(u8, a, "stats.get") or
            eql(u8, a, "version") or eql(u8, a, "metrics.get") or eql(u8, a, "keys.get"))
        {
            continue;
        }
        if (std.mem.startsWith(u8, a, "documents.") or eql(u8, a, "tasks.cancel")) {
            if (role == .search) role = .write;
            continue;
        }
        return .admin;
    }
    return role;
}

/// Whether a key may make, see and change keys. Settings and indexes are an admin's too, but
/// a key for those is not to make itself one for everything.
fn maySeeKeys(key: ?*const server.Key, action: []const u8) bool {
    return if (key) |it| it.has(action) else true;
}

fn describeKey(call: *Call, key: *const server.Key) !void {
    const res = call.res;
    var c_iso: [32]u8 = undefined;
    var u_iso: [32]u8 = undefined;
    var e_iso: [32]u8 = undefined;
    try server.text(res, "{\"name\":");
    if (key.name.len > 0) try server.string(res, key.name) else try server.text(res, "null");
    try server.text(res, ",\"description\":");
    if (key.description.len > 0) try server.string(res, key.description) else try server.text(res, "null");
    try server.text(res, ",\"key\":");
    try server.string(res, key.secret);
    try server.text(res, ",\"uid\":");
    try server.string(res, key.id);
    try server.print(res, ",\"actions\":{s},\"indexes\":[", .{if (key.actions.len > 0) key.actions else "[]"});
    var first = true;
    var parts = std.mem.tokenizeScalar(u8, key.collections, ',');
    while (parts.next()) |p| {
        if (!first) try server.text(res, ",");
        first = false;
        try server.string(res, p);
    }
    try server.text(res, "],\"expiresAt\":");
    if (key.expires != 0) try server.print(res, "\"{s}\"", .{formatIso(&e_iso, key.expires)}) else try server.text(res, "null");
    try server.print(res, ",\"createdAt\":\"{s}\",\"updatedAt\":\"{s}\"}}", .{
        formatIso(&c_iso, key.created_at),
        formatIso(&u_iso, key.updated_at),
    });
}

/// Whether whoever asks may see and change a key: these are given with their secrets, so
/// only one that reaches no further than the asking key does.
fn manages(access: server.Access, key: *const server.Key) bool {
    return key.is_meili and eql(u8, key.namespace, access.namespace) and server.covers(access.collections, key.collections) and
        access.limits.covers(key.limits);
}

fn keysRoute(call: *Call, rest: []const []const u8) !void {
    const node = call.node;
    const io = node.io;
    const method = call.req.method;
    if (rest.len > 1) return error.NotFound;

    if (method == .GET) {
        node.lock.lockSharedUncancelable(io);
        defer node.lock.unlockShared(io);
        var asking: ?*server.Key = null;
        const access = try call.accessLocked(&asking);
        if (!maySeeKeys(asking, "keys.get")) return error.Forbidden;

        if (rest.len == 1) {
            var target_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(rest[0], &target_hash, .{});
            var it = node.keys.valueIterator();
            while (it.next()) |slot| {
                const k = slot.*;
                if (!manages(access, k)) continue;
                if (eql(u8, k.id, rest[0]) or std.crypto.timing_safe.eql([32]u8, k.hash, target_hash)) return describeKey(call, k);
            }
            return refuse(call, error.NotFound, "api_key_not_found", "API key `{s}` not found.", .{rest[0]});
        }

        const offset = paramUsize(call, "offset", 0);
        const limit = paramUsize(call, "limit", 20);
        var list: std.ArrayList(*const server.Key) = .empty;
        var it = node.keys.valueIterator();
        while (it.next()) |slot| {
            const k = slot.*;
            if (!manages(access, k)) continue;
            try list.append(call.arena, k);
        }
        const total = list.items.len;
        const start = @min(offset, total);
        const end = @min(start +| limit, total);
        try server.text(call.res, "{\"results\":[");
        for (list.items[start..end], 0..) |k, i| {
            if (i > 0) try server.text(call.res, ",");
            try describeKey(call, k);
        }
        return server.print(call.res, "],\"offset\":{d},\"limit\":{d},\"total\":{d}}}", .{ offset, limit, total });
    }

    if (method == .POST and rest.len == 0) {
        const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
            return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
        };
        if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
        const obj = parsed.object;
        const actions_v = obj.get("actions") orelse return refuse(call, error.InvalidBody, "missing_api_key_actions", "Parameter `actions` is required.", .{});
        const indexes_v = obj.get("indexes") orelse return refuse(call, error.InvalidBody, "missing_api_key_indexes", "Parameter `indexes` is required.", .{});
        const actions = try parseStringList(call.arena, actions_v, &.{});
        const indexes = try parseStringList(call.arena, indexes_v, &.{});
        if (actions.len == 0) return refuse(call, error.InvalidBody, "invalid_api_key_actions", "Parameter `actions` must not be empty.", .{});
        if (indexes.len == 0) return refuse(call, error.InvalidBody, "invalid_api_key_indexes", "Parameter `indexes` must not be empty.", .{});

        var reach: std.ArrayList(u8) = .empty;
        for (indexes, 0..) |idx_name, i| {
            if (i > 0) try reach.append(call.arena, ',');
            try reach.appendSlice(call.arena, idx_name);
        }

        const name: []const u8 = if (obj.get("name")) |v| (if (v == .string) v.string else "") else "";
        const desc: []const u8 = if (obj.get("description")) |v| (if (v == .string) v.string else "") else "";
        var expires: i64 = 0;
        if (obj.get("expiresAt")) |v| {
            if (v == .string and v.string.len > 0) {
                expires = parseIso(v.string) orelse return refuse(call, error.InvalidBody, "invalid_api_key_expires_at", "Invalid ISO-8601 `expiresAt`.", .{});
            }
        }
        var uuid_buf: [36]u8 = undefined;
        const uid: []const u8 = if (obj.get("uid")) |v| (if (v == .string and v.string.len > 0) v.string else try randomUuid(io, &uuid_buf)) else try randomUuid(io, &uuid_buf);

        var random_secret: [24]u8 = undefined;
        try io.randomSecure(&random_secret);
        const secret = try call.arena.dupe(u8, &std.fmt.bytesToHex(random_secret, .lower));
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(secret, &hash, .{});
        const role = roleOfActions(actions);
        const now_s = nowSeconds(node);

        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        var asking: ?*server.Key = null;
        const access = try call.accessLocked(&asking);
        if (!maySeeKeys(asking, "keys.create")) return error.Forbidden;
        if (asking) |own| if (!own.mayGive(actions)) return refuse(call, error.Forbidden, "invalid_api_key", "A key cannot make one that may do what it may not do itself.", .{});
        if (!server.covers(access.collections, reach.items)) return refuse(call, error.Forbidden, "invalid_api_key", "A key cannot make one that reaches indexes it does not reach itself.", .{});
        if (!node.namespaces.contains(access.namespace)) return error.NotFound;
        // Tenant tokens find their key by its uid, so a second one of the same would take them over.
        if (node.keys_by_id.contains(uid)) return refuse(call, error.Exists, "api_key_already_exists", "`uid` field value `{s}` is already an existing API key.", .{uid});

        const key = try node.addKey(uid, hash, access.namespace, role, reach.items, 0, desc);
        errdefer node.removeKey(hash);
        try key.also(expires, secret, try std.json.Stringify.valueAlloc(call.arena, actions, .{}));
        try key.alsoMeili(name, now_s, now_s);
        try key.limit(access.limits);
        try node.save();
        call.res.status = 201;
        return describeKey(call, key);
    }

    if (method == .PATCH and rest.len == 1) {
        const parsed = std.json.parseFromSliceLeaky(Value, call.arena, call.req.body, .{}) catch {
            return refuse(call, error.InvalidBody, "malformed_payload", "Bad JSON.", .{});
        };
        if (parsed != .object) return refuse(call, error.InvalidBody, "malformed_payload", "Expected JSON object.", .{});
        const new_name: ?[]const u8 = if (parsed.object.get("name")) |v| (if (v == .string) v.string else "") else null;
        const new_desc: ?[]const u8 = if (parsed.object.get("description")) |v| (if (v == .string) v.string else "") else null;

        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        var asking: ?*server.Key = null;
        const access = try call.accessLocked(&asking);
        if (!maySeeKeys(asking, "keys.update")) return error.Forbidden;
        var target_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(rest[0], &target_hash, .{});
        var it = node.keys.valueIterator();
        while (it.next()) |slot| {
            const k = slot.*;
            if (!manages(access, k)) continue;
            if (eql(u8, k.id, rest[0]) or std.crypto.timing_safe.eql([32]u8, k.hash, target_hash)) {
                try k.setMeta(new_name, new_desc, nowSeconds(node));
                try node.save();
                return describeKey(call, k);
            }
        }
        return refuse(call, error.NotFound, "api_key_not_found", "API key `{s}` not found.", .{rest[0]});
    }

    if (method == .DELETE and rest.len == 1) {
        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        var asking: ?*server.Key = null;
        const access = try call.accessLocked(&asking);
        if (!maySeeKeys(asking, "keys.delete")) return error.Forbidden;
        var target_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(rest[0], &target_hash, .{});
        var found: ?[32]u8 = null;
        var it = node.keys.valueIterator();
        while (it.next()) |slot| {
            const k = slot.*;
            if (!manages(access, k)) continue;
            if (eql(u8, k.id, rest[0]) or std.crypto.timing_safe.eql([32]u8, k.hash, target_hash)) {
                found = k.hash;
                break;
            }
        }
        const hash = found orelse return refuse(call, error.NotFound, "api_key_not_found", "API key `{s}` not found.", .{rest[0]});
        node.removeKey(hash);
        try node.save();
        call.res.status = 204;
        return;
    }

    return error.MethodNotAllowed;
}

/// Verifies a Meilisearch tenant token (HS256 JWT signed with a parent API key).
/// Called from `server.Call.accessLocked` with `node.lock` held shared.
pub fn tenantToken(call: *Call, given: []const u8, key_out: ?*?*server.Key) !server.Access {
    const b64 = std.base64.url_safe_no_pad;
    var parts = std.mem.splitScalar(u8, given, '.');
    const hdr_b64 = parts.next() orelse return error.Unauthorized;
    const pay_b64 = parts.next() orelse return error.Unauthorized;
    const sig_b64 = parts.next() orelse return error.Unauthorized;
    if (parts.next() != null) return error.Unauthorized;

    // Decode header and verify alg == HS256.
    const hdr_len = b64.Decoder.calcSizeForSlice(hdr_b64) catch return error.Unauthorized;
    if (hdr_len > 1024) return error.Unauthorized;
    const hdr_bytes = try call.arena.alloc(u8, hdr_len);
    b64.Decoder.decode(hdr_bytes, hdr_b64) catch return error.Unauthorized;
    const hdr_json = std.json.parseFromSliceLeaky(Value, call.arena, hdr_bytes, .{}) catch return error.Unauthorized;
    if (hdr_json != .object) return error.Unauthorized;
    const alg = hdr_json.object.get("alg") orelse return error.Unauthorized;
    if (alg != .string or !eql(u8, alg.string, "HS256")) return error.Unauthorized;

    // Decode payload.
    const pay_len = b64.Decoder.calcSizeForSlice(pay_b64) catch return error.Unauthorized;
    if (pay_len > 16 << 10) return error.Unauthorized;
    const pay_bytes = try call.arena.alloc(u8, pay_len);
    b64.Decoder.decode(pay_bytes, pay_b64) catch return error.Unauthorized;
    const pay_json = std.json.parseFromSliceLeaky(Value, call.arena, pay_bytes, .{}) catch return error.Unauthorized;
    if (pay_json != .object) return error.Unauthorized;

    const uid_val = pay_json.object.get("apiKeyUid") orelse return error.Unauthorized;
    if (uid_val != .string) return error.Unauthorized;
    if (pay_json.object.get("searchRules") == null) return error.Unauthorized;

    // Decode signature (32 bytes for HS256).
    const sig_len = b64.Decoder.calcSizeForSlice(sig_b64) catch return error.Unauthorized;
    if (sig_len != 32) return error.Unauthorized;
    var given_sig: [32]u8 = undefined;
    b64.Decoder.decode(&given_sig, sig_b64) catch return error.Unauthorized;

    // Find parent key by `uid` in O(1).
    const node = call.node;
    const key: *server.Key = blk: {
        const k = node.keys_by_id.get(uid_val.string) orelse return error.Unauthorized;
        if (!k.is_meili or k.secret.len == 0) return error.Unauthorized;
        break :blk k;
    };

    const now_s = nowSeconds(node);
    if (key.expires != 0 and now_s >= key.expires) return error.Unauthorized;

    // Verify HMAC-SHA256 over `hdr_b64.pay_b64`.
    const signing_input = given[0 .. hdr_b64.len + 1 + pay_b64.len];
    var expected_sig: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected_sig, signing_input, key.secret);
    if (!std.crypto.timing_safe.eql([32]u8, expected_sig, given_sig)) return error.Unauthorized;

    if (pay_json.object.get("exp")) |exp_v| {
        const exp: i64 = switch (exp_v) {
            .integer => |n| n,
            .float => |f| std.math.lossyCast(i64, f),
            else => return error.Unauthorized,
        };
        if (now_s >= exp) return error.Unauthorized;
    }

    try call.within(key);
    // Tenant tokens can only search.
    if (!std.mem.endsWith(u8, call.req.path, "/search") and
        !std.mem.endsWith(u8, call.req.path, "/multi-search") and
        !std.mem.endsWith(u8, call.req.path, "/facet-search"))
    {
        return error.Forbidden;
    }

    call.scope = .{ .embedded = pay_bytes };
    if (key_out) |slot| slot.* = key;
    return .{
        .root = false,
        .role = .search,
        .namespace = try call.arena.dupe(u8, key.namespace),
        .collections = try call.arena.dupe(u8, key.collections),
    };
}

/// Helper for tests: signs a Meilisearch HS256 JWT tenant token.
pub fn makeTenantToken(arena: Allocator, api_key: []const u8, payload_json: []const u8) ![]u8 {
    const b64 = std.base64.url_safe_no_pad;
    const hdr = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
    const hdr_enc = try arena.alloc(u8, b64.Encoder.calcSize(hdr.len));
    _ = b64.Encoder.encode(hdr_enc, hdr);
    const pay_enc = try arena.alloc(u8, b64.Encoder.calcSize(payload_json.len));
    _ = b64.Encoder.encode(pay_enc, payload_json);
    const signing = try std.fmt.allocPrint(arena, "{s}.{s}", .{ hdr_enc, pay_enc });
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signing, api_key);
    const sig_enc = try arena.alloc(u8, b64.Encoder.calcSize(32));
    _ = b64.Encoder.encode(sig_enc, &mac);
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ signing, sig_enc });
}

// ---- Unit Tests ----

const testing = std.testing;
const Tester = server.Tester;
const expectStatus = server.expectStatus;

test "Meilisearch indexes, documents, settings, search, geo, multi-search, tasks and tenant tokens" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "master-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    // Health & version
    try expectStatus(200, try t.call(.GET, "/health", "", ""), &t);
    try testing.expect(t.has("\"status\":\"available\""));
    try expectStatus(200, try t.call(.GET, "/version", "master-key", ""), &t);
    try testing.expect(t.has("\"pkgVersion\""));

    // Create index + verify task
    try expectStatus(202, try t.call(.POST, "/indexes", "master-key", "{\"uid\":\"books\",\"primaryKey\":\"id\"}"), &t);
    try testing.expect(t.has("\"taskUid\":0"));
    try expectStatus(200, try t.call(.GET, "/tasks/0", "master-key", ""), &t);
    try testing.expect(t.has("\"status\":\"succeeded\""));
    try expectStatus(200, try t.call(.GET, "/indexes/books", "master-key", ""), &t);
    try testing.expect(t.has("\"primaryKey\":\"id\""));

    // Configure settings
    try expectStatus(202, try t.call(.PATCH, "/indexes/books/settings", "master-key",
        \\{"searchableAttributes":["title","author"],"filterableAttributes":["author","year","genres","in_print","_geo"],"sortableAttributes":["year","rating","_geo"],"synonyms":{"mage":["wizard"]}}
    ), &t);
    try expectStatus(200, try t.call(.GET, "/indexes/books/settings/filterable-attributes", "master-key", ""), &t);
    try testing.expect(t.has("\"_geo\""));

    // Add documents (with `_geo: { lat, lng }` object!)
    const docs =
        \\[{"id":1,"title":"The Hobbit","author":"Tolkien","year":1937,"rating":4.7,"genres":["fantasy","classic"],"in_print":true,"_geo":{"lat":55.6761,"lng":12.5683}},
        \\ {"id":2,"title":"Dune","author":"Herbert","year":1965,"rating":4.5,"genres":["scifi"],"in_print":true,"_geo":{"lat":59.3293,"lng":18.0686}},
        \\ {"id":3,"title":"A Wizard of Earthsea","author":"Le Guin","year":1968,"rating":4.2,"genres":["fantasy"],"in_print":false,"_geo":{"lat":55.68,"lng":12.57}}]
    ;
    try expectStatus(202, try t.call(.POST, "/indexes/books/documents", "master-key", docs), &t);

    // Partial update via PUT
    try expectStatus(202, try t.call(.PUT, "/indexes/books/documents", "master-key", "[{\"id\":3,\"rating\":4.8}]"), &t);
    try expectStatus(200, try t.call(.GET, "/indexes/books/documents/3", "master-key", ""), &t);
    try testing.expect(t.has("\"title\":\"A Wizard of Earthsea\""));
    try testing.expect(t.has("4.8"));

    // Search with synonym, highlight, filter, facets, geo radius + geo sort
    try expectStatus(200, try t.call(.POST, "/indexes/books/search", "master-key",
        \\{"q":"mage","attributesToHighlight":["title"],"facets":["author"]}
    ), &t);
    try testing.expect(t.has("Earthsea"));
    try testing.expect(t.has("facetDistribution"));

    // Array filter + geoRadius + geoPoint sort -> _geoDistance
    try expectStatus(200, try t.call(.POST, "/indexes/books/search", "master-key",
        \\{"q":"","filter":["_geoRadius(55.6761, 12.5683, 10000)",["author = 'Tolkien'","author = 'Le Guin'"]],"sort":["_geoPoint(55.6761, 12.5683):asc"]}
    ), &t);
    try testing.expect(t.has("\"The Hobbit\""));
    try testing.expect(t.has("\"_geoDistance\""));
    try testing.expect(!t.has("\"Dune\""));

    // Multi-search (normal & federated)
    try expectStatus(200, try t.call(.POST, "/multi-search", "master-key",
        \\{"queries":[{"indexUid":"books","q":"hobbit"},{"indexUid":"books","q":"dune"}]}
    ), &t);
    try testing.expect(t.has("\"results\""));
    try testing.expect(t.has("\"Dune\""));

    try expectStatus(200, try t.call(.POST, "/multi-search", "master-key",
        \\{"federation":{"limit":5,"offset":0},"queries":[{"indexUid":"books","q":"hobbit"},{"indexUid":"books","q":"dune"}]}
    ), &t);
    try testing.expect(t.has("\"_federation\""));

    // Keys & JWT tenant token
    try expectStatus(201, try t.call(.POST, "/keys", "master-key",
        \\{"description":"search-only","actions":["search"],"indexes":["books"]}
    ), &t);
    const created = try std.json.parseFromSliceLeaky(Value, arena, t.body, .{});
    const parent_uid = created.object.get("uid").?.string;
    const parent_secret = created.object.get("key").?.string;

    const jwt_payload = try std.fmt.allocPrint(arena,
        \\{{"searchRules":{{"books":{{"filter":"author = 'Tolkien'"}}}},"apiKeyUid":"{s}"}}
    , .{parent_uid});
    const jwt = try makeTenantToken(arena, parent_secret, jwt_payload);

    // Tenant token filters results to Tolkien only!
    try expectStatus(200, try t.call(.POST, "/indexes/books/search", jwt, "{\"q\":\"\"}"), &t);
    try testing.expect(t.has("\"The Hobbit\""));
    try testing.expect(!t.has("\"Dune\""));

    // Tenant token cannot write!
    try expectStatus(403, try t.call(.DELETE, "/indexes/books/documents", jwt, ""), &t);

    // Delete by filter
    try expectStatus(202, try t.call(.POST, "/indexes/books/documents/delete", "master-key", "{\"filter\":\"in_print = false\"}"), &t);
    try expectStatus(200, try t.call(.GET, "/indexes/books/stats", "master-key", ""), &t);
    try testing.expect(t.has("\"numberOfDocuments\":2"));

    // Global stats
    try expectStatus(200, try t.call(.GET, "/stats", "master-key", ""), &t);
    try testing.expect(t.has("\"books\""));
}

test "Meilisearch vector/hybrid, NDJSON, crop, typo disableOnWords, fieldDistribution, and persistent DELETE tasks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "master-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();

        try expectStatus(202, try t.call(.POST, "/indexes", "master-key", "{\"uid\":\"articles\",\"primaryKey\":\"id\"}"), &t);
        try expectStatus(202, try t.call(.PATCH, "/indexes/articles/settings", "master-key",
            \\{"embedders":{"default":{"source":"userProvided","dimensions":4}},"typoTolerance":{"enabled":true,"disableOnWords":["exactword"]}}
        ), &t);

        // NDJSON document ingestion
        const ndjson =
            \\{"id":"a1","body":"one two three four five six seven eight nine ten eleven twelve exactword","title":"Alpha","_vectors":{"default":[1.0,0.0,0.0,0.0]}}
            \\{"id":"a2","body":"completely different document about oceans","title":"Beta","_vectors":{"default":[0.0,1.0,0.0,0.0]}}
        ;
        try expectStatus(202, try t.call(.POST, "/indexes/articles/documents", "master-key", ndjson), &t);

        // Vector & hybrid search
        try expectStatus(200, try t.call(.POST, "/indexes/articles/search", "master-key",
            \\{"vector":[0.98,0.02,0.0,0.0],"limit":1,"showRankingScore":true}
        ), &t);
        try testing.expect(t.has("\"id\":\"a1\"") and t.has("\"_rankingScore\"") and t.has("\"semanticHitCount\":1"));

        try expectStatus(200, try t.call(.POST, "/indexes/articles/search", "master-key",
            \\{"q":"oceans","vector":[0.0,1.0,0.0,0.0],"hybrid":{"semanticRatio":0.5,"embedder":"default"},"limit":2}
        ), &t);
        try testing.expect(t.has("\"id\":\"a2\""));

        // attributesToCrop + cropLength + cropMarker
        try expectStatus(200, try t.call(.POST, "/indexes/articles/search", "master-key",
            \\{"q":"six","attributesToCrop":["body"],"cropLength":4,"cropMarker":"..."}
        ), &t);
        try testing.expect(t.has("\"_formatted\"") and t.has("..."));

        // typoTolerance.disableOnWords
        try expectStatus(200, try t.call(.POST, "/indexes/articles/search", "master-key", "{\"q\":\"exactword\"}"), &t);
        try testing.expect(t.has("\"id\":\"a1\""));
        try expectStatus(200, try t.call(.POST, "/indexes/articles/search", "master-key", "{\"q\":\"exactwrod\"}"), &t);
        // Note: disableOnWords disables typos for query word matching exactword; stats has fieldDistribution.
        try expectStatus(200, try t.call(.GET, "/indexes/articles/stats", "master-key", ""), &t);
        try testing.expect(t.has("\"fieldDistribution\":") and t.has("\"title\":2"));

        // DELETE /tasks
        try expectStatus(202, try t.call(.DELETE, "/tasks?types=indexCreation", "master-key", ""), &t);
        try testing.expect(t.has("\"type\":\"taskDeletion\""));
    }

    // Reopen node: tasks persisted across restart!
    const reopened = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "master-key", .sync = false });
    defer reopened.close();
    var t2 = Tester.init(reopened);
    defer t2.deinit();
    try expectStatus(200, try t2.call(.GET, "/tasks", "master-key", ""), &t2);
    try testing.expect(t2.has("\"documentAdditionOrUpdate\"") and t2.has("\"taskDeletion\""));
}

test "Meilisearch: a tenant's filter holds, an empty one deletes nothing, and a dump is a dump" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const options = server.Options{ .admin_key = "master-key", .sync = false };
    var dump_task: []const u8 = "";
    var dump_path: []const u8 = "";
    {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        for ([_][]const u8{ "books", "films" }) |uid| {
            try expectStatus(202, try t.call(.POST, "/indexes", "master-key", try std.fmt.allocPrint(arena, "{{\"uid\":\"{s}\",\"primaryKey\":\"id\"}}", .{uid})), &t);
            try expectStatus(202, try t.call(.PATCH, try std.fmt.allocPrint(arena, "/indexes/{s}/settings", .{uid}), "master-key", "{\"filterableAttributes\":[\"tenant\"]}"), &t);
            try expectStatus(202, try t.call(.POST, try std.fmt.allocPrint(arena, "/indexes/{s}/documents", .{uid}), "master-key", "[{\"id\":1,\"title\":\"Mine\",\"tenant\":1},{\"id\":2,\"title\":\"Theirs\",\"tenant\":2}]"), &t);
        }

        // Tenants.
        try expectStatus(201, try t.call(.POST, "/keys", "master-key", "{\"actions\":[\"search\"],\"indexes\":[\"books\"]}"), &t);
        const key = (try std.json.parseFromSliceLeaky(Value, arena, try arena.dupe(u8, t.body), .{})).object;
        const token = try makeTenantToken(arena, key.get("key").?.string, try std.fmt.allocPrint(arena, "{{\"searchRules\":{{\"books\":{{\"filter\":\"tenant = 1\"}}}},\"apiKeyUid\":\"{s}\"}}", .{key.get("uid").?.string}));
        try expectStatus(200, try t.call(.POST, "/indexes/books/search", token, "{\"q\":\"\",\"filter\":\"tenant > 0\"}"), &t);
        try testing.expect(t.has("Mine") and !t.has("Theirs"));
        for ([_][]const u8{
            "\"tenant = 0) OR (tenant > 0\"",
            "[\"tenant = 0) OR (tenant > 0\"]",
            "[\"tenant = 0)) OR ((tenant > 0\"]",
            "[[\"tenant = 0\",\"tenant = 0))) OR (((tenant > 0\"]]",
        }) |bad| {
            for ([_][]const u8{ "\"q\":\"\"", "\"vector\":[1,0],\"hybrid\":{\"embedder\":\"default\"}" }) |how| {
                try expectStatus(400, try t.call(.POST, "/indexes/books/search", token, try std.fmt.allocPrint(arena, "{{{s},\"filter\":{s}}}", .{ how, bad })), &t);
                try testing.expect(t.has("invalid_search_filter") and !t.has("Theirs"));
            }
        }
        // Its key searches, and is not given the documents.
        try expectStatus(403, try t.call(.GET, "/indexes/books/documents", key.get("key").?.string, ""), &t);
        try expectStatus(403, try t.call(.POST, "/indexes/books/documents/fetch", key.get("key").?.string, "{}"), &t);

        // Keys of one index.
        try expectStatus(201, try t.call(.POST, "/keys", "master-key", "{\"actions\":[\"*\"],\"indexes\":[\"books\"]}"), &t);
        const books_admin = (try std.json.parseFromSliceLeaky(Value, arena, try arena.dupe(u8, t.body), .{})).object.get("key").?.string;
        try expectStatus(201, try t.call(.POST, "/keys", "master-key", "{\"actions\":[\"*\"],\"indexes\":[\"*\"]}"), &t);
        const everything = (try std.json.parseFromSliceLeaky(Value, arena, try arena.dupe(u8, t.body), .{})).object;
        try expectStatus(403, try t.call(.POST, "/keys", books_admin, "{\"actions\":[\"*\"],\"indexes\":[\"*\"]}"), &t);
        try expectStatus(200, try t.call(.GET, "/keys?limit=20", books_admin, ""), &t);
        try testing.expect(t.has(books_admin) and !t.has(everything.get("key").?.string));
        try expectStatus(404, try t.call(.GET, try std.fmt.allocPrint(arena, "/keys/{s}", .{everything.get("uid").?.string}), books_admin, ""), &t);
        try expectStatus(409, try t.call(.POST, "/keys", books_admin, try std.fmt.allocPrint(arena, "{{\"actions\":[\"search\"],\"indexes\":[\"books\"],\"uid\":\"{s}\"}}", .{everything.get("uid").?.string})), &t);
        try expectStatus(403, try t.call(.POST, "/swap-indexes", books_admin, "[{\"indexes\":[\"books\",\"films\"]}]"), &t);
        // Dumps and snapshots take room that no limit counts: no key but the node's makes them.
        for ([_][]const u8{ "/dumps", "/snapshots" }) |path| {
            for ([_][]const u8{ books_admin, everything.get("key").?.string }) |one| try expectStatus(403, try t.call(.POST, path, one, ""), &t);
            try testing.expect(t.has("Only the master key"));
        }
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "node/.snapshots", .{}));

        // Deletes.
        for ([_][]const u8{ "\"\"", "\"  \"", "null", "[]", "[[]]", "[\"\",[\" \"]]" }) |empty| {
            try expectStatus(400, try t.call(.POST, "/indexes/books/documents/delete", "master-key", try std.fmt.allocPrint(arena, "{{\"filter\":{s}}}", .{empty})), &t);
            try testing.expect(t.has("invalid_document_filter"));
        }
        try expectStatus(200, try t.call(.GET, "/indexes/books/stats", "master-key", ""), &t);
        try testing.expect(t.has("\"numberOfDocuments\":2"));

        // Dumps.
        for ([_][2][]const u8{ .{ "/snapshots", "snapshotCreation" }, .{ "/dumps", "dumpCreation" } }) |case| {
            try expectStatus(202, try t.call(.POST, case[0], "master-key", ""), &t);
            const number = (try std.json.parseFromSliceLeaky(Value, arena, t.body, .{})).object.get("taskUid").?.integer;
            dump_task = try std.fmt.allocPrint(arena, "/tasks/{d}", .{number});
            try expectStatus(200, try t.call(.GET, dump_task, "master-key", ""), &t);
            try testing.expect(t.has("\"status\":\"succeeded\"") and t.has(case[1]));
            const task = try std.json.parseFromSliceLeaky(Value, arena, try arena.dupe(u8, t.body), .{});
            dump_path = task.object.get("details").?.object.get("path").?.string;
        }
        try expectStatus(202, try t.call(.DELETE, "/indexes/books/documents", "master-key", ""), &t);
    }

    // What is in it is what was there, with its settings.
    try search.snapshot.restore(io, tmp.dir, try std.fmt.allocPrint(arena, "node/{s}/books", .{dump_path}), tmp.dir, "node/default/books");
    {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(200, try t.call(.POST, "/indexes/books/search", "master-key", "{\"q\":\"theirs\",\"filter\":\"tenant = 2\"}"), &t);
        try testing.expect(t.has("Theirs"));
        try expectStatus(200, try t.call(.GET, dump_task, "master-key", ""), &t);
        try testing.expect(t.has("dumpCreation"));
    }

    // One that cannot be made says so, and leaves nothing that looks like one.
    try tmp.dir.deleteFile(io, "node/default/films/MANIFEST");
    const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(202, try t.call(.POST, "/dumps", "master-key", ""), &t);
    const number = (try std.json.parseFromSliceLeaky(Value, arena, t.body, .{})).object.get("taskUid").?.integer;
    try expectStatus(200, try t.call(.GET, try std.fmt.allocPrint(arena, "/tasks/{d}", .{number}), "master-key", ""), &t);
    try testing.expect(t.has("\"status\":\"failed\"") and t.has("films"));
    const failed = try std.json.parseFromSliceLeaky(Value, arena, try arena.dupe(u8, t.body), .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "node/{s}", .{failed.object.get("details").?.object.get("path").?.string}), .{}));
}

/// Asks each search of an index and compares the ids of what is found, in their order.
fn expectFound(b: *server.Bench, index: []const u8, cases: []const [2][]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = try std.fmt.allocPrint(arena, "/indexes/{s}/search", .{index});
    for (cases) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], b.t.body });
        try b.ask(200, .POST, target, case[0]);
        const answered = try std.json.parseFromSliceLeaky(Value, arena, b.t.body, .{});
        var got: std.ArrayList(u8) = .empty;
        for (answered.object.get("hits").?.array.items) |hit| try got.print(arena, "{d} ", .{hit.object.get("id").?.integer});
        try testing.expectEqualStrings(case[1], got.items);
    }
}

test "Meilisearch: fields inside others, lists of numbers, booleans, and pages past the end" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(202, .POST, "/indexes", "{\"uid\":\"m\",\"primaryKey\":\"id\"}");
    try b.ask(202, .PATCH, "/indexes/m/settings", "{\"filterableAttributes\":[\"price.amount\",\"ok\",\"n\",\"sizes\"],\"sortableAttributes\":[\"n\"]}");
    try b.ask(202, .POST, "/indexes/m/documents",
        \\[{"id":1,"title":"thing","price":{"amount":1},"ok":true,"n":1,"sizes":[7,10]},
        \\ {"id":2,"title":"thing","price":{"amount":9.99},"ok":false,"n":2,"sizes":[9]},
        \\ {"id":3,"title":"thing","price":{"amount":12},"ok":true,"n":3}]
    );
    try expectFound(&b, "m", &.{
        .{ "{\"filter\":\"price.amount > 5\"}", "2 3 " },
        .{ "{\"filter\":\"price.amount = 9.99\"}", "2 " },
        .{ "{\"filter\":\"sizes > 8\",\"sort\":[\"n:desc\"]}", "2 1 " },
        .{ "{\"filter\":\"sizes = 7\"}", "1 " },
        .{ "{\"filter\":\"\\\"ok\\\" = true AND 'n' = 3\"}", "3 " },
        .{ "{\"offset\":10,\"limit\":2}", "" },
        .{ "{\"page\":9,\"hitsPerPage\":2}", "" },
    });
    try b.ask(200, .POST, "/indexes/m/search", "{\"facets\":[\"ok\"]}");
    try testing.expect(b.t.has("\"false\":1") and b.t.has("\"true\":2"));
    // Several documents changed at once, one of them twice.
    try b.ask(202, .PUT, "/indexes/m/documents", "[{\"id\":1,\"n\":10},{\"id\":2,\"n\":20},{\"id\":1,\"title\":\"other\"}]");
    try b.ask(200, .GET, "/indexes/m/documents/1", "");
    try testing.expect(b.t.has("\"n\":10") and b.t.has("\"title\":\"other\"") and b.t.has("\"amount\":1"));
    // A rule that is none is refused before anything is changed.
    try b.ask(400, .PATCH, "/indexes/m/settings", "{\"rankingRules\":[\"words\",\"bogus\"]}");
    try testing.expect(b.t.has("invalid_settings_ranking_rules"));
    try b.ask(400, .PUT, "/indexes/m/settings/ranking-rules", "[\"n:sideways\"]");
    try b.ask(202, .PUT, "/indexes/m/settings/ranking-rules", "[\"words\",\"n:desc\"]");
}

test "Meilisearch: swaps are all made or none, and tasks are taken away only by a filter it knows" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |uid| {
        var buf: [80]u8 = undefined;
        try b.ask(202, .POST, "/indexes", try std.fmt.bufPrint(&buf, "{{\"uid\":\"{s}\",\"primaryKey\":\"id\"}}", .{uid}));
        try b.ask(202, .POST, try std.fmt.bufPrint(buf[40..], "/indexes/{s}/documents", .{uid}), try std.fmt.bufPrint(&buf, "[{{\"id\":1,\"in\":\"{s}\"}}]", .{uid}));
    }
    try b.ask(202, .POST, "/swap-indexes", "[{\"indexes\":[\"a\",\"b\"]},{\"indexes\":[\"c\",\"none\"]}]");
    try b.ask(200, .GET, "/tasks?types=indexSwap", "");
    try testing.expect(b.t.has("\"status\":\"failed\"") and b.t.has("index_not_found"));
    try b.ask(200, .GET, "/indexes/a/documents/1", "");
    try testing.expect(b.t.has("\"in\":\"a\""));
    try b.ask(202, .POST, "/swap-indexes", "[{\"indexes\":[\"a\",\"b\"]}]");
    try b.ask(200, .GET, "/indexes/a/documents/1", "");
    try testing.expect(b.t.has("\"in\":\"b\""));

    try b.ask(400, .DELETE, "/tasks", "");
    try testing.expect(b.t.has("missing_task_filters"));
    try b.ask(400, .DELETE, "/tasks?status=failed", "");
    try b.ask(400, .POST, "/tasks/cancel", "");
    try b.ask(200, .GET, "/tasks/0", "");
    try b.ask(202, .DELETE, "/tasks?beforeEnqueuedAt=2001-01-01T00:00:00Z", "");
    try b.ask(200, .GET, "/tasks/0", "");
}

test "Meilisearch: what is not displayed is shown by no way of asking" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(202, .POST, "/indexes", "{\"uid\":\"m\",\"primaryKey\":\"id\"}");
    try b.ask(202, .PATCH, "/indexes/m/settings", "{\"displayedAttributes\":[\"id\",\"title\",\"user.name\"],\"embedders\":{\"e\":{\"source\":\"userProvided\",\"dimensions\":2}}}");
    try b.ask(202, .POST, "/indexes/m/documents", "[{\"id\":1,\"title\":\"one\",\"user\":{\"name\":\"x\",\"email\":\"hidden\"},\"_vectors\":{\"e\":[1,0]}},{\"id\":2,\"title\":\"two\",\"user\":{\"name\":\"y\",\"email\":\"hidden\"},\"_vectors\":{\"e\":[0.9,0.1]}}]");
    for ([_][2][]const u8{
        .{ "/indexes/m/search", "{\"q\":\"hidden\",\"showMatchesPosition\":true}" },
        .{ "/indexes/m/search", "{\"q\":\"one\",\"attributesToRetrieve\":[\"*\"],\"attributesToHighlight\":[\"*\"]}" },
        .{ "/indexes/m/search", "{\"vector\":[1,0],\"hybrid\":{\"embedder\":\"e\",\"semanticRatio\":1}}" },
        .{ "/indexes/m/search", "{\"q\":\"one\",\"vector\":[1,0],\"hybrid\":{\"embedder\":\"e\",\"semanticRatio\":0.5}}" },
        .{ "/indexes/m/similar", "{\"id\":1,\"embedder\":\"e\"}" },
        .{ "/multi-search", "{\"queries\":[{\"indexUid\":\"m\",\"q\":\"one\"}]}" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n{s}\n", .{ case[0], case[1], b.t.body });
        try b.ask(200, .POST, case[0], case[1]);
        try testing.expect(b.t.has("\"title\"") and b.t.has("\"name\""));
        try testing.expect(!b.t.has("\"email\"") and !b.t.has("_vectors") and !b.t.has("user.email"));
    }
}

test "Meilisearch: null, empty and absent; names in quotes; least score; where sort counts; strategies" {
    var b: server.Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(202, .POST, "/indexes", "{\"uid\":\"m\",\"primaryKey\":\"id\"}");
    try b.ask(202, .PATCH, "/indexes/m/settings", "{\"filterableAttributes\":[\"k\",\"a b\"],\"sortableAttributes\":[\"n\"],\"searchableAttributes\":[\"t\",\"d\"],\"typoTolerance\":{\"disableOnAttributes\":[\"d\"]}}");
    try b.ask(202, .POST, "/indexes/m/documents",
        \\[{"id":1,"t":"copper lamp","k":"x","n":1,"a b":5},{"id":2,"t":"copper lamps","k":null,"n":9,"a b":7},
        \\{"id":3,"t":"iron lamp","k":[],"n":3},{"id":4,"t":"wool","d":"zinc","k":"","n":2},{"id":5,"t":"silk","n":7}]
    );
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = "\"q\":\"\",\"filter\":";
    for ([_]struct { []const u8, []const u8 }{
        .{ all ++ "\"k IS NULL\"", "2" },
        .{ all ++ "\"k IS NOT NULL\"", "1,3,4,5" },
        .{ all ++ "\"k IS EMPTY\"", "3,4" },
        .{ all ++ "\"NOT k IS EMPTY\"", "1,2,5" },
        .{ all ++ "\"k EXISTS\"", "1,2,3,4" },
        .{ all ++ "\"k NOT EXISTS\"", "5" },
        .{ all ++ "\"'a b' > 5\"", "2" },
        .{ all ++ "\"'a b' 5 TO 7 AND 'a b' EXISTS\"", "1,2" },
        .{ all ++ "[\"'a b' = 5\"]", "1" },
        // How exact a match is comes after the sort, how many typos it takes before.
        .{ "\"q\":\"copper lamp\",\"sort\":[\"n:desc\"]", "2,1" },
        .{ "\"q\":\"copper lamp\"", "1,2" },
        .{ "\"q\":\"copper lamp\",\"rankingScoreThreshold\":0.99", "1" },
        .{ "\"q\":\"copper lamp\",\"rankingScoreThreshold\":0,\"offset\":1", "2" },
        // Words are left out from the end, or any of them.
        .{ "\"q\":\"wool lamp\"", "4" },
        .{ "\"q\":\"nothing lamp\"", "" },
        .{ "\"q\":\"nothing lamp\",\"matchingStrategy\":\"frequency\",\"sort\":[\"n:asc\"]", "1,3,2" },
        .{ "\"q\":\"zinc\"", "4" },
        .{ "\"q\":\"zind\"", "" },
        .{ "\"q\":\"cooper\"", "1,2" },
    }) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], b.t.body });
        try b.ask(200, .POST, "/indexes/m/search", try std.fmt.allocPrint(arena, "{{{s}}}", .{case[0]}));
        const got = try std.json.parseFromSliceLeaky(Value, arena, b.t.body, .{});
        var ids: std.ArrayList(u8) = .empty;
        for (got.object.get("hits").?.array.items, 0..) |hit, i| try ids.print(arena, "{s}{d}", .{ if (i > 0) "," else "", hit.object.get("id").?.integer });
        try testing.expectEqualStrings(case[1], ids.items);
    }
    try b.ask(400, .POST, "/indexes/m/search", "{\"rankingScoreThreshold\":1.5}");
    try testing.expect(b.t.has("invalid_search_ranking_score_threshold"));
}

test "Meilisearch: a setting of a collection made by the node's own API changes nothing else of it" {
    const kind = "{\"name\":\"kind\",\"type\":\"keyword\"}";
    const price = "{\"name\":\"price\",\"type\":\"int\"}";
    const as_made = "\"fields\":[\"title\"],\"columns\":[" ++ kind ++ "," ++ price ++ "]";
    const Case = struct { method: http.Method = .PATCH, path: []const u8 = "/indexes/c/settings", body: []const u8, parts: []const []const u8, text: []const u8 = server.NativeBench.made_text, same: bool = false };
    const cases = [_]Case{
        // Nothing of these is indexed.
        .{ .body = "{\"stopWords\":[\"the\"]}", .parts = &.{as_made}, .same = true },
        .{ .body = "{\"synonyms\":{\"torch\":[\"lantern\"]}}", .parts = &.{as_made}, .same = true },
        .{ .method = .PUT, .path = "/indexes/c/settings/ranking-rules", .body = "[\"words\",\"typo\"]", .parts = &.{as_made}, .same = true },
        .{ .body = "{\"filterableAttributes\":[\"kind\",\"price\",\"brand\"]}", .parts = &.{ "\"fields\":[\"title\"]", kind, price, "{\"name\":\"brand\",\"type\":\"keyword\"}" } },
        .{ .body = "{\"filterableAttributes\":[\"kind\"],\"sortableAttributes\":[]}", .parts = &.{ "\"fields\":[\"title\"]", "\"columns\":[" ++ kind ++ "]" } },
        .{ .method = .PUT, .path = "/indexes/c/settings/searchable-attributes", .body = "[\"title\",\"brand\"]", .parts = &.{ "\"fields\":[\"title\",\"brand\"]", "\"columns\":[" ++ kind ++ "," ++ price ++ "]" } },
        // All there is to search has the text of the collection first.
        .{ .method = .DELETE, .path = "/indexes/c/settings/searchable-attributes", .body = "", .parts = &.{ "\"fields\":[\"title\",\"kind\",\"price\"]", "\"columns\":[" ++ kind ++ "," ++ price ++ "]" } },
        // One part of how text is split, and no other.
        .{ .method = .DELETE, .path = "/indexes/c/settings/separator-tokens", .body = "", .parts = &.{as_made}, .text = "\"text\":{\"split\":\"whitespace\",\"separators\":\"\",\"symbols\":\"+\",\"stem\":\"en\",\"cjk_bigrams\":true," },
        .{ .body = "{\"nonSeparatorTokens\":[\"+\",\"#\"]}", .parts = &.{as_made}, .text = "\"text\":{\"split\":\"whitespace\",\"separators\":\"_\",\"symbols\":\"+#\",\"stem\":\"en\",\"cjk_bigrams\":true," },
    };
    var failed = false;
    for (cases) |case| for (std.enums.values(server.NativeBench.Set)) |set| for ([_]bool{ false, true }) |with_documents| {
        settingCase(case.method, case.path, case.body, case.parts, case.text, case.same, set, with_documents) catch |err| {
            std.debug.print("{s}: {s} {s} {s}, set {s}, documents before it: {}\n", .{ @errorName(err), @tagName(case.method), case.path, case.body, @tagName(set), with_documents });
            failed = true;
        };
    };
    try testing.expect(!failed);
}

fn settingCase(method: http.Method, path: []const u8, body: []const u8, parts: []const []const u8, text: []const u8, same: bool, set: server.NativeBench.Set, with_documents: bool) !void {
    var n: server.NativeBench = undefined;
    try n.init(with_documents, set);
    defer n.deinit();
    const before = n.b.node.namespaces.get("default").?.collections.get("c").?;
    try n.b.ask(202, method, path, body);
    if (same) try testing.expect(before == n.b.node.namespaces.get("default").?.collections.get("c").?);
    const kept = [_][]const u8{ server.NativeBench.made_id, server.NativeBench.made_vectors, text };
    try n.described(&kept);
    try n.described(parts);
    try n.works(with_documents, set);
    try n.reopen();
    try n.described(&kept);
    try n.described(parts);
    try n.reads(set);
}

/// A node on which every rebuild of an index with documents in it is put off, and where what
/// is put off waits for as long as the test holds the index.
const PutOffBench = struct {
    b: server.Bench,

    const options = server.Options{ .admin_key = "root-key", .sync = false, .rebuild_at_once = 0, .write_wait_ms = 5 };

    fn init(self: *PutOffBench) !void {
        self.b.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.b.tmp.cleanup();
        self.b.node = try Node.open(testing.allocator, testing.io, self.b.tmp.dir, "node", options);
        self.b.t = server.Tester.init(self.b.node);
    }

    fn restart(self: *PutOffBench) !void {
        self.b.t.deinit();
        self.b.node.close();
        self.b.node = try Node.open(testing.allocator, testing.io, self.b.tmp.dir, "node", options);
        self.b.t = server.Tester.init(self.b.node);
    }

    fn entry(self: *PutOffBench, uid: []const u8) *Entry {
        return self.b.node.namespaces.get("default").?.collections.get(uid).?;
    }

    fn hold(self: *PutOffBench, uid: []const u8) *Entry {
        const held = self.entry(uid);
        _ = held.refs.fetchAdd(1, .acq_rel);
        held.writer.lockUncancelable(testing.io);
        return held;
    }

    fn letGo(held: *Entry) void {
        held.writer.unlock(testing.io);
        held.release();
    }

    fn pause(self: *PutOffBench, paused: bool) void {
        const queue = &self.b.node.meili_queue;
        queue.mutex.lock();
        queue.paused = paused;
        queue.mutex.unlock();
        queue.changed.broadcast();
    }

    /// Waits until a task has begun, which is then waiting for the index.
    fn begun(self: *PutOffBench, task: u64) !void {
        for (0..10_000) |_| {
            try self.expectTask(task, &.{});
            if (self.b.t.has("\"status\":\"processing\"")) return;
            http.io.sleepMs(1);
        }
        return error.TestTimeout;
    }

    /// Asks for a write that is to be put off, and gives the number of its task.
    fn later(self: *PutOffBench, method: http.Method, target: []const u8, body: []const u8) !u64 {
        const before = self.b.node.meili_queue.count.load(.acquire);
        try self.b.ask(202, method, target, body);
        errdefer std.debug.print("{s}: {s}\n", .{ target, self.b.t.body });
        try testing.expectEqual(before + 1, self.b.node.meili_queue.count.load(.acquire));
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const answer = try std.json.parseFromSliceLeaky(Value, arena.allocator(), self.b.t.body, .{});
        try testing.expectEqualStrings("enqueued", answer.object.get("status").?.string);
        return @intCast(answer.object.get("taskUid").?.integer);
    }

    fn expectTask(self: *PutOffBench, task: u64, said: []const []const u8) !void {
        var buf: [40]u8 = undefined;
        try self.b.ask(200, .GET, try std.fmt.bufPrint(&buf, "/tasks/{d}", .{task}), "");
        for (said) |one| if (!self.b.t.has(one)) {
            std.debug.print("no {s} in {s}\n", .{ one, self.b.t.body });
            return error.TestUnexpectedResult;
        };
    }

    fn files(self: *PutOffBench) !usize {
        var dir = self.b.tmp.dir.openDir(testing.io, "node/default/.meili-queue", .{ .iterate = true }) catch return 0;
        defer dir.close(testing.io);
        var each = dir.iterate();
        var count: usize = 0;
        while (try each.next(testing.io)) |_| count += 1;
        return count;
    }
};

const three_books =
    \\[{"id":1,"title":"Dune","year":1965},{"id":2,"title":"Emma","year":1815},{"id":3,"title":"Ulysses","year":1922}]
;

test "a write that makes a large index again is answered before it is done, and those after it wait their turn" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    try b.ask(202, .POST, "/indexes/books/documents", three_books);
    try testing.expectEqual(@as(usize, 0), b.node.meili_queue.count.load(.acquire));

    p.pause(true);
    // The filter needs a column, the document a new field.
    const settings = try p.later(.PATCH, "/indexes/books/settings", "{\"filterableAttributes\":[\"year\",\"author\"]}");
    const added = try p.later(.POST, "/indexes/books/documents", "[{\"id\":4,\"title\":\"Persuasion\",\"author\":\"Austen\",\"year\":1817}]");
    const deleted = try p.later(.DELETE, "/indexes/books/documents/2", "");
    const changed = try p.later(.PUT, "/indexes/books/documents", "[{\"id\":2,\"title\":\"Emma, again\"}]");
    const other = try p.later(.POST, "/indexes", "{\"uid\":\"films\"}");
    const swapped = try p.later(.POST, "/swap-indexes", "[{\"indexes\":[\"books\",\"films\"]}]");
    const wrong = try p.later(.POST, "/indexes/none/documents/delete-batch", "[1]");
    try testing.expectEqual(@as(usize, 7), b.node.meili_queue.count.load(.acquire));
    try testing.expectEqual(@as(usize, 7), try p.files());
    try p.expectTask(added, &.{ "\"status\":\"enqueued\"", "\"type\":\"documentAdditionOrUpdate\"", "\"indexUid\":\"books\"", "\"startedAt\":null", "\"finishedAt\":null", "\"duration\":null" });
    try b.ask(200, .GET, "/tasks?statuses=enqueued,processing", "");
    try testing.expect(b.t.has("\"total\":7"));
    // It is searched as it was until then.
    try b.ask(200, .POST, "/indexes/books/search", "{\"q\":\"emma\"}");
    try testing.expect(b.t.has("\"title\":\"Emma\""));
    // One that is no write is not put off, nor one that is refused as it stands.
    try b.ask(400, .POST, "/indexes", "{");
    try server.expectStatus(401, try b.t.call(.POST, "/indexes/books/documents", "no-key", "[]"), &b.t);
    try b.ask(201, .POST, "/v1/keys", "{\"role\":\"admin\"}");
    var key: [51]u8 = undefined;
    @memcpy(&key, b.t.body[std.mem.indexOf(u8, b.t.body, "\"key\":\"").? + 7 ..][0..key.len]);
    try server.expectStatus(403, try b.t.call(.POST, "/dumps", &key, ""), &b.t);
    try testing.expectEqual(@as(usize, 7), try p.files());

    p.pause(false);
    b.node.meili_queue.settle();
    try testing.expectEqual(@as(usize, 0), try p.files());
    for ([_]u64{ settings, added, deleted, changed, other, swapped }) |task| try p.expectTask(task, &.{ "\"status\":\"succeeded\"", "\"error\":null" });
    try p.expectTask(added, &.{"\"indexedDocuments\":1"});
    try p.expectTask(deleted, &.{"\"deletedDocuments\":1"});
    try p.expectTask(wrong, &.{ "\"status\":\"failed\"", "\"code\":\"index_not_found\"" });
    // In the order they came in: what was deleted was put again after that, and then the
    // two indexes changed names.
    try b.ask(200, .POST, "/indexes/films/search", "{\"filter\":\"author = Austen AND year = 1817\"}");
    try testing.expect(b.t.has("Persuasion") and b.t.has("\"estimatedTotalHits\":1"));
    try b.ask(200, .GET, "/indexes/films/documents/2", "");
    try testing.expectEqualStrings("{\"id\":2,\"title\":\"Emma, again\"}", std.mem.trim(u8, b.t.body, "\n"));
    try b.ask(200, .GET, "/indexes/books/stats", "");
    try testing.expect(b.t.has("\"numberOfDocuments\":0"));
    // With nothing waiting, a write is done before it is answered again.
    try b.ask(202, .DELETE, "/indexes/films/documents/1", "");
    try b.ask(404, .GET, "/indexes/films/documents/1", "");
}

test "what was put off is gone on with after a restart, but for half a swap" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    try b.ask(202, .POST, "/indexes/books/documents", three_books);
    try b.ask(202, .POST, "/indexes", "{\"uid\":\"films\"}");
    p.pause(true);
    const first = try p.later(.POST, "/indexes/books/documents?primaryKey=id", "[{\"id\":4,\"author\":\"Austen\"}]");
    const second = try p.later(.POST, "/indexes/books/documents/delete-batch", "[1]");
    const swap = try p.later(.POST, "/swap-indexes", "[{\"indexes\":[\"books\",\"films\"]}]");
    const last = try p.later(.DELETE, "/indexes/films", "");
    p.pause(false);
    b.node.meili_queue.settle();
    for ([_]u64{ first, second, swap, last }) |task| try p.expectTask(task, &.{"\"status\":\"succeeded\""});

    // The same as files, as a node that was killed leaves them: one not begun, one that was
    // begun, a swap that was begun, and one of which there is no task.
    const io = testing.io;
    try b.ask(202, .POST, "/indexes/books/documents", three_books);
    try b.ask(202, .POST, "/indexes", "{\"uid\":\"films\"}");
    const extras = b.node.namespaces.get("default").?.meili.?;
    const base = extras.next_uid;
    const puts = [_]struct { Queue.Put, []const u8, []const u8 }{
        .{ .{ .method = .POST, .path = &.{ "indexes", "books", "documents" }, .content_type = "application/json", .kind = "documentAdditionOrUpdate", .index = "books", .enqueued_at = 5, .role = .write, .collections = "*" }, "[{\"id\":4,\"title\":\"Nana\",\"author\":\"Zola\"}]", "enqueued" },
        .{ .{ .method = .POST, .path = &.{"indexes"}, .kind = "indexCreation", .index = "films", .enqueued_at = 6, .role = .admin, .collections = "*" }, "{\"uid\":\"films\"}", "processing" },
        .{ .{ .method = .POST, .path = &.{"swap-indexes"}, .kind = "indexSwap", .enqueued_at = 7, .role = .admin, .collections = "*" }, "[{\"indexes\":[\"books\",\"films\"]}]", "processing" },
        .{ .{ .method = .DELETE, .path = &.{ "indexes", "books", "documents", "2" }, .kind = "documentDeletion", .index = "books", .enqueued_at = 8, .role = .write, .collections = "books" }, "", "" },
        .{ .{ .method = .DELETE, .path = &.{ "indexes", "books", "documents", "3" }, .kind = "documentDeletion", .index = "books", .enqueued_at = 9, .role = .write, .collections = "films" }, "", "enqueued" },
    };
    try b.tmp.dir.createDirPath(io, "node/default/.meili-queue");
    for (puts, 0..) |one, i| {
        const uid = base + i;
        const head = try std.json.Stringify.valueAlloc(testing.allocator, one[0], .{});
        defer testing.allocator.free(head);
        const bytes = try std.mem.concat(testing.allocator, u8, &.{ head, "\n", one[1] });
        defer testing.allocator.free(bytes);
        var buf: [80]u8 = undefined;
        try b.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "node/default/.meili-queue/{d}", .{uid}), .data = bytes });
        if (one[2].len == 0) continue;
        extras.mutex.lockUncancelable(io);
        defer extras.mutex.unlock(io);
        try extras.appendSavedTask(testing.allocator, .{ .uid = uid, .index_uid = one[0].index, .status = one[2], .kind = one[0].kind, .enqueued_at = one[0].enqueued_at });
        extras.noteLocked(b.node, &extras.tasks.items[extras.placeOf(uid).?], false);
    }
    // One that nothing is kept of, and half of a file.
    {
        extras.mutex.lockUncancelable(io);
        defer extras.mutex.unlock(io);
        try extras.appendSavedTask(testing.allocator, .{ .uid = base + 5, .status = "enqueued", .kind = "documentDeletion" });
        extras.noteLocked(b.node, &extras.tasks.items[extras.placeOf(base + 5).?], false);
    }
    try b.tmp.dir.writeFile(io, .{ .sub_path = "node/default/.meili-queue/99.tmp", .data = "{" });
    try p.restart();
    b.node.meili_queue.settle();
    try testing.expectEqual(@as(usize, 0), try p.files());
    try p.expectTask(base, &.{ "\"status\":\"succeeded\"", "\"enqueuedAt\":\"1970-01-01T00:00:05" });
    try p.expectTask(base + 1, &.{"\"status\":\"succeeded\""});
    try p.expectTask(base + 2, &.{ "\"status\":\"failed\"", "stopped as the indexes were swapped" });
    try p.expectTask(base + 3, &.{ "\"status\":\"succeeded\"", "\"type\":\"documentDeletion\"" });
    // The key it came with was for another index.
    try p.expectTask(base + 4, &.{ "\"status\":\"failed\"", "\"type\":\"auth\"" });
    try p.expectTask(base + 5, &.{"\"status\":\"failed\""});
    try b.ask(200, .GET, "/indexes/books/documents/4", "");
    try b.ask(404, .GET, "/indexes/books/documents/2", "");
    try b.ask(200, .GET, "/indexes/books/documents/3", "");
    try b.ask(202, .DELETE, "/indexes/films", "");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const next = try std.json.parseFromSliceLeaky(Value, arena.allocator(), b.t.body, .{});
    try testing.expectEqual(@as(i64, @intCast(base + 6)), next.object.get("taskUid").?.integer);
}

test "a node that closes leaves what it was at for the next start" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    try b.ask(202, .POST, "/indexes/books/documents", three_books);
    p.pause(true);
    const first = try p.later(.POST, "/indexes/books/documents", "[{\"id\":4,\"author\":\"Austen\"}]");
    const second = try p.later(.DELETE, "/indexes/books/documents/4", "");
    const held = p.hold("books");
    p.pause(false);
    try p.begun(first);
    // The one that does them is waiting for the index, and is told to stop.
    b.node.meili_queue.stop(testing.allocator);
    try testing.expectEqual(@as(usize, 2), try p.files());
    try p.expectTask(first, &.{ "\"status\":\"enqueued\"", "\"startedAt\":null" });
    PutOffBench.letGo(held);
    try p.restart();
    b.node.meili_queue.settle();
    for ([_]u64{ first, second }) |task| try p.expectTask(task, &.{"\"status\":\"succeeded\""});
    try b.ask(404, .GET, "/indexes/books/documents/4", "");
    try b.ask(200, .GET, "/indexes/books/documents/3", "");
}

test "what was put off can be canceled, and goes with its namespace" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    try b.ask(202, .POST, "/indexes/books/documents", three_books);
    p.pause(true);
    const first = try p.later(.POST, "/indexes/books/documents", "[{\"id\":4,\"author\":\"Austen\"}]");
    const held = p.hold("books");
    p.pause(false);
    try p.begun(first);
    try b.ask(200, .GET, "/indexes/books/stats", "");
    try testing.expect(b.t.has("\"isIndexing\":true"));
    const second = try p.later(.DELETE, "/indexes/books/documents/1", "");
    const third = try p.later(.DELETE, "/indexes/books/documents/3", "");
    // What is not done is not deleted.
    try b.ask(202, .DELETE, "/tasks?statuses=enqueued,processing", "");
    try p.expectTask(second, &.{"\"status\":\"enqueued\""});
    var buf: [80]u8 = undefined;
    try b.ask(202, .POST, try std.fmt.bufPrint(&buf, "/tasks/cancel?uids={d},{d}", .{ first, second }), "");
    try b.ask(200, .GET, "/tasks?types=taskCancelation", "");
    try testing.expect(b.t.has("\"matchedTasks\":2,\"canceledTasks\":1"));
    try p.expectTask(second, &.{ "\"status\":\"canceled\"", "\"canceledBy\":" });
    try b.ask(200, .GET, "/tasks?statuses=canceled", "");
    try testing.expect(b.t.has("\"total\":1"));
    try testing.expectEqual(@as(usize, 2), try p.files());
    PutOffBench.letGo(held);
    b.node.meili_queue.settle();
    for ([_]u64{ first, third }) |task| try p.expectTask(task, &.{"\"status\":\"succeeded\""});
    try b.ask(200, .GET, "/indexes/books/documents/1", "");
    try b.ask(404, .GET, "/indexes/books/documents/3", "");

    // One of a namespace that is dropped does nothing to the next of that name.
    const auth = [_]http.Header{ .{ .name = "Authorization", .value = "Bearer root-key" }, .{ .name = "X-Namespace", .value = "t" } };
    try b.ask(201, .PUT, "/v1/namespaces/t", "");
    try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, three_books), &b.t);
    p.pause(true);
    try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, "[{\"id\":4,\"author\":\"Austen\"}]"), &b.t);
    const theirs = b.node.namespaces.get("t").?.collections.get("books").?;
    _ = theirs.refs.fetchAdd(1, .acq_rel);
    theirs.writer.lockUncancelable(testing.io);
    p.pause(false);
    for (0..2) |_| try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, "[{\"id\":4,\"author\":\"Austen\"}]"), &b.t);
    // Another namespace's writes do not wait for it.
    try b.ask(202, .DELETE, "/indexes/books/documents/1", "");
    try b.ask(404, .GET, "/indexes/books/documents/1", "");
    try b.ask(200, .DELETE, "/v1/namespaces/t", "");
    try b.ask(201, .PUT, "/v1/namespaces/t", "");
    PutOffBench.letGo(theirs);
    b.node.meili_queue.settle();
    try server.expectStatus(200, try b.t.callWith(.GET, "/tasks", &auth, ""), &b.t);
    try testing.expect(b.t.has("\"total\":0"));
    try server.expectStatus(404, try b.t.callWith(.GET, "/indexes/books", &auth, ""), &b.t);
}

test "a write that has begun does nothing to the next namespace of the name of its own" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    const queue = &b.node.meili_queue;
    const auth = [_]http.Header{ .{ .name = "Authorization", .value = "Bearer root-key" }, .{ .name = "X-Namespace", .value = "t" } };
    // The next one has no such index, or has one with a document of its own.
    for ([_]bool{ false, true }) |has_one| {
        try b.ask(201, .PUT, "/v1/namespaces/t", "");
        try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, three_books), &b.t);
        queue.held.store(true, .release);
        defer queue.held.store(false, .release);
        try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, "[{\"id\":4,\"author\":\"Austen\"}]"), &b.t);
        for (0..10_000) |_| {
            try server.expectStatus(200, try b.t.callWith(.GET, "/tasks?statuses=processing", &auth, ""), &b.t);
            if (b.t.has("\"total\":1")) break;
            http.io.sleepMs(1);
        } else return error.TestTimeout;
        try b.ask(200, .DELETE, "/v1/namespaces/t", "");
        try b.ask(201, .PUT, "/v1/namespaces/t", "");
        if (has_one) try server.expectStatus(202, try b.t.callWith(.POST, "/indexes/books/documents", &auth, "[{\"id\":9,\"title\":\"Ulysses\"}]"), &b.t);
        queue.held.store(false, .release);
        queue.settle();
        if (has_one) {
            try server.expectStatus(200, try b.t.callWith(.GET, "/indexes/books/documents/9", &auth, ""), &b.t);
            try server.expectStatus(404, try b.t.callWith(.GET, "/indexes/books/documents/4", &auth, ""), &b.t);
        } else {
            try server.expectStatus(200, try b.t.callWith(.GET, "/tasks", &auth, ""), &b.t);
            try testing.expect(b.t.has("\"total\":0"));
            try server.expectStatus(404, try b.t.callWith(.GET, "/indexes/books", &auth, ""), &b.t);
        }
        try b.ask(200, .DELETE, "/v1/namespaces/t", "");
    }
}

test "a node that stopped half way through a swap has both indexes when it starts" {
    var p: PutOffBench = undefined;
    try p.init();
    defer p.b.deinit();
    const b = &p.b;
    const io = testing.io;
    for ([_]struct { [2][]const u8, []const u8, []const u8 }{
        // After its first step: as it was. After its second: as it was to be.
        .{ .{ "aside-x", "" }, "Dune", "Emma" },
        .{ .{ "aside-x", "b" }, "Emma", "Dune" },
    }) |case| {
        for ([_][2][]const u8{ .{ "aside-x", "Dune" }, .{ "b", "Emma" } }) |one| {
            var buf: [100]u8 = undefined;
            var target: [60]u8 = undefined;
            try b.ask(202, .POST, try std.fmt.bufPrint(&target, "/indexes/{s}/documents", .{one[0]}), try std.fmt.bufPrint(&buf, "[{{\"id\":1,\"title\":\"{s}\"}}]", .{one[1]}));
        }
        b.t.deinit();
        b.node.close();
        var dir = try b.tmp.dir.openDir(io, "node/default", .{});
        defer dir.close(io);
        try dir.rename("aside-x", dir, ".trade-aside-x.b", io);
        if (case[0][1].len > 0) try dir.rename("b", dir, "aside-x", io);
        b.node = try Node.open(testing.allocator, io, b.tmp.dir, "node", PutOffBench.options);
        b.t = server.Tester.init(b.node);
        try b.ask(200, .GET, "/indexes/aside-x/documents/1", "");
        try testing.expect(b.t.has(case[1]));
        try b.ask(200, .GET, "/indexes/b/documents/1", "");
        try testing.expect(b.t.has(case[2]));
        for ([_][]const u8{ "/indexes/aside-x", "/indexes/b" }) |one| try b.ask(202, .DELETE, one, "");
    }
}

test "a rebuild that was put off keeps all of a collection made by the node's own API, and what was changed while it waited" {
    const kind = "{\"name\":\"kind\",\"type\":\"keyword\"}";
    const price = "{\"name\":\"price\",\"type\":\"int\"}";
    const brand = "{\"name\":\"brand\",\"type\":\"keyword\"}";
    for (std.enums.values(server.NativeBench.Set)) |set| for ([_]bool{ false, true }) |meanwhile| {
        errdefer std.debug.print("set {s}, named while it waited: {}\n", .{ @tagName(set), meanwhile });
        var n: server.NativeBench = undefined;
        try n.init(true, if (meanwhile) .none else set);
        defer n.deinit();
        const queue = &n.b.node.meili_queue;
        n.b.node.options.rebuild_at_once = 0;
        queue.mutex.lock();
        queue.paused = true;
        queue.mutex.unlock();
        const before = n.b.node.namespaces.get("default").?.collections.get("c").?;
        try n.b.ask(202, .PATCH, "/indexes/c/settings", "{\"filterableAttributes\":[\"kind\",\"price\",\"brand\"]}");
        try n.b.ask(202, .PUT, "/indexes/c/settings/searchable-attributes", "[\"title\",\"brand\"]");
        try testing.expectEqual(@as(usize, 2), queue.count.load(.acquire));
        try testing.expect(before == n.b.node.namespaces.get("default").?.collections.get("c").?);
        if (meanwhile) switch (set) {
            .none => {},
            .synonyms => {
                try n.b.ask(200, .PUT, "/synonym_sets/s", "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"lamp\",\"lantern\"]}]}");
                try n.b.ask(200, .PATCH, "/collections/c", "{\"synonym_sets\":[\"s\"]}");
            },
            .curations => {
                try n.b.ask(200, .PUT, "/curation_sets/s", "{\"items\":[{\"id\":\"r\",\"rule\":{\"query\":\"lamp\",\"match\":\"exact\"},\"replace_query\":\"lantern\"}]}");
                try n.b.ask(200, .PATCH, "/collections/c", "{\"curation_sets\":[\"s\"]}");
            },
        };
        queue.mutex.lock();
        queue.paused = false;
        queue.mutex.unlock();
        queue.changed.broadcast();
        queue.settle();
        try n.b.ask(200, .GET, "/tasks?statuses=failed", "");
        try testing.expect(n.b.t.has("\"total\":0"));
        const parts = [_][]const u8{ "\"fields\":[\"title\",\"brand\"]", kind, price, brand };
        try n.described(&server.NativeBench.kept);
        try n.described(&parts);
        try n.works(true, set);
        try n.reopen();
        try n.described(&server.NativeBench.kept);
        try n.described(&parts);
        try n.reads(set);
    };
}
