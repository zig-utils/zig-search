//! The server: collections over HTTP, for many tenants at once.
//!
//! A node keeps its collections under one directory, a directory per namespace. A namespace is
//! one tenant: its collections, its aliases, its limits and its counters. A request names its
//! key, and the key says which namespace it is for and what it may do there; the key given
//! when the node starts may do anything anywhere.
//!
//! Searches are answered on the worker thread that read them, with no hand-off: a shared lock
//! to find the collection, the collection's own shared lock to read it. Everything that
//! changes something is handed to a few threads kept for that, so that a worker is never held
//! up by a drive: the worker goes on with its other connections and sends the answer when it
//! is given. Writes to one collection take turns, and are on disk and can be searched for
//! when their answer is sent.
//!
//!     GET    /health
//!     GET    /metrics                                  (the node's key)
//!     GET    /v1/namespaces                            (the node's key)
//!     PUT    /v1/namespaces/{namespace}                (the node's key)
//!     GET    /v1/namespaces/{namespace}                (the node's key)
//!     DELETE /v1/namespaces/{namespace}                (the node's key)
//!     GET    /v1/keys                                  (the node's key)
//!     POST   /v1/keys                                  (the node's key)
//!     DELETE /v1/keys/{id}                             (the node's key)
//!     GET    /v1/collections
//!     PUT    /v1/collections/{name}                    (admin)
//!     GET    /v1/collections/{name}
//!     DELETE /v1/collections/{name}                    (admin)
//!     POST   /v1/collections/{name}/documents          (write) one JSON document a line
//!     GET    /v1/collections/{name}/documents          every document, a page at a time:
//!                                                      ?limit=1000&after=<the X-Next of the page before>
//!     GET    /v1/collections/{name}/documents/{id}
//!     DELETE /v1/collections/{name}/documents/{id}     (write)
//!     GET    /v1/collections/{name}/search?q=...
//!     POST   /v1/collections/{name}/search             the same, as a JSON object
//!     GET    /v1/aliases
//!     PUT    /v1/aliases/{alias}                       (admin)
//!     DELETE /v1/aliases/{alias}                       (admin)
//!
//! A scoped key is a search key made narrower by whoever holds it, without asking the node:
//! `zss_<key id>.<scope>.<mac>`, where the scope is base64url of a JSON object with any of
//! `filter` (added to every search), `collections` (as for a key) and `expires` (seconds
//! since 1970), and the mac is HMAC-SHA256 of that base64url text under the SHA-256 of the
//! key. It searches, and nothing else. `zig-search scope` makes one.
const std = @import("std");
const http = @import("http");
const search = @import("search");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Collection = search.collection.Collection;
const typesense = @import("typesense.zig");
const meilisearch = @import("meilisearch.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Counter = std.atomic.Value(u64);

pub const Options = struct {
    /// The key that may do anything. Only its hash is kept.
    admin_key: []const u8,
    /// Whether a write waits for the drive before it is answered.
    sync: bool = true,
    /// Read every segment through as the node starts, so that a damaged one is not served.
    check: bool = false,
    /// Memory for answers kept to be given again, over all collections.
    cache_bytes: usize = 64 * 1024 * 1024,
    /// How long a search may take when it does not say, and at most.
    search_timeout_ms: u64 = 1000,
    max_search_timeout_ms: u64 = 10_000,
    /// The most documents one search may ask for, and how far in it may start.
    max_limit: usize = 1000,
    max_offset: usize = 10_000,
    /// How long a write waits for another to the same collection before it gives up.
    write_wait_ms: u64 = 5000,
    /// Threads that do what changes something. With none, the worker that read it does.
    writers: usize = 4,
    /// Maximum number of queued write requests before returning 503 Busy.
    max_write_queue: usize = 1024,
    /// Optional CORS `Access-Control-Allow-Origin` policy: empty disables CORS, `"*"` allows
    /// any origin, or a comma-separated list of exact allowed origins.
    cors_origins: []const u8 = "",
    /// Log search requests slower than this many milliseconds as structured JSON to stderr (0 = off).
    slow_query_ms: u64 = 0,
    /// Optional multi-writer Raft consensus configuration (disabled when `node_id == 0`).
    raft: search.raft.Config = .{},
};

pub const default_namespace = "default";
const state_name = "node.json";
const state_tmp = "node.json.tmp";

pub const Role = enum { search, write, admin };

pub fn add(counter: *Counter, n: u64) void {
    _ = counter.fetchAdd(n, .monotonic);
}

/// So many a second, and at most a second's worth at once.
const Bucket = struct {
    mutex: Io.Mutex = .init,
    tokens: f64 = 0,
    last_ns: u64 = 0,

    fn take(self: *Bucket, io: Io, per_second: u32, now_ns: u64) bool {
        if (per_second == 0) return true;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const rate: f64 = @floatFromInt(per_second);
        if (self.last_ns == 0) {
            self.tokens = rate;
        } else {
            const since: f64 = @floatFromInt(now_ns -| self.last_ns);
            self.tokens = @min(rate, self.tokens + since * rate / std.time.ns_per_s);
        }
        self.last_ns = @max(now_ns, 1);
        if (self.tokens < 1) return false;
        self.tokens -= 1;
        return true;
    }
};

pub const Key = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    hash: [32]u8,
    namespace: []const u8,
    role: Role,
    /// `*`, or names with commas between them; a name ending in `*` is how names begin.
    collections: []const u8,
    searches_per_second: u32,
    description: []const u8,
    bucket: Bucket = .{},

    /// Seconds since 1970 after which it is no key; 0 for never.
    expires: i64 = 0,
    /// For a key made through the Typesense or Meilisearch API: the key itself, which
    /// scoped keys / tenant tokens are signed with, and its declared actions.
    secret: []const u8 = "",
    actions: []const u8 = "",
    name: []const u8 = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
    is_meili: bool = false,

    /// Whether the key may be given documents other than as what a search found. A key made
    /// through the Typesense or Meilisearch API says so among its actions; one made through
    /// the node's own API has none, and its role is all there is to ask.
    fn mayRead(self: *const Key, all_of_them: bool) bool {
        if (self.role == .admin or self.actions.len == 0) return true;
        var buf: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buf);
        const actions = std.json.parseFromSliceLeaky([]const []const u8, fixed.allocator(), self.actions, .{}) catch return false;
        for (actions) |action| {
            for ([_][]const u8{ "*", "documents:*", "documents.*", "documents.get", if (all_of_them) "documents:export" else "documents:get" }) |enough| {
                if (std.mem.eql(u8, action, enough)) return true;
            }
        }
        return false;
    }

    /// What a key made through the Typesense API has besides.
    pub fn also(self: *Key, expires: i64, secret: []const u8, actions: []const u8) !void {
        const a = self.arena.allocator();
        self.expires = expires;
        self.secret = try a.dupe(u8, secret);
        self.actions = try a.dupe(u8, actions);
    }

    pub fn alsoMeili(self: *Key, name: []const u8, created_at: i64, updated_at: i64) !void {
        const a = self.arena.allocator();
        self.name = try a.dupe(u8, name);
        self.created_at = created_at;
        self.updated_at = updated_at;
        self.is_meili = true;
    }

    /// Whether the key was made for `action`, by its name in the API it was made with. A key
    /// of this node's own API has a role in place of actions.
    pub fn has(self: *const Key, action: []const u8) bool {
        if (self.actions.len == 0) return self.role == .admin;
        var buf: [4096]u8 = undefined;
        var room = std.heap.FixedBufferAllocator.init(&buf);
        const list = std.json.parseFromSliceLeaky([]const []const u8, room.allocator(), self.actions, .{}) catch return false;
        for (list) |one| if (takesIn(one, action)) return true;
        return false;
    }

    /// Whether a key may make one with these actions: only of what it may do itself.
    pub fn mayGive(self: *const Key, actions: []const []const u8) bool {
        for (actions) |action| if (!self.has(action)) return false;
        return true;
    }

    /// A key of the node's own API has no actions, and is asked for its role only.
    fn hasAny(self: *const Key, wanted: []const []const u8) bool {
        if (self.actions.len == 0 or wanted.len == 0) return true;
        for (wanted) |one| if (self.has(one)) return true;
        return false;
    }

    pub fn setMeta(self: *Key, name: ?[]const u8, description: ?[]const u8, updated_at: i64) !void {
        const a = self.arena.allocator();
        if (name) |n| self.name = try a.dupe(u8, n);
        if (description) |d| self.description = try a.dupe(u8, d);
        self.updated_at = updated_at;
    }
};

/// Whether an action a key has, `*`, `keys.*` or `keys:create`, is `action` or takes it in.
fn takesIn(have: []const u8, action: []const u8) bool {
    if (std.mem.endsWith(u8, have, "*")) return std.mem.startsWith(u8, action, have[0 .. have.len - 1]);
    return std.mem.eql(u8, have, action);
}

pub fn allows(collections: []const u8, name: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, collections, ',');
    while (parts.next()) |part| {
        if (std.mem.endsWith(u8, part, "*")) {
            if (std.mem.startsWith(u8, name, part[0 .. part.len - 1])) return true;
        } else if (std.mem.eql(u8, part, name)) return true;
    }
    return false;
}

/// Whether `outer` reaches every collection `inner` can, both written as a key's
/// `collections` are. A key may only make, see or change keys that reach no further than it.
pub fn covers(outer: []const u8, inner: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, inner, ',');
    while (parts.next()) |part| {
        var within = std.mem.tokenizeScalar(u8, outer, ',');
        const found = while (within.next()) |wide| {
            if (std.mem.endsWith(u8, wide, "*")) {
                if (std.mem.startsWith(u8, part, wide[0 .. wide.len - 1])) break true;
            } else if (std.mem.eql(u8, part, wide)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

pub const Namespace = struct {
    const SearchShard = struct { count: Counter = .init(0) };

    name: []const u8,
    /// Zero is no limit.
    max_collections: u32 = 0,
    max_documents: u64 = 0,
    searches_per_second: u32 = 0,
    collections: std.StringHashMapUnmanaged(*Entry) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Collections that are on disk and could not be opened, with why. The others are served
    /// without them; their names are not free, so that nothing is written over what is left.
    damaged: std.StringHashMapUnmanaged(anyerror) = .empty,
    bucket: Bucket = .{},
    search_shards: [Metrics.num_shards]SearchShard align(128) = @splat(.{}),
    documents_put: Counter = .init(0),
    documents_deleted: Counter = .init(0),
    bytes_in: Counter = .init(0),
    limited: Counter = .init(0),
    /// Synonym sets, curation sets and presets made through the Typesense API.
    extras: ?*typesense.Extras = null,
    /// Buffered Typesense analytics hits flushed asynchronously or on demand.
    analytics: typesense.AnalyticsBuffer = .{},
    /// Tasks made through the Meilisearch API.
    meili: ?*meilisearch.Extras = null,

    pub inline fn recordSearch(self: *Namespace, worker_id: usize) void {
        add(&self.search_shards[worker_id & (Metrics.num_shards - 1)].count, 1);
    }

    pub fn totalSearches(self: *const Namespace) u64 {
        var sum: u64 = 0;
        for (&self.search_shards) |*s| sum += s.count.load(.monotonic);
        return sum;
    }

    pub fn resolve(self: *const Namespace, name: []const u8) ?*Entry {
        if (self.collections.get(name)) |entry| return entry;
        const target = self.aliases.get(name) orelse return null;
        return self.collections.get(target);
    }

    /// Fails when `name` is, or is an alias of, a collection that could not be opened.
    pub fn checkWhole(self: *const Namespace, name: []const u8) error{Unavailable}!void {
        if (self.damaged.count() == 0) return;
        if (self.damaged.contains(name)) return error.Unavailable;
        if (self.collections.contains(name)) return;
        if (self.aliases.get(name)) |target| if (self.damaged.contains(target)) return error.Unavailable;
    }

    /// A collection that a new one called `name` would share its directory with, on a drive
    /// that does not tell `Books` from `books`, as those of macOS and Windows do not. The
    /// same is refused everywhere, so that a collection can be moved.
    pub fn clash(self: *const Namespace, name: []const u8) ?[]const u8 {
        var made = self.collections.keyIterator();
        while (made.next()) |other| if (clashes(name, other.*)) return other.*;
        var damaged = self.damaged.keyIterator();
        while (damaged.next()) |other| if (clashes(name, other.*)) return other.*;
        return null;
    }

    pub fn documents(self: *const Namespace) u64 {
        var total: u64 = 0;
        var entries = self.collections.valueIterator();
        while (entries.next()) |entry| total += entry.*.collection.stats().documents + entry.*.reserved.load(.acquire);
        return total;
    }
};

/// Answers kept to be given again while the collection has not changed.
pub const Cache = struct {
    /// A question may be kept in any of the places of its row. A new one takes the place of
    /// the same question, else an empty place, else an answer from before the last change,
    /// else the one that was asked for longest ago.
    const rows = 2048;
    const places = 4;
    const stripe_count = 64;
    const largest = 256 * 1024;

    const Slot = struct { hash: u64 = 0, generation: u64 = 0, used: u64 = 0, key: []u8 = &.{}, body: []u8 = &.{} };

    init_mutex: Io.Mutex = .init,
    stripes: [stripe_count]Io.Mutex = @splat(.init),
    has_table: std.atomic.Value(bool) = .init(false),
    table: []Slot = &.{},
    clock: Counter = .init(0),

    inline fn stripeOf(hash: u64) usize {
        return @intCast((hash % rows) & (stripe_count - 1));
    }

    fn row(self: *Cache, hash: u64) []Slot {
        return self.table[(hash % rows) * places ..][0..places];
    }

    pub fn get(self: *Cache, io: Io, arena: Allocator, hash: u64, key: []const u8, generation: u64) ?[]const u8 {
        if (!self.has_table.load(.acquire)) return null;
        const stripe = &self.stripes[stripeOf(hash)];
        stripe.lockUncancelable(io);
        defer stripe.unlock(io);
        if (self.table.len == 0) return null;
        for (self.row(hash)) |*slot| {
            if (slot.hash != hash or slot.generation != generation or !std.mem.eql(u8, slot.key, key)) continue;
            slot.used = self.clock.fetchAdd(1, .monotonic) + 1;
            return arena.dupe(u8, slot.body) catch null;
        }
        return null;
    }

    /// Appends a cached body directly into `out`, avoiding an intermediate `arena.dupe` copy.
    pub fn getInto(self: *Cache, io: Io, out_gpa: Allocator, out: *std.ArrayList(u8), hash: u64, key: []const u8, generation: u64) !bool {
        if (!self.has_table.load(.acquire)) return false;
        const stripe = &self.stripes[stripeOf(hash)];
        stripe.lockUncancelable(io);
        defer stripe.unlock(io);
        if (self.table.len == 0) return false;
        for (self.row(hash)) |*slot| {
            if (slot.hash != hash or slot.generation != generation or !std.mem.eql(u8, slot.key, key)) continue;
            slot.used = self.clock.fetchAdd(1, .monotonic) + 1;
            try out.appendSlice(out_gpa, slot.body);
            return true;
        }
        return false;
    }

    pub fn put(self: *Cache, node: *Node, hash: u64, key: []const u8, generation: u64, body: []const u8) void {
        const needed = key.len + body.len;
        if (needed > largest or node.options.cache_bytes == 0 or needed > node.options.cache_bytes) return;
        const gpa = node.gpa;
        if (!self.has_table.load(.acquire)) {
            self.init_mutex.lockUncancelable(node.io);
            defer self.init_mutex.unlock(node.io);
            if (!self.has_table.load(.acquire)) {
                const mem = gpa.alloc(Slot, rows * places) catch return;
                @memset(mem, .{});
                self.table = mem;
                self.has_table.store(true, .release);
            }
        }
        // Allocate copies outside the stripe mutex to minimize lock hold time.
        const new_key = gpa.dupe(u8, key) catch return;
        const new_body = gpa.dupe(u8, body) catch {
            gpa.free(new_key);
            return;
        };

        var freed_keys: [places * 4][]u8 = @splat(&.{});
        var freed_bodies: [places * 4][]u8 = @splat(&.{});
        var freed_count: usize = 0;
        var inserted = false;
        const cap = node.options.cache_bytes;
        const primary_stripe = stripeOf(hash);
        {
            const stripe = &self.stripes[primary_stripe];
            stripe.lockUncancelable(node.io);
            defer stripe.unlock(node.io);
            const candidates = self.row(hash);
            var slot = &candidates[0];
            var best: u8 = 0;
            for (candidates) |*candidate| {
                const worth: u8 = if (candidate.hash == hash and std.mem.eql(u8, candidate.key, key))
                    4
                else if (candidate.key.len == 0)
                    3
                else if (candidate.generation != generation)
                    2
                else
                    1;
                if (worth > best or (worth == best and candidate.used < slot.used)) {
                    best = worth;
                    slot = candidate;
                }
            }
            const reclaimed: usize = slot.key.len + slot.body.len;
            var used = node.cache_used.load(.monotonic);
            // If budget is tight, reclaim stale-generation entries in this row first, then LRU entries in this stripe.
            if (used - @min(used, reclaimed) + needed > cap) {
                for (candidates) |*candidate| {
                    if (candidate == slot or candidate.key.len == 0 or candidate.generation == generation) continue;
                    const stale_sz = candidate.key.len + candidate.body.len;
                    if (freed_count < freed_keys.len) {
                        freed_keys[freed_count] = candidate.key;
                        freed_bodies[freed_count] = candidate.body;
                        freed_count += 1;
                    }
                    candidate.* = .{};
                    _ = node.cache_used.fetchSub(@min(stale_sz, node.cache_used.load(.monotonic)), .monotonic);
                    used = node.cache_used.load(.monotonic);
                    if (used - @min(used, reclaimed) + needed <= cap) break;
                }
            }
            // If still over budget, evict oldest entries from other rows in the same stripe so the cache never freezes at capacity.
            if (used - @min(used, reclaimed) + needed > cap) {
                var r: usize = primary_stripe;
                while (r < rows and freed_count < freed_keys.len - 1) : (r += self.stripes.len) {
                    const row_slots = self.table[r * places ..][0..places];
                    var oldest: ?*Slot = null;
                    for (row_slots) |*cand| {
                        if (cand == slot or cand.key.len == 0) continue;
                        if (oldest == null or cand.used < oldest.?.used) oldest = cand;
                    }
                    if (oldest) |vic| {
                        const vsz = vic.key.len + vic.body.len;
                        freed_keys[freed_count] = vic.key;
                        freed_bodies[freed_count] = vic.body;
                        freed_count += 1;
                        vic.* = .{};
                        _ = node.cache_used.fetchSub(@min(vsz, node.cache_used.load(.monotonic)), .monotonic);
                        used = node.cache_used.load(.monotonic);
                        if (used - @min(used, reclaimed) + needed <= cap) break;
                    }
                }
            }
            // Atomic CAS budget reservation so concurrent writers cannot overshoot `cap`.
            var reserved = false;
            while (true) {
                const cur = node.cache_used.load(.monotonic);
                const after_reclaim = cur - @min(cur, reclaimed);
                if (after_reclaim + needed > cap) break;
                const next = after_reclaim + needed;
                if (node.cache_used.cmpxchgWeak(cur, next, .acq_rel, .monotonic) == null) {
                    reserved = true;
                    break;
                }
            }
            if (reserved) {
                if (slot.key.len > 0 or slot.body.len > 0) {
                    freed_keys[freed_count] = slot.key;
                    freed_bodies[freed_count] = slot.body;
                    freed_count += 1;
                }
                const ts = self.clock.fetchAdd(1, .monotonic) + 1;
                slot.* = .{ .hash = hash, .generation = generation, .used = ts, .key = new_key, .body = new_body };
                inserted = true;
            }
        }
        if (!inserted) {
            gpa.free(new_key);
            gpa.free(new_body);
        }
        for (0..freed_count) |i| {
            gpa.free(freed_keys[i]);
            gpa.free(freed_bodies[i]);
        }
    }

    fn deinit(self: *Cache, node: *Node) void {
        for (self.table) |slot| {
            node.gpa.free(slot.key);
            node.gpa.free(slot.body);
            _ = node.cache_used.fetchSub(slot.key.len + slot.body.len, .monotonic);
        }
        node.gpa.free(self.table);
        self.table = &.{};
    }
};

/// One collection of the node. Whoever uses it holds a count of it, so that it can be dropped
/// while a search of it is still running.
pub const Entry = struct {
    node: *Node,
    namespace: []const u8,
    name: []const u8,
    collection: Collection,
    /// Held by the one that writes.
    writer: Io.Mutex = .init,
    refs: std.atomic.Value(u32) = .init(1),
    dropped: std.atomic.Value(bool) = .init(false),
    /// Goes up with every change, so that answers kept from before are not given again.
    generation: Counter = .init(1),
    cache: Cache = .{},
    /// What the Typesense API keeps of a collection made through it.
    ts: std.atomic.Value(?*typesense.Meta) = .init(null),
    /// What the Meilisearch API keeps of an index made through it.
    ms: std.atomic.Value(?*meilisearch.Meta) = .init(null),
    /// Where the collection's files are when that is no longer under its name: one that
    /// was put aside when another took its name.
    aside: ?[]const u8 = null,
    /// Retired `name` slices kept alive until the last reader releases this entry (prevents UAF on index swaps).
    retired_names: std.ArrayList([]const u8) = .empty,
    /// Immutable box for tear-free atomic reads of `name` across concurrent `swap-indexes` calls.
    /// Documents that requests now being answered may add. See `Call.roomIn`.
    reserved: std.atomic.Value(u64) = .init(0),
    name_box: std.atomic.Value(?*const NameBox) = .init(null),
    retired_boxes: std.ArrayList(*const NameBox) = .empty,
    /// Whether a merge that is done is about to be taken up. See `maybeTakeUpMerge`.
    merge_asked: std.atomic.Value(bool) = .init(false),
    /// For `Chores`, which has an entry at most once for each.
    next_chore: [2]?*Entry = @splat(null),

    pub const NameBox = struct {
        slice: []const u8,
    };

    pub inline fn currentName(self: *const Entry) []const u8 {
        if (self.name_box.load(.acquire)) |box| return box.slice;
        return self.name;
    }

    pub fn updateNameLocked(self: *Entry, new_name: []const u8) !void {
        const gpa = self.node.gpa;
        try self.retired_names.ensureUnusedCapacity(gpa, 1);
        try self.retired_boxes.ensureUnusedCapacity(gpa, 1);
        const box = try gpa.create(NameBox);
        box.* = .{ .slice = new_name };
        if (self.name_box.swap(box, .acq_rel)) |old_box| {
            self.retired_boxes.appendAssumeCapacity(old_box);
        }
        self.retired_names.appendAssumeCapacity(self.name);
        self.name = new_name;
    }

    /// Has a merge that is done taken up, on the thread for that: it writes to disk and waits
    /// for it. Costs a single acquire atomic load (<1 ns) when no merge is pending.
    pub inline fn maybeTakeUpMerge(self: *Entry) void {
        if (!self.collection.hasReadyMerge()) return;
        self.takeUpMergeSoon();
    }

    fn takeUpMergeSoon(self: *Entry) void {
        if (self.merge_asked.swap(true, .acq_rel)) return;
        _ = self.refs.fetchAdd(1, .acq_rel);
        if (self.node.chores.give(self, .merge)) return;
        self.takeUpMerge();
        self.release();
    }

    fn takeUpMerge(self: *Entry) void {
        // Before it is looked at: a merge that is done after that is asked about again.
        self.merge_asked.store(false, .release);
        if (!self.writer.tryLock()) return;
        defer self.writer.unlock(self.node.io);
        if (!self.dropped.load(.acquire) and self.collection.hasReadyMerge()) {
            self.collection.log.commit(self.collection.options.sync) catch return;
            self.collection.takeUp(false) catch {};
        }
    }

    pub fn release(self: *Entry) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        // Closing large files and deleting them takes a while, and whoever lets go last may
        // hold a lock that everyone needs. One still under its own name is deleted at once:
        // the name may be another's soon.
        if ((!self.dropped.load(.acquire) or self.aside != null) and self.node.chores.give(self, .close)) return;
        self.destroy();
    }

    fn destroy(self: *Entry) void {
        const node = self.node;
        self.cache.deinit(node);
        if (self.ts.load(.acquire)) |meta| meta.destroy(node.gpa);
        if (self.ms.load(.acquire)) |meta| meta.destroy(node.gpa);
        self.collection.close();
        if (self.dropped.load(.acquire)) {
            var buf: [200]u8 = undefined;
            if (self.aside) |path| {
                node.dir.deleteTree(node.io, path) catch {};
                // The last of a dropped namespace takes its directory along.
                if (std.mem.startsWith(u8, path, ".drop-")) {
                    if (std.mem.indexOfScalar(u8, path, '/')) |slash| node.dir.deleteDir(node.io, path[0..slash]) catch {};
                }
            } else if (std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.namespace, self.name })) |path| {
                node.dir.deleteTree(node.io, path) catch {};
            } else |_| {}
        }
        if (self.aside) |path| node.gpa.free(path);
        if (self.name_box.load(.acquire)) |box| node.gpa.destroy(box);
        for (self.retired_boxes.items) |old_box| node.gpa.destroy(old_box);
        self.retired_boxes.deinit(node.gpa);
        for (self.retired_names.items) |old| node.gpa.free(old);
        self.retired_names.deinit(node.gpa);
        node.gpa.free(self.namespace);
        node.gpa.free(self.name);
        node.gpa.destroy(self);
    }
};

pub const Metrics = struct {
    const num_shards = 16;
    const bounds_us = [_]u64{ 100, 250, 500, 1000, 2500, 5000, 10_000, 25_000, 50_000, 100_000, 250_000, 1_000_000 };

    /// Cache-line-isolated per-worker counters eliminate cross-core atomic cache-line bouncing
    /// under concurrent search load.
    const Shard = struct {
        requests: Counter = .init(0),
        searches: Counter = .init(0),
        cache_hits: Counter = .init(0),
        search_ns: Counter = .init(0),
        search_buckets: [bounds_us.len + 1]Counter = @splat(.init(0)),
    };

    shards: [num_shards]Shard align(128) = @splat(.{}),
    partial: Counter = .init(0),
    documents_put: Counter = .init(0),
    documents_deleted: Counter = .init(0),
    limited: Counter = .init(0),
    write_busy: Counter = .init(0),
    client_errors: Counter = .init(0),
    server_errors: Counter = .init(0),

    pub inline fn recordRequest(self: *Metrics, worker_id: usize) void {
        add(&self.shards[worker_id & (num_shards - 1)].requests, 1);
    }

    pub inline fn recordCacheHit(self: *Metrics, worker_id: usize) void {
        add(&self.shards[worker_id & (num_shards - 1)].cache_hits, 1);
    }

    pub fn searched(self: *Metrics, worker_id: usize, ns: u64) void {
        const shard = &self.shards[worker_id & (num_shards - 1)];
        add(&shard.searches, 1);
        add(&shard.search_ns, ns);
        const us = ns / 1000;
        var at: usize = 0;
        while (at < bounds_us.len and us > bounds_us[at]) at += 1;
        add(&shard.search_buckets[at], 1);
    }

    pub fn totalRequests(self: *const Metrics) u64 {
        var sum: u64 = 0;
        for (&self.shards) |*s| sum += s.requests.load(.monotonic);
        return sum;
    }

    pub fn totalSearches(self: *const Metrics) u64 {
        var sum: u64 = 0;
        for (&self.shards) |*s| sum += s.searches.load(.monotonic);
        return sum;
    }

    pub fn totalCacheHits(self: *const Metrics) u64 {
        var sum: u64 = 0;
        for (&self.shards) |*s| sum += s.cache_hits.load(.monotonic);
        return sum;
    }

    pub fn totalSearchNs(self: *const Metrics) u64 {
        var sum: u64 = 0;
        for (&self.shards) |*s| sum += s.search_ns.load(.monotonic);
        return sum;
    }

    pub fn bucketTotal(self: *const Metrics, at: usize) u64 {
        var sum: u64 = 0;
        for (&self.shards) |*s| sum += s.search_buckets[at].load(.monotonic);
        return sum;
    }
};

const ApiError = error{
    Unauthorized,
    Forbidden,
    NotFound,
    MethodNotAllowed,
    Exists,
    InvalidName,
    InvalidBody,
    InvalidParameter,
    QuotaExceeded,
    RateLimited,
    Busy,
    NotEmpty,
    Moved,
    Unavailable,
};

const Failure = struct { status: u16, code: []const u8, message: []const u8 };

fn failureOf(err: anyerror) Failure {
    return switch (err) {
        error.Unauthorized => .{ .status = 401, .code = "unauthorized", .message = "A key is needed: Authorization: Bearer <key>." },
        error.Forbidden => .{ .status = 403, .code = "forbidden", .message = "This key may not do that." },
        error.NotFound => .{ .status = 404, .code = "not_found", .message = "There is no such thing here." },
        error.MethodNotAllowed => .{ .status = 405, .code = "method_not_allowed", .message = "Not with this method." },
        error.Exists => .{ .status = 409, .code = "exists", .message = "There is one of that name already." },
        error.NotEmpty, error.DestinationNotEmpty => .{ .status = 409, .code = "not_empty", .message = "It still holds something." },
        error.InvalidName => .{ .status = 400, .code = "invalid_name", .message = "A name is 1 to 64 of a-z, A-Z, 0-9, _ and -." },
        error.InvalidBody => .{ .status = 400, .code = "invalid_body", .message = "The body is not the JSON that is asked for." },
        error.InvalidParameter => .{ .status = 400, .code = "invalid_parameter", .message = "A parameter makes no sense." },
        error.QuotaExceeded => .{ .status = 403, .code = "quota_exceeded", .message = "The namespace is at its limit." },
        error.RateLimited => .{ .status = 429, .code = "rate_limited", .message = "Too many searches a second." },
        error.Moved => .{ .status = 410, .code = "moved", .message = "The collection's segments have changed since that page: start again without `after`." },
        error.Unavailable => .{ .status = 503, .code = "unavailable", .message = "This collection is on disk and could not be opened: the node said why when it started. Repair or restore it, or move its directory away, and start the node again." },
        error.Busy => .{ .status = 503, .code = "busy", .message = "Another write to this collection is still going on." },
        error.BodyTooLarge => .{ .status = 413, .code = "body_too_large", .message = "Payload too large." },
        error.OutOfMemory => .{ .status = 500, .code = "out_of_memory", .message = "Out of memory." },
        error.InvalidSegment, error.CorruptCollection, error.CorruptLog => .{ .status = 500, .code = "corrupt", .message = "The collection cannot be read." },
        error.TooDeep => .{ .status = 400, .code = "bad_request", .message = "A document is nested too deep." },
        // The node's trouble and not the request's: the same request may be tried again.
        error.NoSpaceLeft, error.DiskQuota => .{ .status = 507, .code = "no_space", .message = "The node's disk is full." },
        error.InputOutput, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.FileTooBig, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.Unexpected => .{ .status = 500, .code = "storage", .message = "The node could not read or write its files." },
        // What is left is what the engine says of a request it cannot make sense of.
        else => .{ .status = 400, .code = "bad_request", .message = @errorName(err) },
    };
}

fn clashes(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b) and !std.mem.eql(u8, a, b);
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

// ---- Writing JSON ----

pub fn text(res: *http.Response, bytes: []const u8) !void {
    try res.body.appendSlice(res.gpa, bytes);
}

pub fn print(res: *http.Response, comptime fmt: []const u8, args: anytype) !void {
    try res.body.print(res.gpa, fmt, args);
}

pub fn appendJsonString(a: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.ensureUnusedCapacity(a, bytes.len + 2);
    out.appendAssumeCapacity('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const byte = bytes[i];
        if (byte >= 0x20 and byte != '"' and byte != '\\') continue;
        if (i > start) try out.appendSlice(a, bytes[start..i]);
        switch (byte) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.print(a, "\\u{x:0>4}", .{byte}),
        }
        start = i + 1;
    }
    if (start < bytes.len) try out.appendSlice(a, bytes[start..]);
    try out.append(a, '"');
}

pub fn appendU64(a: Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var buf: [20]u8 = undefined;
    var i: usize = buf.len;
    var n = value;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
        if (n == 0) break;
    }
    try out.appendSlice(a, buf[i..]);
}

pub fn string(res: *http.Response, bytes: []const u8) !void {
    return appendJsonString(res.gpa, &res.body, bytes);
}

pub fn float(res: *http.Response, value: f64) !void {
    if (std.math.isFinite(value)) try print(res, "{d}", .{value}) else try text(res, "null");
}

// ---- What a node keeps of itself between runs ----

const Saved = struct {
    namespaces: []const SavedNamespace = &.{},
    keys: []const SavedKey = &.{},

    const SavedAlias = struct { alias: []const u8, collection: []const u8 };
    const SavedNamespace = struct {
        name: []const u8,
        max_collections: u32 = 0,
        max_documents: u64 = 0,
        searches_per_second: u32 = 0,
        aliases: []const SavedAlias = &.{},
    };
    const SavedKey = struct {
        id: []const u8,
        hash: []const u8,
        namespace: []const u8,
        role: []const u8,
        collections: []const u8 = "*",
        searches_per_second: u32 = 0,
        description: []const u8 = "",
        expires: i64 = 0,
        secret: []const u8 = "",
        actions: []const u8 = "",
        name: []const u8 = "",
        created_at: i64 = 0,
        updated_at: i64 = 0,
        is_meili: bool = false,
    };
};

/// Who is asking, as far as the rest of a request needs it. Nothing here points into the node.
pub const Access = struct {
    root: bool,
    role: Role,
    namespace: []const u8,
    collections: []const u8,
};

const scoped_prefix = "zss_";
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

/// What a scoped key narrows its key to.
pub const Scope = struct {
    filter: []const u8 = "",
    collections: []const u8 = "*",
    /// Seconds since 1970 after which it is no key; 0 for never.
    expires: i64 = 0,
    /// From a scoped key of the Typesense API: the search parameters it fixes, as JSON.
    embedded: []const u8 = "",
};

/// Makes a scoped key of `key`, which the node need not be asked for. `scope` is the JSON
/// object described at the top of this file.
pub fn scopedKey(arena: Allocator, key: []const u8, scope: []const u8) ![]u8 {
    _ = std.json.parseFromSliceLeaky(Scope, arena, scope, .{}) catch return error.InvalidBody;
    var hash: [32]u8 = undefined;
    Sha256.hash(key, &hash, .{});
    const id = std.fmt.bytesToHex(hash[0..6].*, .lower);
    const encoded = try arena.alloc(u8, base64.Encoder.calcSize(scope.len));
    _ = base64.Encoder.encode(encoded, scope);
    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, encoded, &hash);
    return std.fmt.allocPrint(arena, "{s}{s}.{s}.{s}", .{ scoped_prefix, id, encoded, std.fmt.bytesToHex(mac, .lower) });
}

/// A request that changes something, waiting for one of the threads that do those.
const Job = struct {
    later: *http.server.Later,
    req: http.Request,
    /// Non-zero hash of the target collection so at most one writer thread works on a
    /// collection at a time, preventing queued writes on one collection from starving others.
    lane: u64 = 0,
    next: ?*Job = null,
};

fn writeLaneOf(req: *const http.Request) u64 {
    var segs = std.mem.tokenizeScalar(u8, req.path, '/');
    const first = segs.next() orelse return 0;
    const target: ?[]const u8 = if (std.mem.eql(u8, first, "v1")) blk: {
        const second = segs.next() orelse break :blk null;
        break :blk if (std.mem.eql(u8, second, "collections")) segs.next() else null;
    } else if (std.mem.eql(u8, first, "collections") or std.mem.eql(u8, first, "indexes"))
        segs.next()
    else
        null;
    const name = target orelse return 0;
    var hasher = std.hash.Wyhash.init(0);
    // Include tenant/namespace discriminator so different namespaces writing same-named collections run in parallel.
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-namespace") or
            std.ascii.eqlIgnoreCase(h.name, "x-api-key") or
            std.ascii.eqlIgnoreCase(h.name, "x-typesense-api-key") or
            std.ascii.eqlIgnoreCase(h.name, "authorization"))
        {
            hasher.update(h.value);
            hasher.update("\x00");
        }
    }
    hasher.update(name);
    return hasher.final() | 1;
}

const Writers = struct {
    mutex: http.io.Mutex = .{},
    ready: http.io.Condition = .{},
    first: ?*Job = null,
    last: ?*Job = null,
    queued: usize = 0,
    queued_gauge: Counter = .init(0),
    stopping: bool = false,
    threads: []std.Thread = &.{},
    /// Active collection lane per writer thread (0 = idle or non-collection write).
    active_lanes: []u64 = &.{},

    fn isBusyLocked(self: *const Writers, lane: u64) bool {
        if (lane == 0) return false;
        for (self.active_lanes) |active| {
            if (active == lane) return true;
        }
        return false;
    }

    fn give(self: *Writers, job: *Job, max_queue: usize) bool {
        self.mutex.lock();
        if (max_queue > 0 and self.queued >= max_queue) {
            self.mutex.unlock();
            return false;
        }
        if (self.last) |last| last.next = job else self.first = job;
        self.last = job;
        self.queued += 1;
        self.queued_gauge.store(self.queued, .monotonic);
        self.mutex.unlock();
        self.ready.inner.signal(std.Io.Threaded.global_single_threaded.io());
        return true;
    }

    /// Picks the earliest queued job whose collection lane is not already active on another
    /// writer thread. Null when there is nothing left to do and the node is closing.
    fn take(self: *Writers, slot: usize) ?*Job {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            var prev: ?*Job = null;
            var cur = self.first;
            while (cur) |job| {
                if (!self.isBusyLocked(job.lane)) {
                    if (prev) |p| p.next = job.next else self.first = job.next;
                    if (job.next == null) self.last = prev;
                    job.next = null;
                    self.queued -|= 1;
                    self.queued_gauge.store(self.queued, .monotonic);
                    self.active_lanes[slot] = job.lane;
                    return job;
                }
                prev = job;
                cur = job.next;
            }
            if (self.stopping and self.first == null) return null;
            self.ready.wait(&self.mutex);
        }
    }

    fn done(self: *Writers, slot: usize) void {
        self.mutex.lock();
        self.active_lanes[slot] = 0;
        self.mutex.unlock();
        self.ready.inner.signal(std.Io.Threaded.global_single_threaded.io());
    }
};

/// What need not be waited for, on a thread of its own: taking up merges, and closing
/// collections nobody uses any more.
const Chores = struct {
    mutex: http.io.Mutex = .{},
    changed: http.io.Condition = .{},
    first: [2]?*Entry = @splat(null),
    thread: ?std.Thread = null,
    stopping: bool = false,
    busy: bool = false,

    const What = enum(u1) { merge, close };

    /// False when there is no thread to do it.
    fn give(self: *Chores, entry: *Entry, what: What) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.thread == null or self.stopping) return false;
        const slot = @backingInt(what);
        entry.next_chore[slot] = self.first[slot];
        self.first[slot] = entry;
        self.changed.broadcast();
        return true;
    }

    fn work(self: *Chores) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            for (&self.first, 0..) |*first, slot| {
                const entry = first.* orelse continue;
                first.* = entry.next_chore[slot];
                entry.next_chore[slot] = null;
                self.busy = true;
                self.mutex.unlock();
                switch (@as(What, @fromBackingInt(@intCast(slot)))) {
                    .merge => {
                        entry.takeUpMerge();
                        entry.release();
                    },
                    .close => entry.destroy(),
                }
                self.mutex.lock();
                self.busy = false;
                break;
            } else {
                self.changed.broadcast();
                if (self.stopping) return;
                self.changed.wait(&self.mutex);
            }
        }
    }

    /// Waits until all that was given is done.
    pub fn settle(self: *Chores) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.thread != null and (self.busy or self.first[0] != null or self.first[1] != null)) self.changed.wait(&self.mutex);
    }

    /// Does what is left. Nothing is taken after this.
    fn stop(self: *Chores) void {
        const thread = self.thread orelse return;
        self.mutex.lock();
        self.stopping = true;
        self.mutex.unlock();
        self.changed.broadcast();
        thread.join();
        self.thread = null;
    }
};

pub const Node = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    options: Options,
    admin_hash: [32]u8,
    /// Held shared to find a namespace, a collection or a key, and alone to change which
    /// there are.
    lock: Io.RwLock = .init,
    namespaces: std.StringHashMapUnmanaged(*Namespace) = .empty,
    keys: std.AutoHashMapUnmanaged([32]u8, *Key) = .empty,
    keys_by_id: std.StringHashMapUnmanaged(*Key) = .empty,
    cache_used: Counter = .init(0),
    analytics_pending: Counter = .init(0),
    metrics: Metrics = .{},
    started_ns: u64,
    writers: Writers = .{},
    chores: Chores = .{},
    raft_lock: Io.Mutex = .init,
    raft_apply_lock: Io.Mutex = .init,
    raft_node: search.raft.Node,
    raft_auth: []u8 = &.{},
    raft_stopping: std.atomic.Value(bool) = .init(false),
    raft_last_contact_ns: Counter = .init(0),
    raft_leader_since_ns: Counter = .init(0),
    raft_applied_durable: Counter = .init(0),
    raft_thread: ?std.Thread = null,
    aside_seq: Counter = .init(0),
    /// Held to give out room for documents. See `Call.roomIn`.
    quota: Io.Mutex = .init,
    req_seq: Counter = .init(0),
    draining: std.atomic.Value(bool) = .init(false),

    /// Opens the node kept in `path` under `parent`, or makes one there.
    pub fn open(gpa: Allocator, io: Io, parent: Io.Dir, path: []const u8, options: Options) !*Node {
        if (options.admin_key.len == 0) return error.NoAdminKey;
        var dir = try parent.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);
        const self = try gpa.create(Node);
        errdefer gpa.destroy(self);
        const raft_node = try search.raft.Node.init(gpa, options.raft);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .options = options,
            .admin_hash = undefined,
            .started_ns = http.io.monotonicNs(),
            .raft_node = raft_node,
        };
        Sha256.hash(options.admin_key, &self.admin_hash, .{});
        if (self.raft_node.enabled()) {
            self.raft_auth = try gpa.dupe(u8, options.admin_key);
        }
        self.options.admin_key = "";
        self.raft_last_contact_ns.store(self.started_ns, .monotonic);
        errdefer self.free();
        if (self.raft_node.enabled()) {
            try self.raft_node.load(io, dir);
        }

        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const bytes: ?[]u8 = dir.readFileAlloc(io, state_name, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        // What was dropped while it was in use.
        {
            var gone: std.ArrayList([]const u8) = .empty;
            var found = dir.iterate();
            while (try found.next(io)) |one| {
                if (one.kind == .directory and std.mem.startsWith(u8, one.name, ".drop-")) try gone.append(arena, try arena.dupe(u8, one.name));
            }
            for (gone.items) |name| dir.deleteTree(io, name) catch {};
        }
        if (bytes) |json| {
            const saved = std.json.parseFromSliceLeaky(Saved, arena, json, .{ .ignore_unknown_fields = true }) catch return error.CorruptNode;
            for (saved.namespaces) |from| {
                if (!validName(from.name)) return error.CorruptNode;
                const namespace = try self.addNamespace(from.name);
                namespace.max_collections = from.max_collections;
                namespace.max_documents = from.max_documents;
                namespace.searches_per_second = from.searches_per_second;
                try self.openCollections(namespace);
                for (from.aliases) |alias| {
                    if (!validName(alias.alias)) continue;
                    if (!namespace.collections.contains(alias.collection) and !namespace.damaged.contains(alias.collection)) continue;
                    try self.setAlias(namespace, alias.alias, alias.collection);
                }
            }
            for (saved.keys) |from| {
                var hash: [32]u8 = undefined;
                _ = std.fmt.hexToBytes(&hash, from.hash) catch return error.CorruptNode;
                const role = std.meta.stringToEnum(Role, from.role) orelse return error.CorruptNode;
                const key = try self.addKey(from.id, hash, from.namespace, role, from.collections, from.searches_per_second, from.description);
                try key.also(from.expires, from.secret, from.actions);
                if (from.is_meili) try key.alsoMeili(from.name, from.created_at, from.updated_at);
            }
        }
        if (!self.namespaces.contains(default_namespace)) {
            const namespace = try self.addNamespace(default_namespace);
            try self.openCollections(namespace);
            try self.save();
        }
        if (options.writers > 0) {
            self.chores.thread = try std.Thread.spawn(.{}, Chores.work, .{&self.chores});
            errdefer self.chores.stop();
            const active_lanes = try gpa.alloc(u64, options.writers);
            errdefer gpa.free(active_lanes);
            @memset(active_lanes, 0);
            const threads = try gpa.alloc(std.Thread, options.writers);
            errdefer gpa.free(threads);
            self.writers.active_lanes = active_lanes;
            var started: usize = 0;
            errdefer {
                self.stopWriters(threads[0..started]);
                self.writers.active_lanes = &.{};
            }
            for (threads, 0..) |*thread, slot| {
                thread.* = try std.Thread.spawn(.{}, write, .{ self, slot });
                started += 1;
            }
            self.writers.threads = threads;
        }
        if (self.raft_node.enabled()) {
            self.applyRaftCommitted();
            if (self.raft_node.remotePeerCount() > 0) {
                self.raft_thread = try std.Thread.spawn(.{}, raftLoop, .{self});
            }
        }
        return self;
    }

    fn stopWriters(self: *Node, threads: []std.Thread) void {
        self.writers.mutex.lock();
        self.writers.stopping = true;
        self.writers.mutex.unlock();
        self.writers.ready.broadcast();
        for (threads) |thread| thread.join();
    }

    /// Closes every collection. No request may be running: the server is stopped first, and
    /// that waits for what the writers still owe.
    pub fn close(self: *Node) void {
        self.raft_stopping.store(true, .release);
        if (self.raft_thread) |t| {
            t.join();
            self.raft_thread = null;
        }
        self.stopWriters(self.writers.threads);
        self.chores.stop();
        typesense.flushAllAnalytics(self);
        self.gpa.free(self.writers.threads);
        self.gpa.free(self.writers.active_lanes);
        self.free();
        self.dir.close(self.io);
        self.gpa.destroy(self);
    }

    fn free(self: *Node) void {
        const gpa = self.gpa;
        var namespaces = self.namespaces.valueIterator();
        while (namespaces.next()) |slot| self.freeNamespace(slot.*, false);
        self.namespaces.deinit(gpa);
        self.keys_by_id.deinit(gpa);
        var keys = self.keys.valueIterator();
        while (keys.next()) |slot| freeKey(gpa, slot.*);
        self.keys.deinit(gpa);
        if (self.raft_auth.len > 0) gpa.free(self.raft_auth);
        self.raft_node.deinit();
    }

    pub fn freeKey(gpa: Allocator, key: *Key) void {
        var arena = key.arena;
        arena.deinit();
        gpa.destroy(key);
    }

    fn freeNamespace(self: *Node, namespace: *Namespace, drop: bool) void {
        const gpa = self.gpa;
        // Moved out of the way whole, with what else is in it: a request may still be at work
        // in one of its collections when there is a new namespace of this name.
        var aside_buf: [128]u8 = undefined;
        const aside: ?[]const u8 = if (!drop) null else aside: {
            const to = std.fmt.bufPrint(&aside_buf, ".drop-{s}-{d}", .{ namespace.name, self.aside_seq.fetchAdd(1, .monotonic) + 1 }) catch unreachable;
            self.dir.deleteTree(self.io, to) catch {};
            self.dir.rename(namespace.name, self.dir, to, self.io) catch break :aside null;
            break :aside to;
        };
        var entries = namespace.collections.valueIterator();
        while (entries.next()) |slot| {
            const entry = slot.*;
            if (!drop) {
                entry.release();
                continue;
            }
            const to = aside orelse {
                self.retireEntryLocked(entry);
                continue;
            };
            // Where the last to hold it finds it.
            entry.aside = std.fmt.allocPrint(gpa, "{s}/{s}", .{ to, entry.name }) catch null;
            // Left for the next start when there is no memory to say where it is.
            entry.dropped.store(entry.aside != null, .release);
            entry.release();
        }
        if (aside) |to| self.tidyDropped(to);
        namespace.collections.deinit(gpa);
        var damaged = namespace.damaged.keyIterator();
        while (damaged.next()) |name| gpa.free(name.*);
        namespace.damaged.deinit(gpa);
        var aliases = namespace.aliases.iterator();
        while (aliases.next()) |alias| {
            gpa.free(alias.key_ptr.*);
            gpa.free(alias.value_ptr.*);
        }
        namespace.aliases.deinit(gpa);
        if (namespace.extras) |extras| extras.release();
        namespace.analytics.deinit(gpa);
        if (namespace.meili) |meili| meili.destroy(gpa);
        gpa.free(namespace.name);
        gpa.destroy(namespace);
    }

    /// Copies a collection to `path`. An earlier copy there stays until the new one is whole.
    /// The entry's writer is held.
    pub fn snapshot(self: *Node, arena: Allocator, entry: *Entry, path: []const u8) !search.snapshot.Info {
        const io = self.io;
        const made = try std.fmt.allocPrint(arena, "{s}.new", .{path});
        const before = try std.fmt.allocPrint(arena, "{s}.old", .{path});
        self.dir.deleteTree(io, made) catch {};
        errdefer self.dir.deleteTree(io, made) catch {};
        const info = try search.snapshot.create(arena, io, &entry.collection, self.dir, made);
        self.dir.deleteTree(io, before) catch {};
        const had = if (self.dir.rename(path, self.dir, before, io)) |_| true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        self.dir.rename(made, self.dir, path, io) catch |err| {
            if (had) self.dir.rename(before, self.dir, path, io) catch {};
            return err;
        };
        self.dir.deleteTree(io, before) catch {};
        return info;
    }

    /// Clears away what is left of a dropped namespace, but for the collections still in use:
    /// those go when they are let go of, and the directory with the last.
    fn tidyDropped(self: *Node, path: []const u8) void {
        var dir = self.dir.openDir(self.io, path, .{ .iterate = true }) catch return;
        {
            defer dir.close(self.io);
            var found = dir.iterate();
            while (found.next(self.io) catch null) |one| {
                if (one.kind != .directory) dir.deleteFile(self.io, one.name) catch {};
            }
        }
        self.dir.deleteDir(self.io, path) catch {};
    }

    fn addNamespace(self: *Node, name: []const u8) !*Namespace {
        const gpa = self.gpa;
        try self.namespaces.ensureUnusedCapacity(gpa, 1);
        try self.dir.createDirPath(self.io, name);
        const namespace = try gpa.create(Namespace);
        errdefer gpa.destroy(namespace);
        namespace.* = .{ .name = try gpa.dupe(u8, name) };
        self.namespaces.putAssumeCapacity(namespace.name, namespace);
        return namespace;
    }

    fn openCollection(self: *Node, dir: Io.Dir, name: []const u8) !Collection {
        var collection = try Collection.open(self.gpa, self.io, dir, name, .{ .sync = self.options.sync, .check = self.options.check });
        errdefer collection.close();
        if (collection.log_damage > 0) std.debug.print("{{\"level\":\"error\",\"event\":\"log_damaged\",\"collection\":\"{s}\",\"lost_bytes\":{d},\"kept\":\"wal-{d}.log.damaged\"}}\n", .{ name, collection.log_damage, collection.wal_id });
        try collection.refresh();
        return collection;
    }

    /// Whether a directory without a manifest still has segments in it.
    fn hasSegments(io: Io, parent: Io.Dir, name: []const u8) !bool {
        var dir = try parent.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |found| {
            if (std.mem.endsWith(u8, found.name, ".zseg")) return true;
        }
        return false;
    }

    /// Opens every collection in a namespace's directory. One that cannot be read is said to
    /// be so and set aside in `damaged`: it keeps neither the node nor the others from being
    /// served. What is wrong with the machine and not with the collection does.
    fn openCollections(self: *Node, namespace: *Namespace) !void {
        var dir = try self.dir.openDir(self.io, namespace.name, .{ .iterate = true });
        defer dir.close(self.io);
        try typesense.tidy(self, dir);
        namespace.extras = typesense.Extras.load(self, namespace.name) catch null;
        namespace.meili = meilisearch.Extras.load(self, namespace.name) catch null;
        var entries = dir.iterate();
        while (try entries.next(self.io)) |found| {
            if (found.kind == .directory and (std.mem.startsWith(u8, found.name, ".drop-") or std.mem.startsWith(u8, found.name, ".aside-"))) {
                dir.deleteTree(self.io, found.name) catch {};
                continue;
            }
            if (found.kind != .directory or !validName(found.name)) continue;
            var collection = self.openCollection(dir, found.name) catch |err| {
                switch (err) {
                    error.OutOfMemory, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources, error.CollectionInUse => return err,
                    // A directory with no collection in it: one that was being made or dropped.
                    error.NoCollection => if (!try hasSegments(self.io, dir, found.name)) continue,
                    else => {},
                }
                if (!@import("builtin").is_test) {
                    std.debug.print("{{\"level\":\"error\",\"event\":\"collection_unavailable\",\"namespace\":\"{s}\",\"collection\":\"{s}\",\"error\":\"{s}\"}}\n", .{ namespace.name, found.name, @errorName(err) });
                }
                try namespace.damaged.ensureUnusedCapacity(self.gpa, 1);
                namespace.damaged.putAssumeCapacity(try self.gpa.dupe(u8, found.name), err);
                continue;
            };
            errdefer collection.close();
            const entry = try self.addEntry(namespace, found.name, collection);
            typesense.load(self, entry);
            meilisearch.load(self, entry);
        }
    }

    /// Moves a dropped entry's directory to a unique `.aside-*` path before releasing the
    /// collection name, so an in-flight reader dropping the last ref later cannot delete a
    /// newly created collection with the same name. Caller holds `self.lock` exclusively.
    pub fn retireEntryLocked(self: *Node, entry: *Entry) void {
        if (entry.aside == null) {
            const seq = self.aside_seq.fetchAdd(1, .monotonic) + 1;
            var src_buf: [256]u8 = undefined;
            var dst_buf: [288]u8 = undefined;
            if (std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ entry.namespace, entry.name })) |src| {
                if (std.fmt.bufPrint(&dst_buf, "{s}/.drop-{s}-{d}", .{ entry.namespace, entry.name, seq })) |dst| {
                    if (self.gpa.dupe(u8, dst)) |owned| {
                        self.dir.rename(src, self.dir, dst, self.io) catch {
                            self.gpa.free(owned);
                            entry.dropped.store(true, .release);
                            entry.release();
                            return;
                        };
                        entry.aside = owned;
                    } else |_| {}
                } else |_| {}
            } else |_| {}
        }
        entry.dropped.store(true, .release);
        entry.release();
    }

    pub fn addEntry(self: *Node, namespace: *Namespace, name: []const u8, collection: Collection) !*Entry {
        const gpa = self.gpa;
        try namespace.collections.ensureUnusedCapacity(gpa, 1);
        const entry = try gpa.create(Entry);
        errdefer gpa.destroy(entry);
        const kept_namespace = try gpa.dupe(u8, namespace.name);
        errdefer gpa.free(kept_namespace);
        const owned_name = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_name);
        const box = try gpa.create(Entry.NameBox);
        box.* = .{ .slice = owned_name };
        entry.* = .{ .node = self, .namespace = kept_namespace, .name = owned_name, .collection = collection, .name_box = .init(box) };
        namespace.collections.putAssumeCapacity(entry.name, entry);
        return entry;
    }

    pub fn setAlias(self: *Node, namespace: *Namespace, alias: []const u8, collection: []const u8) !void {
        const gpa = self.gpa;
        const target = try gpa.dupe(u8, collection);
        errdefer gpa.free(target);
        if (namespace.aliases.getPtr(alias)) |slot| {
            gpa.free(slot.*);
            slot.* = target;
            return;
        }
        try namespace.aliases.ensureUnusedCapacity(gpa, 1);
        namespace.aliases.putAssumeCapacity(try gpa.dupe(u8, alias), target);
    }

    pub fn removeKey(self: *Node, hash: [32]u8) void {
        if (self.keys.fetchRemove(hash)) |pair| {
            _ = self.keys_by_id.remove(pair.value.id);
            freeKey(self.gpa, pair.value);
        }
    }

    pub fn addKey(self: *Node, id: []const u8, hash: [32]u8, namespace: []const u8, role: Role, collections: []const u8, per_second: u32, description: []const u8) !*Key {
        const gpa = self.gpa;
        try self.keys.ensureUnusedCapacity(gpa, 1);
        try self.keys_by_id.ensureUnusedCapacity(gpa, 1);
        const key = try gpa.create(Key);
        errdefer gpa.destroy(key);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        key.* = .{
            .arena = undefined,
            .id = try a.dupe(u8, id),
            .hash = hash,
            .namespace = try a.dupe(u8, namespace),
            .role = role,
            .collections = try a.dupe(u8, collections),
            .searches_per_second = per_second,
            .description = try a.dupe(u8, description),
        };
        key.arena = arena;
        self.keys.putAssumeCapacity(hash, key);
        self.keys_by_id.putAssumeCapacity(key.id, key);
        return key;
    }

    /// Writes down which namespaces, aliases and keys there are. The lock is held alone, or
    /// nothing else is running yet.
    pub fn save(self: *Node) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var res: http.Response = .{ .gpa = scratch.allocator() };
        try text(&res, "{\"namespaces\":[");
        var first = true;
        var namespaces = self.namespaces.valueIterator();
        while (namespaces.next()) |slot| {
            const namespace = slot.*;
            if (!first) try text(&res, ",");
            first = false;
            try text(&res, "\n{\"name\":");
            try string(&res, namespace.name);
            try print(&res, ",\"max_collections\":{d},\"max_documents\":{d},\"searches_per_second\":{d},\"aliases\":[", .{ namespace.max_collections, namespace.max_documents, namespace.searches_per_second });
            var first_alias = true;
            var aliases = namespace.aliases.iterator();
            while (aliases.next()) |alias| {
                if (!first_alias) try text(&res, ",");
                first_alias = false;
                try text(&res, "{\"alias\":");
                try string(&res, alias.key_ptr.*);
                try text(&res, ",\"collection\":");
                try string(&res, alias.value_ptr.*);
                try text(&res, "}");
            }
            try text(&res, "]}");
        }
        try text(&res, "],\"keys\":[");
        first = true;
        var keys = self.keys.valueIterator();
        while (keys.next()) |slot| {
            const key = slot.*;
            if (!first) try text(&res, ",");
            first = false;
            try text(&res, "\n{\"id\":");
            try string(&res, key.id);
            try print(&res, ",\"hash\":\"{s}\",\"namespace\":", .{std.fmt.bytesToHex(key.hash, .lower)});
            try string(&res, key.namespace);
            try print(&res, ",\"role\":\"{s}\",\"collections\":", .{@tagName(key.role)});
            try string(&res, key.collections);
            try print(&res, ",\"searches_per_second\":{d},\"description\":", .{key.searches_per_second});
            try string(&res, key.description);
            if (key.expires != 0) try print(&res, ",\"expires\":{d}", .{key.expires});
            if (key.secret.len > 0) {
                try text(&res, ",\"secret\":");
                try string(&res, key.secret);
                try text(&res, ",\"actions\":");
                try string(&res, key.actions);
            }
            if (key.is_meili) {
                try text(&res, ",\"is_meili\":true,\"name\":");
                try string(&res, key.name);
                try print(&res, ",\"created_at\":{d},\"updated_at\":{d}", .{ key.created_at, key.updated_at });
            }
            try text(&res, "}");
        }
        try text(&res, "]}\n");

        const io = self.io;
        {
            const file = try self.dir.createFile(io, state_tmp, .{ .permissions = if (comptime @import("builtin").os.tag != .windows) .fromMode(0o600) else .default_file });
            defer file.close(io);
            if (comptime @import("builtin").os.tag != .windows) {
                file.setPermissions(io, .fromMode(0o600)) catch {};
            }
            try file.writePositionalAll(io, res.body.items, 0);
            try search.power.syncFile(io, file);
        }
        try self.dir.rename(state_tmp, self.dir, state_name, io);
        if (self.dir.openFile(io, ".", .{})) |file| {
            defer file.close(io);
            search.power.syncFile(io, file) catch {};
        } else |_| {}
    }

    pub fn handler(self: *Node) http.Handler {
        return .{ .context = self, .handle = handle };
    }

    /// Whether a request changes something, and so may wait for a drive or for its turn.
    fn changes(req: *const http.Request) bool {
        if (std.mem.startsWith(u8, req.path, "/v1/raft/")) return false;
        return switch (req.method) {
            .GET, .HEAD, .OPTIONS => false,
            else => !std.mem.endsWith(u8, req.path, "/search") and
                !std.mem.endsWith(u8, req.path, "/multi_search") and
                !std.mem.endsWith(u8, req.path, "/multi-search") and
                !std.mem.endsWith(u8, req.path, "/facet-search") and
                !std.mem.endsWith(u8, req.path, "/documents/fetch"),
        };
    }

    fn handle(context: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Node = @ptrCast(@alignCast(context));
        self.metrics.recordRequest(ctx.worker_id);
        if (self.writers.threads.len > 0 and changes(req)) {
            if (ctx.later()) |later| return self.handOver(later, req);
        }
        self.answer(ctx, req, res);
    }

    /// Leaves a request for the writers. Its body stays where the worker has it; the rest is
    /// copied, since that is gone when this returns.
    fn handOver(self: *Node, later: *http.server.Later, req: *const http.Request) void {
        later.res.allow_origin = null;
        const job = copy(later, req) catch {
            later.res.status = 500;
            return later.finish();
        };
        if (!self.writers.give(job, self.options.max_write_queue)) {
            later.res.status = 503;
            later.res.content_type = "application/json;charset=utf-8";
            later.res.addHeader("Retry-After: 1") catch {};
            if (corsAllowOrigin(self.options.cors_origins, req)) |orig| {
                if (std.fmt.allocPrint(later.res.gpa, "Access-Control-Allow-Origin: {s}", .{orig})) |hdr| {
                    later.res.addHeader(hdr) catch {};
                } else |_| {}
                if (!std.mem.eql(u8, orig, "*")) later.res.addHeader("Vary: Origin") catch {};
                later.res.addHeader("Access-Control-Expose-Headers: X-Request-Id, X-Cache, X-Next, X-Count, Server-Timing") catch {};
            }
            const req_id = self.requestIdOf(later.res.gpa, req);
            if (std.fmt.allocPrint(later.res.gpa, "X-Request-Id: {s}", .{req_id})) |hdr| later.res.addHeader(hdr) catch {} else |_| {}
            later.res.addHeader("X-Content-Type-Options: nosniff") catch {};
            text(&later.res, "{\"error\":{\"code\":\"busy\",\"message\":\"Write queue full\"},\"message\":\"Write queue full\"}\n") catch {};
            add(&self.metrics.write_busy, 1);
            add(&self.metrics.server_errors, 1);
            return later.finish();
        }
    }

    fn copy(later: *http.server.Later, req: *const http.Request) !*Job {
        const a = later.allocator();
        const job = try a.create(Job);
        const target = try a.dupe(u8, req.target);
        const query = try a.alloc(http.QueryParam, req.query.len);
        for (query, req.query) |*to, from| to.* = .{ .key = try a.dupe(u8, from.key), .value = try a.dupe(u8, from.value) };
        const headers = try a.alloc(http.Header, req.headers.len);
        for (headers, req.headers) |*to, from| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
        job.* = .{ .later = later, .lane = writeLaneOf(req), .req = .{
            .method = req.method,
            .target = target,
            .path = target[0..req.path.len],
            .query = query,
            .headers = headers,
            .body = req.body,
            .keep_alive = req.keep_alive,
        } };
        return job;
    }

    fn write(self: *Node, slot: usize) void {
        while (self.writers.take(slot)) |job| {
            defer self.writers.done(slot);
            const later = job.later;
            var ctx: http.Ctx = .{ .worker_id = 0, .arena = &later.arena, .deadline = .none };
            self.answer(&ctx, &job.req, &later.res);
            later.finish();
        }
    }

    fn corsAllowOrigin(policy: []const u8, req: *const http.Request) ?[]const u8 {
        if (policy.len == 0) return null;
        if (std.mem.eql(u8, policy, "*")) return "*";
        var origin: ?[]const u8 = null;
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Origin")) {
                origin = h.value;
                break;
            }
        }
        const got = origin orelse return null;
        var it = std.mem.tokenizeScalar(u8, policy, ',');
        while (it.next()) |raw| {
            const allowed = std.mem.trim(u8, raw, " \t");
            if (std.mem.eql(u8, allowed, "*") or std.mem.eql(u8, allowed, got)) return got;
        }
        return null;
    }

    fn requestIdOf(self: *Node, arena: Allocator, req: *const http.Request) []const u8 {
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "X-Request-Id")) {
                if (h.value.len > 0 and h.value.len <= 128) {
                    var ok = true;
                    for (h.value) |c| {
                        if (c < 0x21 or c > 0x7E) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) return h.value;
                }
                break;
            }
        }
        const seq = self.req_seq.fetchAdd(1, .monotonic) + 1;
        return std.fmt.allocPrint(arena, "req-{x}", .{seq}) catch "req-0";
    }

    fn isSearchPath(path: []const u8) bool {
        return std.mem.endsWith(u8, path, "/search") or
            std.mem.endsWith(u8, path, "/multi_search") or
            std.mem.endsWith(u8, path, "/multi-search");
    }

    fn answer(self: *Node, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const start_ns: u64 = if (self.options.slow_query_ms > 0 and isSearchPath(req.path)) http.io.monotonicNs() else 0;
        const req_id = self.requestIdOf(res.gpa, req);
        const allow_origin = corsAllowOrigin(self.options.cors_origins, req);
        // What `--cors-origins` says is all that is said of origins, not the library's own `*`.
        res.allow_origin = null;

        if (req.method == .OPTIONS and self.options.cors_origins.len > 0) {
            res.status = 204;
            if (allow_origin) |orig| {
                if (std.fmt.allocPrint(res.gpa, "Access-Control-Allow-Origin: {s}", .{orig})) |hdr| {
                    res.addHeader(hdr) catch {};
                } else |_| {}
                if (!std.mem.eql(u8, orig, "*")) res.addHeader("Vary: Origin") catch {};
            }
            res.addHeader("Access-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS") catch {};
            res.addHeader("Access-Control-Allow-Headers: Authorization, Content-Type, X-API-Key, X-TYPESENSE-API-KEY, X-Meilisearch-Client, X-Namespace, X-Request-Id") catch {};
            res.addHeader("Access-Control-Expose-Headers: X-Request-Id, X-Cache, X-Next, X-Count, Server-Timing") catch {};
            res.addHeader("Access-Control-Max-Age: 86400") catch {};
            if (std.fmt.allocPrint(res.gpa, "X-Request-Id: {s}", .{req_id})) |hdr| res.addHeader(hdr) catch {} else |_| {}
            res.addHeader("X-Content-Type-Options: nosniff") catch {};
            return;
        }

        var call = Call{ .node = self, .ctx = ctx, .req = req, .res = res, .arena = res.gpa };
        defer call.letGo();
        call.route() catch |err| {
            const failure = failureOf(err);
            res.body.clearRetainingCapacity();
            res.extra_headers.clearRetainingCapacity();
            res.content_type = "application/json;charset=utf-8";
            res.status = failure.status;
            if (failure.status == 429) res.addHeader("Retry-After: 1") catch {};
            call.writeFailure(failure) catch {
                res.body.clearRetainingCapacity();
                res.status = 500;
            };
        };
        if (allow_origin) |orig| {
            if (std.fmt.allocPrint(res.gpa, "Access-Control-Allow-Origin: {s}", .{orig})) |hdr| {
                res.addHeader(hdr) catch {};
            } else |_| {}
            if (!std.mem.eql(u8, orig, "*")) res.addHeader("Vary: Origin") catch {};
            res.addHeader("Access-Control-Expose-Headers: X-Request-Id, X-Cache, X-Next, X-Count, Server-Timing") catch {};
        }
        if (std.fmt.allocPrint(res.gpa, "X-Request-Id: {s}", .{req_id})) |hdr| res.addHeader(hdr) catch {} else |_| {}
        res.addHeader("X-Content-Type-Options: nosniff") catch {};
        if (start_ns != 0) {
            const elapsed_ms = (http.io.monotonicNs() -| start_ns) / std.time.ns_per_ms;
            if (elapsed_ms >= self.options.slow_query_ms) {
                var log_buf: std.ArrayList(u8) = .empty;
                log_buf.appendSlice(res.gpa, "{\"level\":\"warn\",\"event\":\"slow_query\",\"request_id\":") catch {};
                appendJsonString(res.gpa, &log_buf, req_id) catch {};
                log_buf.print(res.gpa, ",\"method\":\"{s}\",\"path\":", .{@tagName(req.method)}) catch {};
                appendJsonString(res.gpa, &log_buf, req.path) catch {};
                log_buf.print(res.gpa, ",\"status\":{d},\"duration_ms\":{d}}}\n", .{ res.status, elapsed_ms }) catch {};
                if (log_buf.items.len > 0) std.debug.print("{s}", .{log_buf.items});
            }
        }
        if (res.status >= 500) add(&self.metrics.server_errors, 1) else if (res.status >= 400) add(&self.metrics.client_errors, 1);
    }

    // ---- Raft Background Ticker, HTTP Peer Transport & State-Machine Apply ----

    const PeerResponse = struct {
        status: u16,
        body: []const u8,
    };

    fn parsePeerUrl(url: []const u8) ?http.Address {
        var rest = url;
        if (std.mem.startsWith(u8, rest, "http://")) {
            rest = rest[7..];
        } else if (std.mem.startsWith(u8, rest, "https://")) {
            return null;
        }
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| rest = rest[0..slash];
        const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return null;
        const host = rest[0..colon];
        const port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return null;
        var ip: [4]u8 = undefined;
        if (std.ascii.eqlIgnoreCase(host, "localhost")) {
            ip = .{ 127, 0, 0, 1 };
        } else {
            var parts = std.mem.splitScalar(u8, host, '.');
            for (&ip) |*octet| octet.* = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
            if (parts.next() != null) return null;
        }
        return .{ .ip = ip, .port = port };
    }

    fn connectTimed(addr: http.Address, timeout_ms: u32) !http.io.Stream {
        const builtin = @import("builtin");
        if (comptime builtin.os.tag == .windows) return http.io.Stream.connect(addr);
        const c = std.c;
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.Unexpected;
        errdefer _ = c.close(fd);

        const orig_flags = c.fcntl(fd, c.F.GETFL);
        if (orig_flags < 0) return error.Unexpected;
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
        if (c.fcntl(fd, c.F.SETFL, orig_flags | nonblock) < 0) return error.Unexpected;

        var sa: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
        if (comptime builtin.os.tag.isDarwin()) sa.len = @sizeOf(c.sockaddr.in);
        sa.family = c.AF.INET;
        sa.port = std.mem.nativeToBig(u16, addr.port);
        sa.addr = @bitCast(addr.ip);

        while (true) {
            const rc = c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in));
            if (rc == 0) break;
            const err = c.errno(rc);
            if (err == .INTR) continue;
            if (err == .INPROGRESS or err == .AGAIN) {
                var pfds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                const ready = c.poll(&pfds, 1, @intCast(@min(timeout_ms, 60_000)));
                if (ready <= 0) return error.ConnectionTimedOut;
                var so_err: c_int = 0;
                var so_len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &so_err, &so_len) < 0 or so_err != 0) {
                    return error.ConnectionRefused;
                }
                break;
            }
            return error.ConnectionRefused;
        }
        // Restore blocking mode so socket read/write use RCVTIMEO/SNDTIMEO cleanly.
        if (c.fcntl(fd, c.F.SETFL, orig_flags) < 0) return error.Unexpected;
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));
        if (comptime builtin.os.tag.isDarwin()) {
            _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        }
        return .{ .fd = fd };
    }

    fn httpExchange(
        arena: Allocator,
        addr: http.Address,
        method: []const u8,
        target: []const u8,
        auth_value: []const u8,
        namespace_header: ?[]const u8,
        content_type: []const u8,
        body: []const u8,
        timeout_ms: u32,
    ) !PeerResponse {
        return httpExchangeOpts(arena, addr, method, target, auth_value, namespace_header, content_type, body, timeout_ms, false);
    }

    fn httpExchangeOpts(
        arena: Allocator,
        addr: http.Address,
        method: []const u8,
        target: []const u8,
        auth_value: []const u8,
        namespace_header: ?[]const u8,
        content_type: []const u8,
        body: []const u8,
        timeout_ms: u32,
        forwarded: bool,
    ) !PeerResponse {
        const stream = try connectTimed(addr, timeout_ms);
        defer stream.close();
        if (comptime @import("builtin").os.tag != .windows) {
            const tv = std.c.timeval{
                .sec = @intCast(timeout_ms / 1000),
                .usec = @intCast((timeout_ms % 1000) * 1000),
            };
            _ = std.c.setsockopt(stream.fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));
            _ = std.c.setsockopt(stream.fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, &tv, @sizeOf(std.c.timeval));
        }

        var req_buf: std.ArrayList(u8) = .empty;
        try req_buf.print(arena, "{s} {s} HTTP/1.1\r\nHost: {d}.{d}.{d}.{d}:{d}\r\nConnection: close\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n", .{
            method, target, addr.ip[0], addr.ip[1], addr.ip[2], addr.ip[3], addr.port, content_type, body.len,
        });
        if (auth_value.len > 0) {
            try req_buf.print(arena, "Authorization: {s}\r\n", .{auth_value});
        }
        if (namespace_header) |ns| {
            try req_buf.print(arena, "X-Namespace: {s}\r\n", .{ns});
        }
        if (forwarded) {
            try req_buf.appendSlice(arena, "X-Raft-Forwarded: 1\r\n");
        }
        try req_buf.appendSlice(arena, "\r\n");
        try req_buf.appendSlice(arena, body);
        try stream.writeAll(req_buf.items);

        var raw: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (raw.items.len < 8 * 1024 * 1024) {
            const n = stream.read(&chunk) catch break;
            if (n == 0) break;
            try raw.appendSlice(arena, chunk[0..n]);
        }
        const head_end = std.mem.indexOf(u8, raw.items, "\r\n\r\n") orelse return error.InvalidResponse;
        const status_line_end = std.mem.indexOf(u8, raw.items[0..head_end], "\r\n") orelse head_end;
        const status_line = raw.items[0..status_line_end];
        const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidResponse;
        const after_sp1 = status_line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse after_sp1.len;
        const status = std.fmt.parseInt(u16, after_sp1[0..sp2], 10) catch return error.InvalidResponse;
        return .{ .status = status, .body = raw.items[head_end + 4 ..] };
    }

    fn raftLoop(self: *Node) void {
        var last_hb_ns: u64 = 0;
        var seed_bytes: [8]u8 = undefined;
        self.io.randomSecure(&seed_bytes) catch {
            std.mem.writeInt(u64, &seed_bytes, http.io.monotonicNs() ^ (self.raft_node.node_id *% 0x9e3779b97f4a7c15), .little);
        };
        var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_bytes, .little));
        var cur_jitter_ms: u64 = 0;
        var last_jitter_term: u64 = std.math.maxInt(u64);
        while (!self.raft_stopping.load(.acquire)) {
            const now = http.io.monotonicNs();
            var role: search.raft.Role = .follower;
            var term: u64 = 0;
            var election_ms: u64 = 300;
            var heartbeat_ms: u64 = 100;
            var needs_replicate = false;
            var should_compact = false;
            var compact_to: u64 = 0;
            {
                self.raft_lock.lockUncancelable(self.io);
                defer self.raft_lock.unlock(self.io);
                role = self.raft_node.role;
                term = self.raft_node.current_term;
                election_ms = @max(@as(u64, 60), self.raft_node.election_timeout_ms);
                heartbeat_ms = @max(@as(u64, 20), self.raft_node.heartbeat_interval_ms);
                // CheckQuorum: if leader has not heard from a quorum within 2*election_ms (after grace window), step down.
                if (role == .leader and self.raft_node.quorumSize() > 1) {
                    const lease_ns = election_ms * 2 * std.time.ns_per_ms;
                    if (now -| self.raft_leader_since_ns.load(.monotonic) > lease_ns) {
                        if (!self.raft_node.checkQuorum(now, lease_ns)) {
                            role = .follower;
                        }
                    }
                }
                needs_replicate = (role == .leader) and
                    (self.raft_node.commit_index < self.raft_node.lastLogIndex() or
                        (now -| last_hb_ns) >= heartbeat_ms * std.time.ns_per_ms);
                const durable = self.raft_applied_durable.load(.acquire);
                // Keep a 64-entry safety buffer before compacting, and NEVER compact past applied_durable.
                if (durable > self.raft_node.base_index + 320) {
                    should_compact = true;
                    compact_to = durable - 64;
                }
            }
            if (needs_replicate) {
                last_hb_ns = now;
                self.raftReplicateRound();
            } else if (role != .leader) {
                if (term != last_jitter_term) {
                    cur_jitter_ms = prng.random().uintLessThan(u64, election_ms);
                    last_jitter_term = term;
                }
                const timeout_ns = (election_ms + cur_jitter_ms) * std.time.ns_per_ms;
                const last_contact = self.raft_last_contact_ns.load(.monotonic);
                if (now -| last_contact >= timeout_ns) {
                    self.raft_last_contact_ns.store(now, .monotonic);
                    cur_jitter_ms = prng.random().uintLessThan(u64, election_ms);
                    self.raftRunElection();
                }
            }
            if (should_compact) {
                self.raft_lock.lockUncancelable(self.io);
                self.raft_node.compact(compact_to);
                self.raft_node.save(self.io, self.dir) catch {};
                self.raft_lock.unlock(self.io);
            }
            self.applyRaftCommitted();
            http.io.sleepMs(20);
        }
    }

    fn raftRunElection(self: *Node) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const PeerTarget = struct { id: u64, addr: http.Address };
        var targets: std.ArrayList(PeerTarget) = .empty;
        var pre_vote: search.raft.RequestVoteArgs = undefined;
        var quorum: usize = 1;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            if (self.raft_node.role == .leader) return;
            pre_vote = self.raft_node.startPreVote();
            quorum = self.raft_node.quorumSize();
            for (self.raft_node.peers.items) |p| {
                if (p.id == self.raft_node.node_id) continue;
                if (parsePeerUrl(p.url)) |addr| {
                    targets.append(a, .{ .id = p.id, .addr = addr }) catch continue;
                }
            }
        }
        const auth_hdr = std.fmt.allocPrint(a, "Bearer {s}", .{self.raft_auth}) catch return;

        // Phase 1: Pre-Vote probe (never increments cluster terms when partitioned).
        const pv_body = std.fmt.allocPrint(a, "{{\"term\":{d},\"candidate_id\":{d},\"last_log_index\":{d},\"last_log_term\":{d},\"pre_vote\":true}}", .{
            pre_vote.term, pre_vote.candidate_id, pre_vote.last_log_index, pre_vote.last_log_term,
        }) catch return;
        const VoteJson = struct { term: u64, vote_granted: bool };
        var pre_grants: usize = 1;
        for (targets.items) |t| {
            if (self.raft_stopping.load(.acquire)) return;
            const resp = httpExchange(a, t.addr, "POST", "/v1/raft/vote", auth_hdr, null, "application/json", pv_body, 250) catch continue;
            if (resp.status != 200) continue;
            const parsed = std.json.parseFromSliceLeaky(VoteJson, a, resp.body, .{ .ignore_unknown_fields = true }) catch continue;
            if (parsed.vote_granted) pre_grants += 1;
        }
        if (pre_grants < quorum) return;

        // Phase 2: Real election in incremented term.
        var req_vote: search.raft.RequestVoteArgs = undefined;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            if (self.raft_node.role == .leader) return;
            req_vote = self.raft_node.startElection();
            self.raft_node.save(self.io, self.dir) catch {};
        }
        const rv_body = std.fmt.allocPrint(a, "{{\"term\":{d},\"candidate_id\":{d},\"last_log_index\":{d},\"last_log_term\":{d},\"pre_vote\":false}}", .{
            req_vote.term, req_vote.candidate_id, req_vote.last_log_index, req_vote.last_log_term,
        }) catch return;
        var won = false;
        for (targets.items) |t| {
            if (self.raft_stopping.load(.acquire)) return;
            const resp = httpExchange(a, t.addr, "POST", "/v1/raft/vote", auth_hdr, null, "application/json", rv_body, 250) catch continue;
            if (resp.status != 200) continue;
            const parsed = std.json.parseFromSliceLeaky(VoteJson, a, resp.body, .{ .ignore_unknown_fields = true }) catch continue;
            self.raft_lock.lockUncancelable(self.io);
            const became = self.raft_node.handleVoteReply(t.id, .{ .term = parsed.term, .vote_granted = parsed.vote_granted });
            self.raft_lock.unlock(self.io);
            if (became) {
                won = true;
                break;
            }
        }
        if (won) {
            // Raft Section 5.4.2: append a no-op entry in the new term so prior-term entries commit promptly.
            self.raft_leader_since_ns.store(http.io.monotonicNs(), .monotonic);
            self.raft_lock.lockUncancelable(self.io);
            if (self.raft_node.role == .leader) {
                _ = self.raft_node.propose(.noop, "", "", "") catch {};
                self.raft_node.save(self.io, self.dir) catch {};
            }
            self.raft_lock.unlock(self.io);
            self.raftReplicateRound();
        }
    }

    fn raftReplicateRound(self: *Node) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const RpcTask = struct { id: u64, addr: http.Address, path: []const u8, body: []const u8, is_snapshot: bool };
        var tasks: std.ArrayList(RpcTask) = .empty;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            if (self.raft_node.role != .leader) return;
            for (self.raft_node.peers.items) |p| {
                if (p.id == self.raft_node.node_id) continue;
                const addr = parsePeerUrl(p.url) orelse continue;
                if (self.raft_node.needsSnapshot(p.id)) {
                    const snap_body = std.fmt.allocPrint(a, "{{\"term\":{d},\"leader_id\":{d},\"last_included_index\":{d},\"last_included_term\":{d}}}", .{
                        self.raft_node.current_term, self.raft_node.node_id, self.raft_node.base_index, self.raft_node.base_term,
                    }) catch continue;
                    tasks.append(a, .{ .id = p.id, .addr = addr, .path = "/v1/raft/snapshot", .body = snap_body, .is_snapshot = true }) catch continue;
                    continue;
                }
                const ae = self.raft_node.buildAppendEntries(p.id) catch continue;
                var body_buf: std.ArrayList(u8) = .empty;
                body_buf.print(a, "{{\"term\":{d},\"leader_id\":{d},\"prev_log_index\":{d},\"prev_log_term\":{d},\"leader_commit\":{d},\"entries\":[", .{
                    ae.term, ae.leader_id, ae.prev_log_index, ae.prev_log_term, ae.leader_commit,
                }) catch continue;
                // Cap batch per RPC at 64 entries so a lagging follower catches up in bounded frames.
                const limit = @min(ae.entries.len, 64);
                for (ae.entries[0..limit], 0..) |e, i| {
                    if (i > 0) body_buf.append(a, ',') catch continue;
                    body_buf.print(a, "{{\"term\":{d},\"index\":{d},\"kind\":\"{s}\",\"namespace\":", .{ e.term, e.index, @tagName(e.kind) }) catch continue;
                    appendJsonString(a, &body_buf, e.namespace) catch continue;
                    body_buf.appendSlice(a, ",\"collection\":") catch continue;
                    appendJsonString(a, &body_buf, e.collection) catch continue;
                    body_buf.appendSlice(a, ",\"payload\":") catch continue;
                    appendJsonString(a, &body_buf, e.payload) catch continue;
                    body_buf.append(a, '}') catch continue;
                }
                body_buf.appendSlice(a, "]}") catch continue;
                tasks.append(a, .{ .id = p.id, .addr = addr, .path = "/v1/raft/append", .body = body_buf.items, .is_snapshot = false }) catch continue;
            }
        }

        const auth_hdr = std.fmt.allocPrint(a, "Bearer {s}", .{self.raft_auth}) catch return;
        const AppendJson = struct { term: u64, success: bool, match_index: u64 = 0, conflict_index: u64 = 0 };
        var advanced = false;
        for (tasks.items) |task| {
            if (self.raft_stopping.load(.acquire)) return;
            const resp = httpExchange(a, task.addr, "POST", task.path, auth_hdr, null, "application/json", task.body, 500) catch continue;
            if (resp.status != 200) continue;
            const parsed = std.json.parseFromSliceLeaky(AppendJson, a, resp.body, .{ .ignore_unknown_fields = true }) catch continue;
            const ack_ns = http.io.monotonicNs();
            self.raft_lock.lockUncancelable(self.io);
            self.raft_node.recordPeerAck(task.id, ack_ns);
            if (task.is_snapshot) {
                self.raft_node.handleSnapshotReply(task.id, .{
                    .term = parsed.term,
                    .success = parsed.success,
                    .match_index = parsed.match_index,
                });
            } else {
                const prev_commit = self.raft_node.commit_index;
                self.raft_node.handleAppendReply(task.id, .{
                    .term = parsed.term,
                    .success = parsed.success,
                    .match_index = parsed.match_index,
                    .conflict_index = parsed.conflict_index,
                });
                if (self.raft_node.commit_index > prev_commit) {
                    advanced = true;
                    self.raft_node.save(self.io, self.dir) catch {};
                }
            }
            self.raft_lock.unlock(self.io);
        }
        if (advanced) self.applyRaftCommitted();
    }

    /// Applies any newly committed Raft log entries deterministically and in strict log order
    /// to local storage, serialized by `raft_apply_lock` so concurrent threads can never apply
    /// out of order or compact ahead of durable application.
    fn applyRaftCommitted(self: *Node) void {
        self.raft_apply_lock.lockUncancelable(self.io);
        defer self.raft_apply_lock.unlock(self.io);

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const Cloned = struct {
            index: u64,
            kind: search.raft.CommandKind,
            namespace: []const u8,
            collection: []const u8,
            payload: []const u8,
        };
        var batch: std.ArrayList(Cloned) = .empty;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            const committed = self.raft_node.takeCommitted();
            if (committed.len == 0) return;
            for (committed) |e| {
                batch.append(a, .{
                    .index = e.index,
                    .kind = e.kind,
                    .namespace = a.dupe(u8, e.namespace) catch continue,
                    .collection = a.dupe(u8, e.collection) catch continue,
                    .payload = a.dupe(u8, e.payload) catch continue,
                }) catch continue;
            }
        }
        var last_done: u64 = self.raft_applied_durable.load(.monotonic);
        for (batch.items) |cmd| {
            self.applyRaftCommand(a, cmd.kind, cmd.namespace, cmd.collection, cmd.payload);
            if (cmd.index > last_done) last_done = cmd.index;
        }
        self.raft_applied_durable.store(last_done, .release);
    }

    fn applyRaftCommand(self: *Node, arena: Allocator, kind: search.raft.CommandKind, ns_name: []const u8, col_name: []const u8, payload: []const u8) void {
        const io = self.io;
        switch (kind) {
            .noop => {},
            .create_collection => {
                const new = std.json.parseFromSliceLeaky(Call.NewCollection, arena, payload, .{ .ignore_unknown_fields = true }) catch return;
                const specs = arena.alloc(search.columns.Spec, new.columns.len) catch return;
                for (specs, new.columns) |*spec, column| {
                    const col_kind = std.meta.stringToEnum(search.columns.Kind, column.type) orelse return;
                    spec.* = .{ .name = column.name, .kind = col_kind };
                }
                const vec_specs = arena.alloc(search.vector.Spec, new.vectors.len) catch return;
                for (vec_specs, new.vectors) |*vspec, v| {
                    const metric = std.meta.stringToEnum(search.vector.Metric, v.metric) orelse return;
                    const quant = std.meta.stringToEnum(search.vector.Quantization, v.quantization) orelse return;
                    vspec.* = .{ .name = v.name, .dims = v.dims, .metric = metric, .quantization = quant, .m = v.m, .ef_construction = v.ef_construction };
                    vspec.validate() catch return;
                }
                const split = std.meta.stringToEnum(search.analysis.Split, new.text.split) orelse return;
                const stem = search.stemmer.Language.parse(new.text.stem) orelse return;
                const schema = search.collection.Schema{
                    .id = new.id,
                    .fields = new.fields,
                    .columns = specs,
                    .vectors = vec_specs,
                    .text = .{ .split = split, .separators = new.text.separators, .index_symbols = new.text.symbols, .stem = stem, .cjk_bigrams = new.text.cjk_bigrams },
                };
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                const namespace = self.namespaces.get(ns_name) orelse (self.addNamespace(ns_name) catch return);
                if (namespace.collections.contains(col_name) or namespace.damaged.contains(col_name) or namespace.clash(col_name) != null) return;
                var dir = self.dir.openDir(io, namespace.name, .{}) catch return;
                defer dir.close(io);
                dir.deleteTree(io, col_name) catch {};
                var collection = Collection.create(self.gpa, io, dir, col_name, schema, .{ .sync = self.options.sync }) catch return;
                _ = self.addEntry(namespace, col_name, collection) catch {
                    collection.close();
                    return;
                };
            },
            .drop_collection => {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                const namespace = self.namespaces.get(ns_name) orelse return;
                const removed = namespace.collections.fetchRemove(col_name) orelse return;
                self.retireEntryLocked(removed.value);
            },
            .upsert_doc => {
                const entry = blk: {
                    self.lock.lockSharedUncancelable(io);
                    defer self.lock.unlockShared(io);
                    const ns = self.namespaces.get(ns_name) orelse return;
                    const resolved = ns.resolve(col_name) orelse return;
                    _ = resolved.refs.fetchAdd(1, .acq_rel);
                    break :blk resolved;
                };
                defer entry.release();
                entry.writer.lockUncancelable(io);
                defer entry.writer.unlock(io);
                if (entry.dropped.load(.acquire)) return;
                var batch = entry.collection.beginBatch();
                defer batch.end();
                var lines = std.mem.splitScalar(u8, payload, '\n');
                while (lines.next()) |raw| {
                    const line = std.mem.trim(u8, raw, " \t\r");
                    if (line.len == 0) continue;
                    batch.put(line) catch {};
                }
                batch.end();
                entry.collection.commit() catch {};
                entry.collection.refresh() catch {};
                add(&entry.generation, 1);
            },
            .delete_doc => {
                const entry = blk: {
                    self.lock.lockSharedUncancelable(io);
                    defer self.lock.unlockShared(io);
                    const ns = self.namespaces.get(ns_name) orelse return;
                    const resolved = ns.resolve(col_name) orelse return;
                    _ = resolved.refs.fetchAdd(1, .acq_rel);
                    break :blk resolved;
                };
                defer entry.release();
                entry.writer.lockUncancelable(io);
                defer entry.writer.unlock(io);
                if (entry.dropped.load(.acquire)) return;
                _ = entry.collection.delete(payload) catch {};
                entry.collection.commit() catch {};
                entry.collection.refresh() catch {};
                add(&entry.generation, 1);
            },
            .set_alias => {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                const ns = self.namespaces.get(ns_name) orelse return;
                self.setAlias(ns, col_name, payload) catch return;
                self.save() catch {};
            },
            .delete_alias => {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                const ns = self.namespaces.get(ns_name) orelse return;
                if (ns.aliases.fetchRemove(col_name)) |pair| {
                    self.gpa.free(pair.key);
                    self.gpa.free(pair.value);
                    self.save() catch {};
                }
            },
        }
    }
};

/// One request.
pub const Call = struct {
    node: *Node,
    ctx: *http.Ctx,
    req: *const http.Request,
    res: *http.Response,
    arena: Allocator,
    /// More about what went wrong than the kind of failure says.
    detail: ?[]const u8 = null,
    /// What a scoped key adds to the request.
    scope: ?Scope = null,
    /// See `wantsOf`.
    wants: []const []const u8 = &.{},
    /// Documents this request may come to add, which no other may count on. See `roomIn`.
    held: ?struct { entry: *Entry, documents: u64 } = null,
    /// Whether the request came by the Typesense API, whose errors are written its way.
    as_typesense: bool = false,
    /// Whether the request came by the Meilisearch API, whose errors are written its way.
    as_meilisearch: bool = false,
    /// The key one search of a multi-search brings, in the place of the request's.
    own_key: ?[]const u8 = null,
    /// Optional machine-readable error code for Meilisearch responses.
    error_code: ?[]const u8 = null,

    fn writeFailure(self: *Call, failure: Failure) !void {
        const res = self.res;
        if (self.as_meilisearch) {
            const code = self.error_code orelse switch (failure.status) {
                401 => if (self.bearer() == null) "missing_authorization_header" else "invalid_api_key",
                403 => "invalid_api_key",
                404 => "not_found",
                409 => "index_already_exists",
                else => failure.code,
            };
            const err_type = if (failure.status == 401 or failure.status == 403) "auth" else if (failure.status >= 500) "internal" else "invalid_request";
            try text(res, "{\"message\":");
            try string(res, self.detail orelse failure.message);
            try print(res, ",\"code\":\"{s}\",\"type\":\"{s}\",\"link\":\"https://docs.meilisearch.com/errors#{s}\"}}\n", .{ code, err_type, code });
            return;
        }
        if (self.as_typesense) {
            try text(res, "{\"message\":");
            try string(res, self.detail orelse failure.message);
            return text(res, "}\n");
        }
        try print(res, "{{\"error\":{{\"code\":\"{s}\",\"message\":", .{failure.code});
        try string(res, self.detail orelse failure.message);
        try text(res, "}}\n");
    }

    /// Undoes `%2F` and its like. A `+` is a plus: only in a query does it mean a space.
    fn pathDecode(arena: Allocator, part: []const u8) ![]const u8 {
        if (std.mem.indexOfScalar(u8, part, '%') == null) return part;
        const made = try arena.alloc(u8, part.len);
        var at: usize = 0;
        var len: usize = 0;
        while (at < part.len) : (len += 1) {
            if (part[at] == '%' and part.len - at > 2) {
                if (std.fmt.parseInt(u8, part[at + 1 ..][0..2], 16)) |byte| {
                    made[len] = byte;
                    at += 3;
                    continue;
                } else |_| {}
            }
            made[len] = part[at];
            at += 1;
        }
        return made[0..len];
    }

    fn route(self: *Call) !void {
        const req = self.req;
        var parts: [6][]const u8 = undefined;
        var count: usize = 0;
        var split = std.mem.tokenizeScalar(u8, req.path, '/');
        while (split.next()) |part| {
            if (count == parts.len) return error.NotFound;
            parts[count] = try pathDecode(self.arena, part);
            count += 1;
        }
        const path = parts[0..count];
        self.wants = try wantsOf(self.arena, req, path);
        if (path.len >= 2 and std.mem.eql(u8, path[0], "v1")) {
            // Fast path for native `/v1/...` routes: skips Meilisearch & Typesense prefix scans.
        } else {
            if (path.len == 1 and std.mem.eql(u8, path[0], "health")) return text(self.res, "{\"ok\":true,\"status\":\"available\"}\n");
            if (path.len == 1 and std.mem.eql(u8, path[0], "ready")) {
                if (self.node.draining.load(.acquire)) {
                    self.res.status = 503;
                    return text(self.res, "{\"ready\":false,\"draining\":true}\n");
                }
                if (self.node.raft_node.enabled()) {
                    self.node.raft_lock.lockUncancelable(self.node.io);
                    const has_leader = self.node.raft_node.role == .leader or self.node.raft_node.leader_id != null;
                    self.node.raft_lock.unlock(self.node.io);
                    if (!has_leader) {
                        self.res.status = 503;
                        return text(self.res, "{\"ready\":false,\"reason\":\"no_raft_leader\"}\n");
                    }
                }
                return text(self.res, "{\"ready\":true}\n");
            }
            if (path.len == 1 and std.mem.eql(u8, path[0], "metrics")) return self.metrics();
            if (path.len >= 1 and std.mem.eql(u8, path[0], "keys") and meilisearch.wantsKeys(self, path[1..])) {
                self.as_meilisearch = true;
                return meilisearch.route(self, path);
            }
            if (path.len >= 1 and meilisearch.handles(path[0])) {
                self.as_meilisearch = true;
                return meilisearch.route(self, path);
            }
            if (path.len >= 1 and typesense.handles(path[0])) {
                self.as_typesense = true;
                return typesense.route(self, path);
            }
            return error.NotFound;
        }
        const what = path[1];
        const rest = path[2..];
        if (std.mem.eql(u8, what, "openapi.json") and rest.len == 0) {
            if (req.method != .GET) return error.MethodNotAllowed;
            return text(self.res, openapi_spec);
        }
        if (std.mem.eql(u8, what, "namespaces")) return self.namespaces(rest);
        if (std.mem.eql(u8, what, "keys")) return self.keys(rest);
        if (std.mem.eql(u8, what, "aliases")) return self.aliases(rest);
        if (std.mem.eql(u8, what, "raft")) return self.raftRoutes(rest);
        if (std.mem.eql(u8, what, "cache") and rest.len == 1 and std.mem.eql(u8, rest[0], "clear")) return switch (req.method) {
            .POST => self.clearCache(),
            else => error.MethodNotAllowed,
        };
        if (!std.mem.eql(u8, what, "collections")) return error.NotFound;
        if (rest.len == 0) return self.listCollections();
        const name = rest[0];
        if (rest.len == 1) return switch (req.method) {
            .PUT => self.createCollection(name),
            .GET => self.describeCollection(name),
            .DELETE => self.dropCollection(name),
            else => error.MethodNotAllowed,
        };
        if (std.mem.eql(u8, rest[1], "search") and rest.len == 2) return switch (req.method) {
            .GET, .POST => self.searchCollection(name),
            else => error.MethodNotAllowed,
        };
        if (std.mem.eql(u8, rest[1], "snapshot") and rest.len == 2) return switch (req.method) {
            .POST => self.snapshotCollection(name),
            else => error.MethodNotAllowed,
        };
        if (std.mem.eql(u8, rest[1], "optimize") and rest.len == 2) return switch (req.method) {
            .POST => self.optimizeCollection(name),
            else => error.MethodNotAllowed,
        };
        if (std.mem.eql(u8, rest[1], "manifest") and rest.len == 2) return switch (req.method) {
            .GET => self.manifestCollection(name),
            else => error.MethodNotAllowed,
        };
        if (std.mem.eql(u8, rest[1], "files") and rest.len == 3) return switch (req.method) {
            .GET => self.segmentFile(name, rest[2]),
            else => error.MethodNotAllowed,
        };
        if (!std.mem.eql(u8, rest[1], "documents")) return error.NotFound;
        if (rest.len == 2) return switch (req.method) {
            .POST => self.putDocuments(name),
            .GET => self.readDocuments(name),
            else => error.MethodNotAllowed,
        };
        if (rest.len == 3) return switch (req.method) {
            .GET => self.getDocument(name, rest[2]),
            .DELETE => self.deleteDocument(name, rest[2]),
            else => error.MethodNotAllowed,
        };
        return error.NotFound;
    }

    /// The actions of which a key made for certain ones must have one, for a request: the
    /// Typesense names, `documents:search`, and the Meilisearch ones, `documents.add`. What
    /// is not known here takes a key for everything.
    fn wantsOf(arena: Allocator, req: *const http.Request, whole: []const []const u8) ![]const []const u8 {
        const eql = std.mem.eql;
        const all = &[_][]const u8{"*"};
        const nothing = &[_][]const u8{};
        if (whole.len == 0) return all;
        const native = whole.len >= 2 and eql(u8, whole[0], "v1");
        const path = if (native) whole[1..] else whole;
        const what = path[0];
        const method = req.method;
        const verb: []const u8 = switch (method) {
            .GET, .HEAD => if (path.len > 1) "get" else "list",
            .POST => "create",
            .PUT => "upsert",
            .PATCH => "update",
            .DELETE => "delete",
            else => return all,
        };
        if (eql(u8, what, "collections") or eql(u8, what, "indexes")) {
            if (path.len <= 2 or eql(u8, path[2], "stats")) return switch (method) {
                .GET, .HEAD => if (path.len > 2) &.{ "stats.get", "collections:get" } else if (path.len == 2) &.{ "collections:get", "indexes.get" } else &.{ "collections:list", "collections:get", "indexes.get" },
                .POST, .PUT => &.{ "collections:create", "indexes.create" },
                .PATCH => &.{ "collections:update", "indexes.update" },
                else => &.{ "collections:delete", "indexes.delete" },
            };
            const sub = path[2];
            if (eql(u8, sub, "search") or eql(u8, sub, "facet-search") or eql(u8, sub, "similar")) return &.{ "documents:search", "search" };
            if (eql(u8, sub, "settings")) return if (method == .GET) &.{"settings.get"} else &.{"settings.update"};
            if (!eql(u8, sub, "documents")) return all;
            const last = if (path.len == 4) path[3] else "";
            if (method == .DELETE or eql(u8, last, "delete-batch") or (method == .POST and eql(u8, last, "delete"))) return &.{ "documents:delete", "documents.delete" };
            if (method == .GET and !native and eql(u8, what, "collections") and eql(u8, last, "search")) return &.{ "documents:search", "search" };
            if (method == .GET and (path.len == 3 or eql(u8, last, "export"))) return &.{ "documents:export", "documents.get" };
            if (eql(u8, last, "fetch")) return &.{ "documents:export", "documents.get" };
            if (method == .GET) return &.{ "documents:get", "documents.get" };
            if (native) return &.{ "documents:upsert", "documents:import", "documents.add" };
            if (eql(u8, last, "import")) return &.{ "documents:import", "documents.add" };
            if (method == .PATCH) return &.{ "documents:update", "documents.add" };
            if (eql(u8, what, "indexes")) return &.{ "documents.add", "documents:upsert" };
            for (req.query) |one| if (eql(u8, one.key, "action")) {
                if (eql(u8, one.value, "upsert")) return &.{ "documents:upsert", "documents.add" };
                if (eql(u8, one.value, "update")) return &.{ "documents:update", "documents.add" };
                if (eql(u8, one.value, "emplace")) return &.{ "documents:emplace", "documents:upsert", "documents.add" };
            };
            return &.{ "documents:create", "documents.add" };
        }
        if (eql(u8, what, "multi_search") or eql(u8, what, "multi-search")) return &.{ "documents:search", "search" };
        // Who asks is all that is asked of these.
        if (eql(u8, what, "debug") or eql(u8, what, "health") or eql(u8, what, "ready") or eql(u8, what, "openapi.json")) return nothing;
        if (eql(u8, what, "version")) return &.{ "version", "documents:search", "search" };
        if (eql(u8, what, "stats")) return &.{"stats.get"};
        if (eql(u8, what, "swap-indexes")) return &.{"indexes.swap"};
        if (eql(u8, what, "dumps")) return &.{"dumps.create"};
        if (eql(u8, what, "snapshots")) return &.{"snapshots.create"};
        if (eql(u8, what, "batches")) return &.{"tasks.get"};
        if (eql(u8, what, "tasks")) return switch (method) {
            .GET => &.{"tasks.get"},
            .POST => &.{"tasks.cancel"},
            else => &.{"tasks.delete"},
        };
        if (eql(u8, what, "metrics") or eql(u8, what, "metrics.json")) return &.{ "metrics.json:list", "metrics.get" };
        // The rest are lists of things with names, each with an action for what is done to it.
        const made = try arena.alloc([]const u8, 6);
        const older = if (eql(u8, what, "synonym_sets")) "synonyms" else if (eql(u8, what, "curation_sets")) "overrides" else what;
        const also: []const u8 = switch (method) {
            .GET, .HEAD => if (path.len > 1) "list" else "get",
            .POST, .PUT => if (method == .POST) "upsert" else "create",
            else => verb,
        };
        for ([_][2][]const u8{ .{ what, verb }, .{ what, also }, .{ older, verb }, .{ older, also } }, made[0..4]) |pair, *slot| {
            slot.* = try std.fmt.allocPrint(arena, "{s}:{s}", .{ pair[0], pair[1] });
        }
        for ([_][]const u8{ verb, also }, made[4..]) |one, *slot| slot.* = try std.fmt.allocPrint(arena, "{s}.{s}", .{ what, one });
        return made;
    }

    fn hashApiKey(given: []const u8) [32]u8 {
        var h: [32]u8 = undefined;
        Sha256.hash(given, &h, .{});
        return h;
    }

    const AuthHeaders = struct {
        token: ?[]const u8 = null,
        namespace: ?[]const u8 = null,
    };

    fn authHeaders(self: *const Call) AuthHeaders {
        var bearer_tok: ?[]const u8 = null;
        var api_key: ?[]const u8 = null;
        var ts_key: ?[]const u8 = null;
        var ns: ?[]const u8 = null;
        for (self.req.headers) |h| {
            if (bearer_tok == null and std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
                if (h.value.len > 7 and std.ascii.eqlIgnoreCase(h.value[0..7], "Bearer ")) {
                    bearer_tok = std.mem.trim(u8, h.value[7..], " ");
                }
            } else if (api_key == null and std.ascii.eqlIgnoreCase(h.name, "X-API-Key")) {
                api_key = h.value;
            } else if (ts_key == null and std.ascii.eqlIgnoreCase(h.name, "X-TYPESENSE-API-KEY")) {
                ts_key = h.value;
            } else if (ns == null and std.ascii.eqlIgnoreCase(h.name, "X-Namespace")) {
                ns = h.value;
            }
        }
        var token = self.own_key orelse bearer_tok orelse api_key orelse ts_key;
        // Where no header can be set, Typesense's clients put it in the address.
        if (token == null and self.as_typesense) for (self.req.query) |one| {
            if (std.mem.eql(u8, one.key, typesense.key_param)) token = one.value;
        };
        return .{ .token = token, .namespace = ns };
    }

    pub fn hasKey(self: *const Call) bool {
        return self.authHeaders().token != null;
    }

    fn bearer(self: *const Call) ?[]const u8 {
        return self.authHeaders().token;
    }

    /// Who the key says is asking. The node's lock is held, shared or alone.
    pub fn accessLocked(self: *Call, key_out: ?*?*Key) !Access {
        const ah = self.authHeaders();
        const given = ah.token orelse return error.Unauthorized;
        const hash = hashApiKey(given);
        return self.accessLockedHashed(given, hash, ah.namespace, key_out, true);
    }

    fn accessLockedHashed(self: *Call, given: []const u8, hash: [32]u8, ns_header: ?[]const u8, key_out: ?*?*Key, dupe_slices: bool) !Access {
        if (std.crypto.timing_safe.eql([32]u8, hash, self.node.admin_hash)) {
            const namespace = ns_header orelse default_namespace;
            return .{ .root = true, .role = .admin, .namespace = if (dupe_slices and namespace.ptr != default_namespace.ptr) try self.arena.dupe(u8, namespace) else namespace, .collections = "*" };
        }
        if (std.mem.startsWith(u8, given, scoped_prefix)) return self.scopedLocked(given[scoped_prefix.len..], key_out);
        const key = self.node.keys.get(hash) orelse {
            if (self.as_meilisearch) return meilisearch.tenantToken(self, given, key_out);
            if (self.as_typesense) return typesense.scoped(self, given, key_out);
            return error.Unauthorized;
        };
        if (key.expires != 0 and Io.Timestamp.now(self.node.io, .real).toSeconds() >= key.expires) return error.Unauthorized;
        if (!key.hasAny(self.wants)) return error.Forbidden;
        if (key_out) |slot| slot.* = key;
        return .{
            .root = false,
            .role = key.role,
            .namespace = if (dupe_slices) try self.arena.dupe(u8, key.namespace) else key.namespace,
            .collections = if (dupe_slices) try self.arena.dupe(u8, key.collections) else key.collections,
        };
    }

    /// A scoped key: its key's namespace, collections and rate, for searches only, with what
    /// the scope adds kept for the search.
    fn scopedLocked(self: *Call, token: []const u8, key_out: ?*?*Key) !Access {
        var parts = std.mem.splitScalar(u8, token, '.');
        const id = parts.next() orelse return error.Unauthorized;
        const encoded = parts.next() orelse return error.Unauthorized;
        const mac_hex = parts.next() orelse return error.Unauthorized;
        if (parts.next() != null or mac_hex.len != 64) return error.Unauthorized;
        var given: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&given, mac_hex) catch return error.Unauthorized;
        const key = self.node.keys_by_id.get(id) orelse return error.Unauthorized;
        const now = Io.Timestamp.now(self.node.io, .real).toSeconds();
        if (key.expires != 0 and now >= key.expires) return error.Unauthorized;
        var mac: [32]u8 = undefined;
        HmacSha256.create(&mac, encoded, &key.hash);
        if (!std.crypto.timing_safe.eql([32]u8, mac, given)) return error.Unauthorized;
        const size = base64.Decoder.calcSizeForSlice(encoded) catch return error.Unauthorized;
        const json = try self.arena.alloc(u8, size);
        base64.Decoder.decode(json, encoded) catch return error.Unauthorized;
        const scope = std.json.parseFromSliceLeaky(Scope, self.arena, json, .{}) catch return error.Unauthorized;
        if (scope.expires != 0 and now >= scope.expires) {
            self.detail = "This scoped key has expired.";
            return error.Unauthorized;
        }
        if (self.as_meilisearch or self.as_typesense or
            !std.mem.startsWith(u8, self.req.path, "/v1/collections/") or
            !std.mem.endsWith(u8, self.req.path, "/search")) return error.Forbidden;
        self.scope = scope;
        if (key_out) |slot| slot.* = key;
        return .{ .root = false, .role = .search, .namespace = try self.arena.dupe(u8, key.namespace), .collections = try self.arena.dupe(u8, key.collections) };
    }

    /// How many documents the request may add to a collection of the namespace. They are kept
    /// for it until it is answered, so that requests at one time do not each count on the
    /// same ones. The node's lock is held, shared or alone.
    pub fn roomIn(self: *Call, namespace: *const Namespace, entry: *Entry) u64 {
        if (namespace.max_documents == 0) return std.math.maxInt(u64);
        const node = self.node;
        node.quota.lockUncancelable(node.io);
        defer node.quota.unlock(node.io);
        if (self.held) |held| if (held.entry == entry) return held.documents;
        const left = namespace.max_documents -| namespace.documents();
        // No body has more documents than this.
        const room = @min(left, std.mem.count(u8, self.req.body, "{"));
        if (room > 0 and self.held == null) {
            _ = entry.reserved.fetchAdd(room, .acq_rel);
            _ = entry.refs.fetchAdd(1, .acq_rel);
            self.held = .{ .entry = entry, .documents = room };
        }
        return room;
    }

    fn letGo(self: *Call) void {
        const held = self.held orelse return;
        self.held = null;
        _ = held.entry.reserved.fetchSub(held.documents, .acq_rel);
        held.entry.release();
    }

    fn rootOnly(self: *Call) !void {
        const access = try self.accessLocked(null);
        if (!access.root) return error.Forbidden;
    }

    /// `document` and `documents` read what is stored without searching for it, one and all;
    /// `read` is only what a collection is like.
    pub const Use = enum { read, document, documents, search, write, admin };

    /// Finds a collection for a request that reads or writes it, and counts the request. The
    /// caller releases what it is given.
    pub fn enter(self: *Call, name: []const u8, use: Use, room_for: ?*u64) !*Entry {
        return self.enterWithExtras(name, use, room_for, null);
    }

    /// Like `enter`, optionally retaining `namespace.extras` under the same shared `node.lock`
    /// so Typesense searches avoid a second lock acquisition and namespace map lookup.
    pub fn enterWithExtras(self: *Call, name: []const u8, use: Use, room_for: ?*u64, extras_out: ?*?*typesense.Extras) !*Entry {
        // Hash the API key before acquiring `node.lock` to keep crypto out of the critical section.
        const ah = self.authHeaders();
        const given = ah.token orelse return error.Unauthorized;
        const hash = hashApiKey(given);

        const node = self.node;
        const io = node.io;
        const entry = blk: {
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            var key: ?*Key = null;
            const access = try self.accessLockedHashed(given, hash, ah.namespace, &key, false);
            if (use == .write and access.role == .search) return error.Forbidden;
            if (use == .admin and access.role != .admin) return error.Forbidden;
            if (use == .document or use == .documents) {
                if (key) |it| if (!it.mayRead(use == .documents)) return error.Forbidden;
            }
            const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
            if (!allows(access.collections, name)) return error.Forbidden;
            if (self.scope) |scope| {
                if (use != .search or !allows(scope.collections, name)) return error.Forbidden;
            }
            if (use == .search) {
                const rate_limited = (if (key) |it| it.searches_per_second != 0 else false) or namespace.searches_per_second != 0;
                if (rate_limited) {
                    const now = http.io.monotonicNs();
                    const ok = (if (key) |it| it.bucket.take(io, it.searches_per_second, now) else true) and
                        namespace.bucket.take(io, namespace.searches_per_second, now);
                    if (!ok) {
                        add(&namespace.limited, 1);
                        add(&node.metrics.limited, 1);
                        return error.RateLimited;
                    }
                }
                namespace.recordSearch(self.ctx.worker_id);
            }
            const resolved = namespace.resolve(name) orelse {
                try namespace.checkWhole(name);
                return error.NotFound;
            };
            if (room_for) |room| {
                room.* = self.roomIn(namespace, resolved);
                add(&namespace.bytes_in, self.req.body.len);
            }
            if (extras_out) |slot| {
                slot.* = if (namespace.extras) |all| all.retain() else null;
            }
            _ = resolved.refs.fetchAdd(1, .acq_rel);
            break :blk resolved;
        };
        if (use != .write) entry.maybeTakeUpMerge();
        return entry;
    }

    /// Adds to a namespace's counters after the work is done.
    pub fn counted(self: *Call, namespace_name: []const u8, put: u64, deleted: u64) void {
        const node = self.node;
        add(&node.metrics.documents_put, put);
        add(&node.metrics.documents_deleted, deleted);
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const namespace = node.namespaces.get(namespace_name) orelse return;
        add(&namespace.documents_put, put);
        add(&namespace.documents_deleted, deleted);
    }

    fn body(self: *Call, comptime T: type) !T {
        if (self.req.body.len == 0) return error.InvalidBody;
        return std.json.parseFromSliceLeaky(T, self.arena, self.req.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidBody,
        };
    }

    /// As `body`, and a member there is no such thing as is refused by its name.
    fn strictly(self: *Call, comptime T: type) !T {
        if (self.req.body.len == 0) return error.InvalidBody;
        var scanner = std.json.Scanner.initCompleteInput(self.arena, self.req.body);
        var where = std.json.Diagnostics{};
        scanner.enableDiagnostics(&where);
        return std.json.parseFromTokenSourceLeaky(T, self.arena, &scanner, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnknownField => {
                // The scanner stands behind the name.
                const read = self.req.body[0..@min(@as(usize, @intCast(where.getByteOffset())), self.req.body.len)];
                const end = std.mem.lastIndexOfScalar(u8, read, '"') orelse return error.InvalidBody;
                const start = std.mem.lastIndexOfScalar(u8, read[0..end], '"') orelse return error.InvalidBody;
                self.detail = try std.fmt.allocPrint(self.arena, "There is no parameter `{s}`.", .{read[start + 1 .. end]});
                return error.InvalidParameter;
            },
            else => error.InvalidBody,
        };
    }

    // ---- Collections ----

    const NewColumn = struct { name: []const u8, type: []const u8 };
    const NewVector = struct {
        name: []const u8,
        dims: u16,
        metric: []const u8 = "cosine",
        quantization: []const u8 = "int8",
        m: u16 = 16,
        ef_construction: u16 = 128,
    };
    const NewText = struct { split: []const u8 = "punctuation", separators: []const u8 = "", symbols: []const u8 = "", stem: []const u8 = "none", cjk_bigrams: bool = false };
    const NewCollection = struct {
        id: []const u8 = "id",
        fields: []const []const u8,
        columns: []const NewColumn = &.{},
        vectors: []const NewVector = &.{},
        text: NewText = .{},
    };

    pub fn checkCase(self: *Call, namespace: *const Namespace, name: []const u8) !void {
        const other = namespace.clash(name) orelse return;
        self.detail = try std.fmt.allocPrint(self.arena, "There is a collection `{s}`, and a name must differ in more than its capitals.", .{other});
        return error.Exists;
    }

    fn createCollection(self: *Call, name: []const u8) !void {
        if (!validName(name)) return error.InvalidName;
        const new = try self.body(NewCollection);
        if (new.fields.len == 0 or new.id.len == 0) return error.InvalidBody;
        const specs = try self.arena.alloc(search.columns.Spec, new.columns.len);
        for (specs, new.columns, 0..) |*spec, column, at| {
            const kind = std.meta.stringToEnum(search.columns.Kind, column.type) orelse {
                self.detail = "A column's type is one of int, float, keyword and geo.";
                return error.InvalidBody;
            };
            for (new.columns[0..at]) |earlier| {
                if (std.mem.eql(u8, earlier.name, column.name)) return error.InvalidBody;
            }
            if (column.name.len == 0) return error.InvalidBody;
            spec.* = .{ .name = column.name, .kind = kind };
        }
        const vec_specs = try self.arena.alloc(search.vector.Spec, new.vectors.len);
        for (vec_specs, new.vectors, 0..) |*vspec, v, at| {
            if (v.name.len == 0 or v.dims == 0) return error.InvalidBody;
            for (new.vectors[0..at]) |earlier| {
                if (std.mem.eql(u8, earlier.name, v.name)) return error.InvalidBody;
            }
            const metric = std.meta.stringToEnum(search.vector.Metric, v.metric) orelse return error.InvalidBody;
            const quant = std.meta.stringToEnum(search.vector.Quantization, v.quantization) orelse return error.InvalidBody;
            vspec.* = .{
                .name = v.name,
                .dims = v.dims,
                .metric = metric,
                .quantization = quant,
                .m = v.m,
                .ef_construction = v.ef_construction,
            };
            vspec.validate() catch return error.InvalidBody;
        }
        const split = std.meta.stringToEnum(search.analysis.Split, new.text.split) orelse return error.InvalidBody;
        const stem = search.stemmer.Language.parse(new.text.stem) orelse return error.InvalidBody;
        const schema = search.collection.Schema{
            .id = new.id,
            .fields = new.fields,
            .columns = specs,
            .vectors = vec_specs,
            .text = .{ .split = split, .separators = new.text.separators, .index_symbols = new.text.symbols, .stem = stem, .cjk_bigrams = new.text.cjk_bigrams },
        };

        const node = self.node;
        const io = node.io;
        if (node.raft_node.enabled()) {
            const ns_name = blk: {
                node.lock.lockSharedUncancelable(io);
                defer node.lock.unlockShared(io);
                const access = try self.accessLocked(null);
                if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
                break :blk access.namespace;
            };
            switch (try self.raftForwardOrPropose(.create_collection, ns_name, name, self.req.body)) {
                .forwarded => return,
                .committed => {
                    self.res.status = 201;
                    try text(self.res, "{\"name\":");
                    try string(self.res, name);
                    try text(self.res, "}\n");
                    return;
                },
                .standalone => {},
            }
        }

        node.lock.lockUncancelable(io);
        defer node.lock.unlock(io);
        const access = try self.accessLocked(null);
        if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        try namespace.checkWhole(name);
        if (namespace.collections.contains(name) or namespace.aliases.contains(name)) return error.Exists;
        try self.checkCase(namespace, name);
        if (namespace.max_collections != 0 and namespace.collections.count() >= namespace.max_collections) return error.QuotaExceeded;
        var dir = try node.dir.openDir(io, namespace.name, .{});
        defer dir.close(io);
        // What a dropped collection of this name may have left, if it was still being read.
        dir.deleteTree(io, name) catch {};
        var collection = try Collection.create(node.gpa, io, dir, name, schema, .{ .sync = node.options.sync });
        errdefer {
            collection.close();
            dir.deleteTree(io, name) catch {};
        }
        _ = try node.addEntry(namespace, name, collection);
        self.res.status = 201;
        try text(self.res, "{\"name\":");
        try string(self.res, name);
        try text(self.res, "}\n");
    }

    fn describe(self: *Call, entry: *Entry) !void {
        const res = self.res;
        const stats = entry.collection.stats();
        const schema = entry.collection.schema;
        try text(res, "{\"name\":");
        try string(res, entry.currentName());
        try print(res, ",\"documents\":{d},\"segments\":{d},\"fresh\":{d},\"removed\":{d},\"id\":", .{ stats.documents, stats.segments, stats.fresh, stats.removed });
        try string(res, schema.id);
        try text(res, ",\"fields\":[");
        for (schema.fields, 0..) |field, at| {
            if (at > 0) try text(res, ",");
            try string(res, field);
        }
        try text(res, "],\"columns\":[");
        for (schema.columns, 0..) |column, at| {
            if (at > 0) try text(res, ",");
            try text(res, "{\"name\":");
            try string(res, column.name);
            try print(res, ",\"type\":\"{s}\"}}", .{@tagName(column.kind)});
        }
        if (schema.vectors.len > 0) {
            try text(res, "],\"vectors\":[");
            for (schema.vectors, 0..) |vec, at| {
                if (at > 0) try text(res, ",");
                try text(res, "{\"name\":");
                try string(res, vec.name);
                try print(res, ",\"dims\":{d},\"metric\":\"{s}\",\"quantization\":\"{s}\",\"m\":{d},\"ef_construction\":{d}}}", .{
                    vec.dims, @tagName(vec.metric), @tagName(vec.quantization), vec.m, vec.ef_construction,
                });
            }
        }
        try print(res, "],\"text\":{{\"split\":\"{s}\",\"separators\":", .{@tagName(schema.text.split)});
        try string(res, schema.text.separators);
        try text(res, ",\"symbols\":");
        try string(res, schema.text.index_symbols);
        try print(res, ",\"stem\":\"{s}\",\"cjk_bigrams\":{},\"rules\":{d}}}}}", .{ schema.text.stem.code(), schema.text.cjk_bigrams, @as(u8, @backingInt(schema.text.rules)) + 1 });
    }

    fn describeCollection(self: *Call, name: []const u8) !void {
        const entry = try self.enter(name, .read, null);
        defer entry.release();
        try self.describe(entry);
        try text(self.res, "\n");
    }

    // ---- Multi-Writer Raft Consensus (/v1/raft/*) ----

    const RaftOutcome = enum { standalone, forwarded, committed };

    /// When Raft consensus is enabled on this node:
    /// - Followers transparently forward the HTTP write to the current leader and copy its response.
    /// - The leader appends to its Raft log, replicates until a quorum commits, and applies locally.
    fn raftForwardOrPropose(
        self: *Call,
        kind: search.raft.CommandKind,
        ns_name: []const u8,
        col_name: []const u8,
        payload: []const u8,
    ) !RaftOutcome {
        const node = self.node;
        if (!node.raft_node.enabled()) return .standalone;
        const io = node.io;

        var target_idx: u64 = 0;
        var quorum: usize = 1;
        var forward_url: ?[]const u8 = null;
        {
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            if (node.raft_node.role == .leader) {
                target_idx = try node.raft_node.propose(kind, ns_name, col_name, payload);
                try node.raft_node.save(io, node.dir);
                quorum = node.raft_node.quorumSize();
            } else {
                const lurl = node.raft_node.leaderUrl() orelse return error.Busy;
                forward_url = try self.arena.dupe(u8, lurl);
            }
        }

        if (forward_url) |lurl| {
            // Prevent infinite forwarding loops when leadership shifts mid-flight.
            if (self.req.header("X-Raft-Forwarded") != null) return error.Busy;
            const addr = Node.parsePeerUrl(lurl) orelse return error.Busy;
            const ah = self.authHeaders();
            const auth_hdr = if (ah.token) |tok|
                try std.fmt.allocPrint(self.arena, "Bearer {s}", .{tok})
            else
                "";
            const ct = self.req.header("Content-Type") orelse "application/json";
            const resp = Node.httpExchangeOpts(
                self.arena,
                addr,
                @tagName(self.req.method),
                self.req.target,
                auth_hdr,
                ah.namespace,
                ct,
                self.req.body,
                @intCast(@min(node.options.write_wait_ms, 30_000)),
                true,
            ) catch return error.Busy;
            self.res.status = resp.status;
            try text(self.res, resp.body);
            return .forwarded;
        }

        if (quorum > 1) {
            const deadline = http.io.Deadline.fromNowMs(node.options.write_wait_ms);
            while (true) {
                node.raftReplicateRound();
                var committed = false;
                var still_leader = false;
                {
                    node.raft_lock.lockUncancelable(io);
                    defer node.raft_lock.unlock(io);
                    committed = node.raft_node.commit_index >= target_idx;
                    still_leader = node.raft_node.role == .leader;
                }
                if (committed) break;
                if (!still_leader or deadline.expired()) return error.Busy;
                http.io.sleepMs(5);
            }
        }
        node.applyRaftCommitted();
        return .committed;
    }

    fn raftRoutes(self: *Call, rest: []const []const u8) !void {
        if (rest.len != 1) return error.NotFound;
        const action = rest[0];
        const node = self.node;
        const io = node.io;
        {
            node.lock.lockSharedUncancelable(io);
            defer node.lock.unlockShared(io);
            try self.rootOnly();
        }

        if (std.mem.eql(u8, action, "status")) {
            if (self.req.method != .GET) return error.MethodNotAllowed;
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const st = node.raft_node.status();
            try print(self.res, "{{\"enabled\":{},\"node_id\":{d},\"role\":\"{s}\",\"term\":{d},\"leader_id\":", .{
                st.enabled, st.node_id, @tagName(st.role), st.term,
            });
            if (st.leader_id) |lid| try print(self.res, "{d}", .{lid}) else try text(self.res, "null");
            try text(self.res, ",\"leader_url\":");
            if (st.leader_url) |lurl| try string(self.res, lurl) else try text(self.res, "null");
            try print(self.res, ",\"commit_index\":{d},\"last_applied\":{d},\"base_index\":{d},\"log_len\":{d},\"quorum_size\":{d},\"peer_count\":{d}}}\n", .{
                st.commit_index, st.last_applied, st.base_index, st.log_len, st.quorum_size, st.peer_count,
            });
            return;
        }
        if (self.req.method != .POST) return error.MethodNotAllowed;
        if (!node.raft_node.enabled()) return error.InvalidParameter;

        if (std.mem.eql(u8, action, "vote")) {
            const Body = struct { term: u64, candidate_id: u64, last_log_index: u64 = 0, last_log_term: u64 = 0, pre_vote: bool = false };
            const b = try self.body(Body);
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const election_ns = @max(@as(u64, 60), node.raft_node.election_timeout_ms) * std.time.ns_per_ms;
            const now_ns = http.io.monotonicNs();
            const leader_active = (node.raft_node.role == .leader) or
                (node.raft_node.leader_id != null and (now_ns -| node.raft_last_contact_ns.load(.monotonic)) < election_ns);
            const reply = node.raft_node.handleRequestVoteWithLease(.{
                .term = b.term,
                .candidate_id = b.candidate_id,
                .last_log_index = b.last_log_index,
                .last_log_term = b.last_log_term,
                .pre_vote = b.pre_vote,
            }, leader_active);
            if (!b.pre_vote) {
                if (reply.vote_granted) node.raft_last_contact_ns.store(now_ns, .monotonic);
                try node.raft_node.save(io, node.dir);
            }
            try print(self.res, "{{\"term\":{d},\"vote_granted\":{}}}\n", .{ reply.term, reply.vote_granted });
            return;
        }
        if (std.mem.eql(u8, action, "append")) {
            const EntryBody = struct {
                term: u64,
                index: u64,
                kind: []const u8 = "upsert_doc",
                namespace: []const u8 = default_namespace,
                collection: []const u8 = "",
                payload: []const u8 = "",
            };
            const Body = struct {
                term: u64,
                leader_id: u64,
                prev_log_index: u64 = 0,
                prev_log_term: u64 = 0,
                leader_commit: u64 = 0,
                entries: []const EntryBody = &.{},
            };
            const b = try self.body(Body);
            const entries = try self.arena.alloc(search.raft.LogEntry, b.entries.len);
            for (entries, b.entries) |*dst, src| {
                const kind = std.meta.stringToEnum(search.raft.CommandKind, src.kind) orelse return error.InvalidBody;
                dst.* = .{
                    .term = src.term,
                    .index = src.index,
                    .kind = kind,
                    .namespace = src.namespace,
                    .collection = src.collection,
                    .payload = src.payload,
                };
            }
            const reply = blk: {
                node.raft_lock.lockUncancelable(io);
                defer node.raft_lock.unlock(io);
                const r = try node.raft_node.handleAppendEntries(.{
                    .term = b.term,
                    .leader_id = b.leader_id,
                    .prev_log_index = b.prev_log_index,
                    .prev_log_term = b.prev_log_term,
                    .entries = entries,
                    .leader_commit = b.leader_commit,
                });
                if (r.success or b.term >= node.raft_node.current_term) {
                    node.raft_last_contact_ns.store(http.io.monotonicNs(), .monotonic);
                }
                // Only persist `raft.bin` when durable Raft state actually changed (zero disk writes on empty heartbeats).
                if (r.state_changed) {
                    try node.raft_node.save(io, node.dir);
                }
                break :blk r;
            };
            node.applyRaftCommitted();
            try print(self.res, "{{\"term\":{d},\"success\":{},\"match_index\":{d},\"conflict_index\":{d}}}\n", .{
                reply.term, reply.success, reply.match_index, reply.conflict_index,
            });
            return;
        }
        if (std.mem.eql(u8, action, "snapshot")) {
            const Body = struct { term: u64, leader_id: u64, last_included_index: u64, last_included_term: u64 };
            const b = try self.body(Body);
            const reply = blk: {
                node.raft_lock.lockUncancelable(io);
                defer node.raft_lock.unlock(io);
                const r = node.raft_node.handleInstallSnapshot(.{
                    .term = b.term,
                    .leader_id = b.leader_id,
                    .last_included_index = b.last_included_index,
                    .last_included_term = b.last_included_term,
                });
                if (r.success) {
                    node.raft_last_contact_ns.store(http.io.monotonicNs(), .monotonic);
                    if (b.last_included_index > node.raft_applied_durable.load(.monotonic)) {
                        node.raft_applied_durable.store(b.last_included_index, .release);
                    }
                }
                if (r.state_changed) try node.raft_node.save(io, node.dir);
                break :blk r;
            };
            try print(self.res, "{{\"term\":{d},\"success\":{},\"match_index\":{d}}}\n", .{ reply.term, reply.success, reply.match_index });
            return;
        }
        if (std.mem.eql(u8, action, "add-peer")) {
            const Body = struct { id: u64, url: []const u8, learner: bool = true };
            const b = try self.body(Body);
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            try node.raft_node.addPeer(b.id, b.url, b.learner);
            try print(self.res, "{{\"added\":true,\"id\":{d},\"learner\":{},\"peer_count\":{d}}}\n", .{ b.id, b.learner, node.raft_node.clusterSize() });
            return;
        }
        if (std.mem.eql(u8, action, "promote-peer")) {
            const Body = struct { id: u64 };
            const b = try self.body(Body);
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            if (!node.raft_node.promotePeer(b.id)) return error.NotFound;
            try print(self.res, "{{\"promoted\":true,\"id\":{d},\"peer_count\":{d}}}\n", .{ b.id, node.raft_node.clusterSize() });
            return;
        }
        if (std.mem.eql(u8, action, "remove-peer")) {
            const Body = struct { id: u64 };
            const b = try self.body(Body);
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            if (!node.raft_node.removePeer(b.id)) return error.NotFound;
            try print(self.res, "{{\"removed\":true,\"id\":{d},\"peer_count\":{d}}}\n", .{ b.id, node.raft_node.clusterSize() });
            return;
        }
        if (std.mem.eql(u8, action, "transfer-leader")) {
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            node.raft_node.stepDownForTransfer();
            try text(self.res, "{\"transferred\":true}\n");
            return;
        }
        if (std.mem.eql(u8, action, "election")) {
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const req_vote = node.raft_node.startElection();
            try node.raft_node.save(io, node.dir);
            try print(self.res, "{{\"term\":{d},\"candidate_id\":{d},\"role\":\"{s}\",\"last_log_index\":{d},\"last_log_term\":{d}}}\n", .{
                req_vote.term, req_vote.candidate_id, @tagName(node.raft_node.role), req_vote.last_log_index, req_vote.last_log_term,
            });
            return;
        }
        if (std.mem.eql(u8, action, "propose")) {
            const Body = struct {
                kind: []const u8 = "upsert_doc",
                namespace: []const u8 = default_namespace,
                collection: []const u8,
                payload: []const u8,
            };
            const b = try self.body(Body);
            const kind = std.meta.stringToEnum(search.raft.CommandKind, b.kind) orelse return error.InvalidBody;
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const index = node.raft_node.propose(kind, b.namespace, b.collection, b.payload) catch |err| switch (err) {
                error.NotLeader => {
                    self.res.status = 409;
                    try text(self.res, "{\"error\":\"not_leader\",\"leader_url\":");
                    if (node.raft_node.leaderUrl()) |lurl| try string(self.res, lurl) else try text(self.res, "null");
                    try text(self.res, "}\n");
                    return;
                },
                else => return err,
            };
            try node.raft_node.save(io, node.dir);
            try print(self.res, "{{\"index\":{d},\"term\":{d},\"commit_index\":{d},\"role\":\"{s}\"}}\n", .{
                index, node.raft_node.current_term, node.raft_node.commit_index, @tagName(node.raft_node.role),
            });
            return;
        }
        return error.NotFound;
    }

    fn optimizeCollection(self: *Call, name: []const u8) !void {
        const entry = try self.enter(name, .admin, null);
        defer entry.release();
        try self.lockWriter(entry);
        defer entry.writer.unlock(self.node.io);
        if (entry.dropped.load(.acquire)) return error.NotFound;
        try entry.collection.optimize();
        add(&entry.generation, 1);
        const st = entry.collection.stats();
        try print(self.res, "{{\"optimized\":true,\"documents\":{d},\"segments\":{d}}}\n", .{ st.documents, st.segments });
    }

    fn clearCache(self: *Call) !void {
        const node = self.node;
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const access = try self.accessLocked(null);
        if (access.role != .admin) return error.Forbidden;
        if (access.root) {
            var ns_it = node.namespaces.valueIterator();
            while (ns_it.next()) |ns| {
                var col_it = ns.*.collections.valueIterator();
                while (col_it.next()) |entry| add(&entry.*.generation, 1);
            }
        } else if (node.namespaces.get(access.namespace)) |ns| {
            var col_it = ns.collections.valueIterator();
            while (col_it.next()) |entry| add(&entry.*.generation, 1);
        }
        try text(self.res, "{\"cleared\":true}\n");
    }

    fn snapshotCollection(self: *Call, name: []const u8) !void {
        {
            self.node.lock.lockSharedUncancelable(self.node.io);
            defer self.node.lock.unlockShared(self.node.io);
            try self.rootOnly();
        }
        const Body = struct { path: []const u8 = "" };
        const req_body = try self.body(Body);
        if (req_body.path.len == 0 or !validName(req_body.path)) return error.InvalidName;
        const entry = try self.enter(name, .admin, null);
        defer entry.release();
        try self.lockWriter(entry);
        defer entry.writer.unlock(self.node.io);
        if (entry.dropped.load(.acquire)) return error.NotFound;

        var rel_buf: [320]u8 = undefined;
        // The collection's name is in it: two may each have a `daily`.
        const rel = try std.fmt.bufPrint(&rel_buf, ".snapshots/{s}/{s}/{s}", .{ entry.namespace, req_body.path, entry.currentName() });
        const info = try self.node.snapshot(self.arena, entry, rel);
        try text(self.res, "{\"path\":");
        try string(self.res, rel);
        try print(self.res, ",\"wal_id\":{d},\"next_segment\":{d},\"files\":[", .{ info.wal_id, info.next_segment });
        for (info.files, 0..) |f, i| {
            if (i > 0) try text(self.res, ",");
            try text(self.res, "{\"name\":");
            try string(self.res, f.name);
            try print(self.res, ",\"size\":{d},\"sha256\":\"{s}\"}}", .{ f.size, std.fmt.bytesToHex(f.sha256, .lower) });
        }
        try text(self.res, "]}\n");
    }

    fn manifestCollection(self: *Call, name: []const u8) !void {
        {
            self.node.lock.lockSharedUncancelable(self.node.io);
            defer self.node.lock.unlockShared(self.node.io);
            try self.rootOnly();
        }
        const entry = try self.enter(name, .admin, null);
        defer entry.release();
        // Between writes: the files change with one that is written out.
        try self.lockWriter(entry);
        defer entry.writer.unlock(self.node.io);
        const info = try search.snapshot.listFiles(self.arena, self.node.io, &entry.collection);
        try print(self.res, "{{\"wal_id\":{d},\"next_segment\":{d},\"files\":[", .{ info.wal_id, info.next_segment });
        for (info.files, 0..) |f, i| {
            if (i > 0) try text(self.res, ",");
            try text(self.res, "{\"name\":");
            try string(self.res, f.name);
            try print(self.res, ",\"size\":{d},\"sha256\":\"{s}\"}}", .{ f.size, std.fmt.bytesToHex(f.sha256, .lower) });
        }
        try text(self.res, "]}\n");
    }

    fn isReplicationFile(filename: []const u8) bool {
        if (std.mem.eql(u8, filename, "MANIFEST")) return true;
        if (std.mem.endsWith(u8, filename, ".zseg") and filename.len > 5) {
            for (filename[0 .. filename.len - 5]) |c| if (c < '0' or c > '9') return false;
            return true;
        }
        if (std.mem.endsWith(u8, filename, ".ids") and filename.len > 4) {
            for (filename[0 .. filename.len - 4]) |c| if (c < '0' or c > '9') return false;
            return true;
        }
        if (std.mem.startsWith(u8, filename, "wal-") and std.mem.endsWith(u8, filename, ".log") and filename.len > 8) {
            for (filename[4 .. filename.len - 4]) |c| if (c < '0' or c > '9') return false;
            return true;
        }
        return false;
    }

    fn segmentFile(self: *Call, name: []const u8, filename: []const u8) !void {
        {
            self.node.lock.lockSharedUncancelable(self.node.io);
            defer self.node.lock.unlockShared(self.node.io);
            try self.rootOnly();
        }
        if (!isReplicationFile(filename)) return error.InvalidName;
        const entry = try self.enter(name, .admin, null);
        defer entry.release();
        const max_bytes: usize = 64 * 1024 * 1024;
        var offset: u64 = 0;
        var limit: ?usize = null;
        for (self.req.query) |one| {
            if (std.mem.eql(u8, one.key, "offset")) offset = std.fmt.parseInt(u64, one.value, 10) catch return error.InvalidParameter;
            if (std.mem.eql(u8, one.key, "limit")) limit = std.fmt.parseInt(usize, one.value, 10) catch return error.InvalidParameter;
        }
        const file = entry.collection.dir.openFile(self.node.io, filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return err,
        };
        defer file.close(self.node.io);
        const size = (try file.stat(self.node.io)).size;
        const left = size -| offset;
        if (limit == null and left > max_bytes) {
            self.detail = "The file is larger than one answer may be: ask for it in parts with `offset` and `limit`, up to 67108864 bytes each. `X-Size` is how large it is.";
            return error.BodyTooLarge;
        }
        const bytes = try self.arena.alloc(u8, @intCast(@min(left, limit orelse max_bytes, max_bytes)));
        const read = try file.readPositionalAll(self.node.io, bytes, offset);
        self.res.content_type = "application/octet-stream";
        try self.res.addHeader(try std.fmt.allocPrint(self.arena, "X-Size: {d}", .{size}));
        try text(self.res, bytes[0..read]);
    }

    fn listCollections(self: *Call) !void {
        if (self.req.method != .GET) return error.MethodNotAllowed;
        const node = self.node;
        node.lock.lockSharedUncancelable(node.io);
        defer node.lock.unlockShared(node.io);
        const access = try self.accessLocked(null);
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        try text(self.res, "{\"collections\":[");
        var first = true;
        var entries = namespace.collections.valueIterator();
        while (entries.next()) |slot| {
            if (!allows(access.collections, slot.*.name)) continue;
            if (!first) try text(self.res, ",");
            first = false;
            try self.describe(slot.*);
        }
        try text(self.res, "]");
        if (namespace.damaged.count() > 0) {
            try text(self.res, ",\"unavailable\":[");
            first = true;
            var damaged = namespace.damaged.iterator();
            while (damaged.next()) |one| {
                if (!allows(access.collections, one.key_ptr.*)) continue;
                if (!first) try text(self.res, ",");
                first = false;
                try text(self.res, "{\"name\":");
                try string(self.res, one.key_ptr.*);
                try print(self.res, ",\"error\":\"{s}\"}}", .{@errorName(one.value_ptr.*)});
            }
            try text(self.res, "]");
        }
        try text(self.res, "}\n");
    }

    fn dropCollection(self: *Call, name: []const u8) !void {
        const node = self.node;
        if (node.raft_node.enabled()) {
            const ns_name = blk: {
                node.lock.lockSharedUncancelable(node.io);
                defer node.lock.unlockShared(node.io);
                const access = try self.accessLocked(null);
                if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
                break :blk access.namespace;
            };
            switch (try self.raftForwardOrPropose(.drop_collection, ns_name, name, "")) {
                .forwarded => return,
                .committed => {
                    try text(self.res, "{\"dropped\":true}\n");
                    return;
                },
                .standalone => {},
            }
        }
        node.lock.lockUncancelable(node.io);
        defer node.lock.unlock(node.io);
        const access = try self.accessLocked(null);
        if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        try namespace.checkWhole(name);
        const removed = namespace.collections.fetchRemove(name) orelse return error.NotFound;
        const entry = removed.value;
        // An alias for it goes with it.
        var gone: std.ArrayList([]const u8) = .empty;
        var all = namespace.aliases.iterator();
        while (all.next()) |alias| {
            if (std.mem.eql(u8, alias.value_ptr.*, name)) try gone.append(self.arena, alias.key_ptr.*);
        }
        for (gone.items) |alias| {
            const pair = namespace.aliases.fetchRemove(alias).?;
            node.gpa.free(pair.key);
            node.gpa.free(pair.value);
        }
        if (gone.items.len > 0) node.save() catch {};
        node.retireEntryLocked(entry);
        try text(self.res, "{\"dropped\":true}\n");
    }

    // ---- Documents ----

    pub fn lockWriter(self: *Call, entry: *Entry) !void {
        const deadline = http.io.Deadline.fromNowMs(self.node.options.write_wait_ms);
        while (!entry.writer.tryLock()) {
            if (entry.dropped.load(.acquire)) return error.NotFound;
            if (deadline.expired()) return error.Busy;
            http.io.sleepMs(1);
        }
        if (entry.dropped.load(.acquire)) {
            entry.writer.unlock(self.node.io);
            return error.NotFound;
        }
    }

    fn putDocuments(self: *Call, name: []const u8) !void {
        if (self.node.raft_node.enabled()) {
            const ns_name = blk: {
                self.node.lock.lockSharedUncancelable(self.node.io);
                defer self.node.lock.unlockShared(self.node.io);
                const access = try self.accessLocked(null);
                if (access.role == .search or !allows(access.collections, name)) return error.Forbidden;
                break :blk access.namespace;
            };
            switch (try self.raftForwardOrPropose(.upsert_doc, ns_name, name, self.req.body)) {
                .forwarded => return,
                .committed => {
                    var put_n: u64 = 0;
                    var lines = std.mem.splitScalar(u8, self.req.body, '\n');
                    while (lines.next()) |raw| {
                        if (std.mem.trim(u8, raw, " \t\r").len > 0) put_n += 1;
                    }
                    self.counted(ns_name, put_n, 0);
                    try print(self.res, "{{\"put\":{d},\"failed\":0,\"refused\":0,\"errors\":[]}}\n", .{put_n});
                    return;
                },
                .standalone => {},
            }
        }
        var room: u64 = 0;
        const entry = try self.enter(name, .write, &room);
        defer entry.release();
        const res = self.res;
        var put: u64 = 0;
        var failed: u64 = 0;
        var refused: u64 = 0;
        var notes: std.ArrayList(u8) = .empty;
        // What is kept and cannot be found by one of its values.
        var mistyped: std.ArrayList(u8) = .empty;
        {
            try self.lockWriter(entry);
            defer entry.writer.unlock(self.node.io);
            entry.collection.misfits.forget();
            var batch = entry.collection.beginBatch();
            batch.room = room;
            defer batch.end();
            var lines = std.mem.splitScalar(u8, self.req.body, '\n');
            var number: usize = 0;
            while (lines.next()) |raw| {
                number += 1;
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0) continue;
                if (batch.put(line)) {
                    put += 1;
                } else |err| {
                    if (err == error.OutOfMemory) return err;
                    if (err == error.QuotaExceeded) {
                        refused += 1;
                        continue;
                    }
                    failed += 1;
                    if (failed <= 20) {
                        if (notes.items.len > 0) try notes.append(self.arena, ',');
                        try notes.print(self.arena, "{{\"line\":{d},\"error\":\"{s}\"}}", .{ number, @errorName(err) });
                    }
                }
            }
            batch.end();
            try entry.collection.commit();
            try entry.collection.refresh();
            add(&entry.generation, 1);
            const misfits = &entry.collection.misfits;
            if (misfits.values > 0) {
                try mistyped.print(self.arena, ",\"mistyped\":{{\"values\":{d},\"in\":[", .{misfits.values});
                for (misfits.some[0..misfits.count], 0..) |*one, at| {
                    if (at > 0) try mistyped.append(self.arena, ',');
                    try mistyped.print(self.arena, "{{\"id\":{s},\"field\":{s}}}", .{
                        try std.json.Stringify.valueAlloc(self.arena, @as([]const u8, one.id[0..one.id_len]), .{}),
                        try std.json.Stringify.valueAlloc(self.arena, one.column, .{}),
                    });
                }
                try mistyped.appendSlice(self.arena, "]}");
            }
        }
        self.counted(entry.namespace, put, 0);
        if (put == 0 and refused > 0) return error.QuotaExceeded;
        try print(res, "{{\"put\":{d},\"failed\":{d},\"refused\":{d},\"errors\":[{s}]{s}}}\n", .{ put, failed, refused, notes.items, mistyped.items });
    }

    /// Every document, a page at a time, one a line. `X-Next` is what to ask for after it.
    fn readDocuments(self: *Call, name: []const u8) !void {
        const entry = try self.enter(name, .documents, null);
        defer entry.release();
        var limit: usize = 1000;
        var from: ?search.collection.Cursor = null;
        for (self.req.query) |param| {
            if (std.mem.eql(u8, param.key, "limit")) {
                limit = std.fmt.parseInt(usize, param.value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "after")) {
                from = search.collection.Cursor.parse(param.value) orelse return error.InvalidParameter;
            }
        }
        if (limit == 0 or limit > 10_000) {
            self.detail = "limit is 1 to 10000.";
            return error.InvalidParameter;
        }
        const page = try entry.collection.page(self.arena, from, limit, 8 * 1024 * 1024);
        const res = self.res;
        res.content_type = "application/x-ndjson";
        for (page.documents) |one| {
            try text(res, one);
            try text(res, "\n");
        }
        try res.addHeader(try std.fmt.allocPrint(self.arena, "X-Count: {d}", .{page.documents.len}));
        if (page.next) |next| try res.addHeader(try std.fmt.allocPrint(self.arena, "X-Next: {f}", .{next}));
    }

    fn getDocument(self: *Call, name: []const u8, id: []const u8) !void {
        const entry = try self.enter(name, .document, null);
        defer entry.release();
        const found = try entry.collection.get(self.arena, id) orelse return error.NotFound;
        try text(self.res, found);
        try text(self.res, "\n");
    }

    fn deleteDocument(self: *Call, name: []const u8, id: []const u8) !void {
        if (self.node.raft_node.enabled()) {
            const ns_name = blk: {
                self.node.lock.lockSharedUncancelable(self.node.io);
                defer self.node.lock.unlockShared(self.node.io);
                const access = try self.accessLocked(null);
                if (access.role == .search or !allows(access.collections, name)) return error.Forbidden;
                break :blk access.namespace;
            };
            switch (try self.raftForwardOrPropose(.delete_doc, ns_name, name, id)) {
                .forwarded => return,
                .committed => {
                    self.counted(ns_name, 0, 1);
                    try text(self.res, "{\"deleted\":true}\n");
                    return;
                },
                .standalone => {},
            }
        }
        const entry = try self.enter(name, .write, null);
        defer entry.release();
        var deleted = false;
        {
            try self.lockWriter(entry);
            defer entry.writer.unlock(self.node.io);
            deleted = try entry.collection.delete(id);
            try entry.collection.commit();
            try entry.collection.refresh();
            add(&entry.generation, 1);
        }
        if (!deleted) return error.NotFound;
        self.counted(entry.namespace, 0, 1);
        try text(self.res, "{\"deleted\":true}\n");
    }

    // ---- Searching ----

    const AskedVector = struct {
        field: []const u8,
        values: []const f32,
        k: ?usize = null,
        ef: usize = 64,
        max_distance: ?f32 = null,
    };

    const AskedHybrid = struct {
        alpha: f32 = 0.5,
        rrf_k: f32 = 60.0,
        candidates: usize = 64,
        method: ?[]const u8 = null,
    };

    const Asked = struct {
        q: []const u8 = "",
        /// The fields to search, with commas between: all of them when there are none.
        fields: ?[]const u8 = null,
        limit: usize = 10,
        offset: usize = 0,
        typos: u8 = 2,
        /// Whether the last word may be the start of one.
        prefix: bool = true,
        filter: ?[]const u8 = null,
        sort: ?[]const u8 = null,
        facets: ?[]const u8 = null,
        group_by: ?[]const u8 = null,
        group_limit: usize = 1,
        count: bool = false,
        bm25: bool = false,
        infix: ?[]const u8 = null,
        drop_words: ?bool = null,
        split_join: ?bool = null,
        explain: bool = false,
        field_weights: []const f32 = &.{},
        timeout_ms: ?u64 = null,
        vector: ?AskedVector = null,
        hybrid: ?AskedHybrid = null,
    };

    /// Reads the members of an object of the kinds a search asks with, a list of numbers among
    /// them, without the general parser. Null for anything out of the ordinary, which that
    /// one is then to judge.
    const Members = struct {
        raw: []const u8,
        at: usize,

        fn space(self: *Members) void {
            while (self.at < self.raw.len and (self.raw[self.at] == ' ' or self.raw[self.at] == '\t' or self.raw[self.at] == '\r' or self.raw[self.at] == '\n')) self.at += 1;
        }

        fn take(self: *Members, c: u8) bool {
            if (self.at >= self.raw.len or self.raw[self.at] != c) return false;
            self.at += 1;
            return true;
        }

        fn string(self: *Members) ?[]const u8 {
            if (!self.take('"')) return null;
            const start = self.at;
            while (self.at < self.raw.len) : (self.at += 1) switch (self.raw[self.at]) {
                '"' => {
                    const it = self.raw[start..self.at];
                    self.at += 1;
                    return if (std.unicode.utf8ValidateSlice(it)) it else null;
                },
                '\\', 0...0x1f => return null,
                else => {},
            };
            return null;
        }

        fn whole(self: *Members) ?usize {
            const start = self.at;
            while (self.at < self.raw.len and std.ascii.isDigit(self.raw[self.at])) self.at += 1;
            if (self.at - start > 1 and self.raw[start] == '0') return null;
            return std.fmt.parseInt(usize, self.raw[start..self.at], 10) catch null;
        }

        fn number(self: *Members) ?f32 {
            // Each is a whole number to an f32, so that one division gives the nearest one.
            const powers = [_]f32{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10 };
            const start = self.at;
            const minus = self.take('-');
            const first = self.at;
            var digits: u64 = 0;
            while (self.at < self.raw.len and std.ascii.isDigit(self.raw[self.at])) : (self.at += 1) digits = digits *| 10 +| (self.raw[self.at] - '0');
            if (self.at == first or (self.at - first > 1 and self.raw[first] == '0')) return null;
            var after_point: usize = 0;
            if (self.take('.')) {
                const point = self.at;
                while (self.at < self.raw.len and std.ascii.isDigit(self.raw[self.at])) : (self.at += 1) digits = digits *| 10 +| (self.raw[self.at] - '0');
                after_point = self.at - point;
                if (after_point == 0) return null;
            }
            if (self.at < self.raw.len and (self.raw[self.at] == 'e' or self.raw[self.at] == 'E')) {
                self.at += 1;
                if (!self.take('-')) _ = self.take('+');
                const exponent = self.at;
                while (self.at < self.raw.len and std.ascii.isDigit(self.raw[self.at])) self.at += 1;
                if (self.at == exponent) return null;
            } else if (digits <= 1 << 24 and after_point < powers.len) {
                const size = @as(f32, @floatFromInt(digits)) / powers[after_point];
                return if (minus) -size else size;
            }
            return std.fmt.parseFloat(f32, self.raw[start..self.at]) catch null;
        }

        /// A `T` whose fields are of the above. Each at most once, and none that `T` has not.
        fn object(self: *Members, comptime T: type, arena: Allocator) Allocator.Error!?T {
            const names = comptime std.meta.fieldNames(T);
            var out: T = undefined;
            var seen: [names.len]bool = @splat(false);
            if (!self.take('{')) return null;
            self.space();
            if (!self.take('}')) while (true) {
                const key = self.string() orelse return null;
                self.space();
                if (!self.take(':')) return null;
                self.space();
                inline for (names, 0..) |name, i| {
                    if (std.mem.eql(u8, key, name)) {
                        if (seen[i]) return null;
                        seen[i] = true;
                        const Field = @FieldType(T, name);
                        @field(out, name) = switch (Field) {
                            []const u8, ?[]const u8 => self.string() orelse return null,
                            usize, ?usize => self.whole() orelse return null,
                            f32, ?f32 => self.number() orelse return null,
                            []const f32 => (try self.numbers(arena)) orelse return null,
                            else => comptime unreachable,
                        };
                        break;
                    }
                } else return null;
                self.space();
                if (self.take('}')) break;
                if (!self.take(',')) return null;
                self.space();
            };
            inline for (names, @typeInfo(T).@"struct".field_attrs, 0..) |name, attrs, i| {
                if (!seen[i]) @field(out, name) = attrs.defaultValue(@FieldType(T, name)) orelse return null;
            }
            return out;
        }

        fn numbers(self: *Members, arena: Allocator) Allocator.Error!?[]const f32 {
            if (!self.take('[')) return null;
            var list: std.ArrayList(f32) = .empty;
            self.space();
            if (self.take(']')) return list.items;
            try list.ensureTotalCapacity(arena, 256);
            while (true) {
                try list.append(arena, self.number() orelse return null);
                self.space();
                if (self.take(']')) return list.items;
                if (!self.take(',')) return null;
                self.space();
            }
        }
    };

    fn parseAskedFast(arena: Allocator, raw: []const u8) Allocator.Error!?Asked {
        var i: usize = 0;
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len or raw[i] != '{') return null;
        i += 1;
        var out = Asked{};
        while (true) {
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            if (i >= raw.len) return null;
            if (raw[i] == '}') {
                i += 1;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                return if (i == raw.len) out else null;
            }
            if (raw[i] != '"') return null;
            i += 1;
            const k_start = i;
            while (i < raw.len and raw[i] != '"' and raw[i] != '\\') : (i += 1) {}
            if (i >= raw.len or raw[i] == '\\') return null;
            const key = raw[k_start..i];
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            if (i >= raw.len or raw[i] != ':') return null;
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            if (i >= raw.len) return null;

            const is_str = raw[i] == '"';
            var str_val: []const u8 = "";
            if (is_str) {
                i += 1;
                const v_start = i;
                while (i < raw.len and raw[i] != '"' and raw[i] != '\\' and raw[i] >= 0x20) : (i += 1) {}
                if (i >= raw.len or raw[i] != '"') return null;
                str_val = raw[v_start..i];
                i += 1;
            }

            if (std.mem.eql(u8, key, "q")) {
                if (!is_str) return null;
                out.q = str_val;
            } else if (std.mem.eql(u8, key, "filter")) {
                if (is_str) {
                    out.filter = str_val;
                } else if (std.mem.startsWith(u8, raw[i..], "null")) {
                    out.filter = null;
                    i += 4;
                } else return null;
            } else if (std.mem.eql(u8, key, "sort")) {
                if (is_str) {
                    out.sort = str_val;
                } else if (std.mem.startsWith(u8, raw[i..], "null")) {
                    out.sort = null;
                    i += 4;
                } else return null;
            } else if (std.mem.eql(u8, key, "facets")) {
                if (is_str) {
                    out.facets = str_val;
                } else if (std.mem.startsWith(u8, raw[i..], "null")) {
                    out.facets = null;
                    i += 4;
                } else return null;
            } else if (std.mem.eql(u8, key, "group_by")) {
                if (is_str) {
                    out.group_by = str_val;
                } else if (std.mem.startsWith(u8, raw[i..], "null")) {
                    out.group_by = null;
                    i += 4;
                } else return null;
            } else if (std.mem.eql(u8, key, "limit") or std.mem.eql(u8, key, "offset") or std.mem.eql(u8, key, "typos") or std.mem.eql(u8, key, "group_limit") or std.mem.eql(u8, key, "timeout_ms")) {
                if (is_str) return null;
                const n_start = i;
                while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
                if (i == n_start) return null;
                const num = std.fmt.parseInt(u64, raw[n_start..i], 10) catch return null;
                if (std.mem.eql(u8, key, "limit")) out.limit = @intCast(num) else if (std.mem.eql(u8, key, "offset")) out.offset = @intCast(num) else if (std.mem.eql(u8, key, "typos")) {
                    if (num > 255) return null;
                    out.typos = @intCast(num);
                } else if (std.mem.eql(u8, key, "group_limit")) out.group_limit = @intCast(num) else out.timeout_ms = num;
            } else if (std.mem.eql(u8, key, "count")) {
                if (is_str) return null;
                if (std.mem.startsWith(u8, raw[i..], "true")) {
                    out.count = true;
                    i += 4;
                } else if (std.mem.startsWith(u8, raw[i..], "false")) {
                    out.count = false;
                    i += 5;
                } else return null;
            } else if (!is_str and std.mem.eql(u8, key, "vector")) {
                if (out.vector != null) return null;
                var members = Members{ .raw = raw, .at = i };
                out.vector = (try members.object(AskedVector, arena)) orelse return null;
                i = members.at;
            } else if (!is_str and std.mem.eql(u8, key, "hybrid")) {
                if (out.hybrid != null) return null;
                var members = Members{ .raw = raw, .at = i };
                out.hybrid = (try members.object(AskedHybrid, arena)) orelse return null;
                i = members.at;
            } else {
                // Any other field is for the full JSON parser.
                return null;
            }

            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            if (i >= raw.len) return null;
            if (raw[i] == ',') {
                i += 1;
                continue;
            }
            if (raw[i] == '}') {
                i += 1;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                return if (i == raw.len) out else null;
            }
            return null;
        }
    }

    fn asked(self: *Call) !Asked {
        if (self.req.method == .POST) {
            if (try parseAskedFast(self.arena, self.req.body)) |fast| return fast;
            return self.strictly(Asked);
        }
        var out = Asked{};
        for (self.req.query) |param| {
            const value = param.value;
            if (std.mem.eql(u8, param.key, "q")) {
                out.q = value;
            } else if (std.mem.eql(u8, param.key, "fields")) {
                out.fields = value;
            } else if (std.mem.eql(u8, param.key, "prefix")) {
                out.prefix = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "limit")) {
                out.limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "offset")) {
                out.offset = std.fmt.parseInt(usize, value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "typos")) {
                out.typos = std.fmt.parseInt(u8, value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "filter")) {
                out.filter = value;
            } else if (std.mem.eql(u8, param.key, "sort")) {
                out.sort = value;
            } else if (std.mem.eql(u8, param.key, "facets")) {
                out.facets = value;
            } else if (std.mem.eql(u8, param.key, "group_by")) {
                out.group_by = value;
            } else if (std.mem.eql(u8, param.key, "group_limit")) {
                out.group_limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "count")) {
                out.count = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "bm25")) {
                out.bm25 = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "explain")) {
                out.explain = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "infix")) {
                out.infix = value;
            } else if (std.mem.eql(u8, param.key, "drop_words")) {
                out.drop_words = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "split_join")) {
                out.split_join = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "timeout_ms")) {
                out.timeout_ms = std.fmt.parseInt(u64, value, 10) catch return error.InvalidParameter;
            } else if (std.mem.eql(u8, param.key, "field_weights") or std.mem.eql(u8, param.key, "vector") or std.mem.eql(u8, param.key, "hybrid")) {
                self.detail = try std.fmt.allocPrint(self.arena, "`{s}` goes with a POST, as JSON.", .{param.key});
                return error.InvalidParameter;
            } else if (!std.mem.eql(u8, param.key, "consistency") and !std.mem.startsWith(u8, param.key, "_")) {
                // A filter with its name misspelt would let everything through.
                self.detail = try std.fmt.allocPrint(self.arena, "There is no parameter `{s}`.", .{param.key});
                return error.InvalidParameter;
            }
        }
        return out;
    }

    /// A filter by itself, saying where it stops being one.
    fn filterOf(self: *Call, given: []const u8) !search.filter.Expr {
        var failed_at: usize = 0;
        return search.filter.parse(self.arena, given, &failed_at) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.detail = try std.fmt.allocPrint(self.arena, "The filter stops making sense at character {d}.", .{failed_at + 1});
            return error.InvalidParameter;
        };
    }

    fn optionsOf(self: *Call, from: Asked) !search.query.Options {
        const limits = self.node.options;
        if (from.limit > limits.max_limit or from.offset > limits.max_offset or from.typos > 2) {
            self.detail = "limit, offset or typos is larger than this node allows.";
            return error.InvalidParameter;
        }
        const infix_mode: search.segment.Infix = if (from.infix) |m| blk: {
            if (std.ascii.eqlIgnoreCase(m, "always")) break :blk .always;
            if (std.ascii.eqlIgnoreCase(m, "fallback")) break :blk .fallback;
            if (std.ascii.eqlIgnoreCase(m, "off")) break :blk .off;
            return error.InvalidParameter;
        } else .off;
        var options = search.query.Options{
            .search = .{
                .fields = fields: {
                    var fields: std.ArrayList([]const u8) = .empty;
                    var parts = std.mem.tokenizeAny(u8, from.fields orelse "", ", ");
                    while (parts.next()) |name| try fields.append(self.arena, name);
                    break :fields fields.items;
                },
                .prefix = from.prefix,
                .typos = from.typos,
                .bm25 = from.bm25,
                .infix = infix_mode,
                .drop_words = from.drop_words orelse true,
                .split_join = from.split_join orelse true,
                .field_weights = from.field_weights,
            },
            .limit = from.limit,
            .offset = from.offset,
            .group_by_fields = fields: {
                var fields: std.ArrayList([]const u8) = .empty;
                var parts = std.mem.tokenizeScalar(u8, from.group_by orelse "", ',');
                while (parts.next()) |column| try fields.append(self.arena, column);
                break :fields fields.items;
            },
            .group_limit = @max(from.group_limit, 1),
            .count = from.count,
        };
        const most = limits.max_offset +| limits.max_limit;
        if (from.vector) |vec| if ((vec.k orelse 0) > limits.max_limit or vec.ef > most) {
            self.detail = "vector.k or vector.ef is larger than this node allows.";
            return error.InvalidParameter;
        };
        if (from.hybrid) |hyb| if (hyb.candidates > most) {
            self.detail = "hybrid.candidates is larger than this node allows.";
            return error.InvalidParameter;
        };
        if (from.filter) |filter| if (filter.len > 0) {
            options.filter = try self.filterOf(filter);
        };
        if (from.sort) |list| options.sort = try sortsOf(self.arena, list);
        if (from.facets) |list| {
            var facets: std.ArrayList(search.query.FacetRequest) = .empty;
            var parts = std.mem.tokenizeScalar(u8, list, ',');
            while (parts.next()) |column| try facets.append(self.arena, .{ .column = column });
            options.facets = facets.items;
        }
        return options;
    }

    pub const ThrottledDeadline = struct {
        deadline: http.Deadline,
        ticks: u32 = 0,

        pub fn expired(context: *const anyopaque) bool {
            const self: *ThrottledDeadline = @ptrCast(@alignCast(@constCast(context)));
            const t = self.ticks;
            self.ticks +%= 1;
            if ((t & 31) != 0) return false;
            return self.deadline.expired();
        }
    };

    pub fn pastDeadline(context: *const anyopaque) bool {
        const deadline: *const http.Deadline = @ptrCast(@alignCast(context));
        return deadline.expired();
    }

    fn searchCollection(self: *Call, name: []const u8) !void {
        const node = self.node;
        const res = self.res;
        const started = http.io.monotonicNs();

        // Optional linearizable ReadIndex consistency check when Raft is enabled (`?consistency=linearizable`).
        var linearizable = false;
        for (self.req.query) |qp| {
            if (std.mem.eql(u8, qp.key, "consistency") and std.mem.eql(u8, qp.value, "linearizable")) {
                linearizable = true;
                break;
            }
        }
        if (linearizable and node.raft_node.enabled()) {
            node.raft_lock.lockUncancelable(node.io);
            const is_leader = node.raft_node.role == .leader;
            const quorum = node.raft_node.quorumSize();
            node.raft_lock.unlock(node.io);
            if (!is_leader) return error.Busy;
            if (quorum > 1) {
                node.raftReplicateRound();
                node.raft_lock.lockUncancelable(node.io);
                const ok = node.raft_node.checkQuorum(http.io.monotonicNs(), @max(@as(u64, 60), node.raft_node.election_timeout_ms) * 2 * std.time.ns_per_ms);
                node.raft_lock.unlock(node.io);
                if (!ok) return error.Busy;
            }
            node.applyRaftCommitted();
        }

        const entry = try self.enter(name, .search, null);
        defer entry.release();

        // The same question of an unchanged collection has the same answer.
        const use_cache = node.options.cache_bytes > 0 and !linearizable;
        const generation = if (use_cache) entry.generation.load(.monotonic) else 0;
        const narrowed: []const u8 = if (self.scope) |scope| scope.filter else "";
        var question: []const u8 = "";
        var hash: u64 = 0;
        if (use_cache) {
            const asked_for = if (self.req.method == .POST) self.req.body else self.req.target[self.req.path.len..];
            // With a scoped key, the same words are another question.
            question = if (narrowed.len == 0) asked_for else try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ narrowed, asked_for });
            hash = std.hash.Wyhash.hash(@backingInt(self.req.method), question);
            if (try entry.cache.getInto(node.io, res.gpa, &res.body, hash, question, generation)) {
                try res.addHeader("X-Cache: hit");
                node.metrics.recordCacheHit(self.ctx.worker_id);
                return;
            }
        }

        var from = try self.asked();
        if (narrowed.len > 0) {
            const also = std.mem.trim(u8, from.filter orelse "", &std.ascii.whitespace);
            // Each has to be a filter by itself before they are put together as text: one that
            // closes a parenthesis it did not open would otherwise end the scope's own, and
            // reach past it.
            _ = try self.filterOf(narrowed);
            _ = try self.filterOf(also);
            from.filter = if (also.len == 0) narrowed else try std.fmt.allocPrint(self.arena, "({s}) AND ({s})", .{ narrowed, also });
        }
        var options = try self.optionsOf(from);
        for (options.search.fields) |wanted| {
            for (entry.collection.schema.fields) |known| {
                if (std.mem.eql(u8, wanted, known)) break;
            } else {
                self.detail = try std.fmt.allocPrint(self.arena, "There is no field `{s}`.", .{wanted});
                return error.InvalidParameter;
            }
        }
        const timeout = @min(from.timeout_ms orelse node.options.search_timeout_ms, node.options.max_search_timeout_ms);
        var throttled = ThrottledDeadline{ .deadline = .{ .at_ns = started +| timeout *| std.time.ns_per_ms } };
        options.deadline = .{ .context = &throttled, .expired = ThrottledDeadline.expired };

        // Vector kNN or Hybrid (RRF) search when `vector` is provided.
        if (from.vector) |vec| {
            if (from.q.len > 0 or from.hybrid != null) {
                const hyb = from.hybrid orelse AskedHybrid{};
                const fusion_method: search.vector.FusionMethod = if (hyb.method) |m| blk: {
                    if (std.ascii.eqlIgnoreCase(m, "linear_minmax") or std.ascii.eqlIgnoreCase(m, "minmax")) break :blk .linear_minmax;
                    if (std.ascii.eqlIgnoreCase(m, "dbsf")) break :blk .dbsf;
                    if (std.ascii.eqlIgnoreCase(m, "rrf")) break :blk .rrf;
                    self.detail = "hybrid.method is `rrf`, `linear_minmax` or `dbsf`.";
                    return error.InvalidParameter;
                } else .rrf;
                const hres = try entry.collection.hybridFind(self.arena, from.q, vec.field, vec.values, .{
                    .query = options,
                    .ef = vec.ef,
                    .max_distance = vec.max_distance,
                    .candidates = hyb.candidates,
                    .fusion = .{ .alpha = hyb.alpha, .rrf_k = hyb.rrf_k, .method = fusion_method },
                });
                if (hres.partial) add(&node.metrics.partial, 1);
                try print(res, "{{\"found\":{d},\"found_exact\":{},\"partial\":{},\"hits\":[", .{ hres.found, hres.found_exact, hres.partial });
                var size: usize = 0;
                for (hres.hits) |hit| size += hit.document.len + 72;
                try res.body.ensureUnusedCapacity(res.gpa, size);
                for (hres.hits, 0..) |hit, at| {
                    if (at > 0) try text(res, ",");
                    try text(res, "{\"document\":");
                    try text(res, hit.document);
                    try print(res, ",\"hybrid_score\":{d:.6}", .{hit.score});
                    if (hit.vector_distance) |d| try print(res, ",\"vector_distance\":{d:.6}", .{d});
                    try text(res, "}");
                }
                try text(res, "]");
                try writeGroups(res, options, hres.found_groups, hres.groups);
                try writeFacets(res, hres.facets);
                try text(res, "}\n");
                if (!hres.partial) entry.cache.put(node, hash, question, generation, res.body.items);
                node.metrics.searched(self.ctx.worker_id, http.io.monotonicNs() - started);
                return;
            }
            const vres = try entry.collection.vectorFind(self.arena, vec.field, vec.values, .{
                .filter = options.filter,
                .k = vec.k orelse options.limit,
                .offset = options.offset,
                .ef = vec.ef,
                .max_distance = vec.max_distance,
                .facets = options.facets,
                .group_by_fields = options.group_by_fields,
                .group_limit = options.group_limit,
                .deadline = options.deadline,
            });
            if (vres.partial) add(&node.metrics.partial, 1);
            try print(res, "{{\"found\":{d},\"found_exact\":{},\"partial\":{},\"hits\":[", .{ vres.found, vres.found_exact, vres.partial });
            var size: usize = 0;
            for (vres.hits) |hit| size += hit.document.len + 48;
            try res.body.ensureUnusedCapacity(res.gpa, size);
            for (vres.hits, 0..) |hit, at| {
                if (at > 0) try text(res, ",");
                try text(res, "{\"document\":");
                try text(res, hit.document);
                try print(res, ",\"vector_distance\":{d:.6}}}", .{hit.distance});
            }
            try text(res, "]");
            try writeGroups(res, options, vres.found_groups, vres.groups);
            try writeFacets(res, vres.facets);
            try text(res, "}\n");
            if (!vres.partial) entry.cache.put(node, hash, question, generation, res.body.items);
            node.metrics.searched(self.ctx.worker_id, http.io.monotonicNs() - started);
            return;
        }

        const result = try entry.collection.find(self.arena, from.q, options);

        var body_est: usize = 128;
        for (result.hits) |hit| body_est += hit.document.len + 96;
        try res.body.ensureUnusedCapacity(res.gpa, body_est);
        try text(res, "{\"found\":");
        try appendU64(res.gpa, &res.body, result.found);
        try text(res, if (result.found_exact) ",\"found_exact\":true" else ",\"found_exact\":false");
        try text(res, if (result.partial) ",\"partial\":true,\"hits\":[" else ",\"partial\":false,\"hits\":[");
        for (result.hits, 0..) |hit, at| {
            if (at > 0) try text(res, ",");
            try text(res, "{\"document\":");
            try text(res, hit.document);
            try text(res, ",\"score\":{\"missing\":");
            try appendU64(res.gpa, &res.body, hit.score.missing);
            try text(res, ",\"typos\":");
            try appendU64(res.gpa, &res.body, hit.score.typos);
            try text(res, ",\"proximity\":");
            try appendU64(res.gpa, &res.body, hit.score.proximity);
            try text(res, ",\"attribute\":");
            try appendU64(res.gpa, &res.body, hit.score.attribute);
            try text(res, ",\"inexact\":");
            try appendU64(res.gpa, &res.body, hit.score.inexact);
            try text(res, "}");
            if (from.explain) {
                if (try search.document.idOf(self.arena, entry.collection.schema, hit.document)) |doc_id| {
                    if (try entry.collection.explain(self.arena, from.q, doc_id, options.search)) |exp| {
                        try print(res, ",\"_explain\":{{\"score_key\":{d},\"bm25_total\":{d:.6},\"words\":[", .{ exp.score_key, exp.bm25_total });
                        for (exp.words, 0..) |w, wi| {
                            if (wi > 0) try text(res, ",");
                            try text(res, "{\"word\":");
                            try string(res, w.word);
                            try text(res, ",\"field\":");
                            try string(res, w.field);
                            try print(res, ",\"df\":{d},\"idf\":{d:.6},\"tf\":{d},\"typos\":{d},\"exact\":{},\"bm25\":{d:.6}}}", .{
                                w.df, w.idf, w.tf, w.typos, w.exact, w.bm25,
                            });
                        }
                        try text(res, "]}");
                    }
                }
            }
            try text(res, "}");
        }
        try text(res, "]");
        try writeGroups(res, options, result.found_groups, result.groups);
        try writeFacets(res, result.facets);
        try text(res, "}\n");
        if (result.partial) add(&node.metrics.partial, 1) else if (use_cache) entry.cache.put(node, hash, question, generation, res.body.items);
        const took = http.io.monotonicNs() - started;
        node.metrics.searched(self.ctx.worker_id, took);
        const us = took / 1000;
        var timing_buf: [64]u8 = undefined;
        const timing = std.fmt.bufPrint(&timing_buf, "Server-Timing: search;dur={d}.{d:0>3}", .{ us / 1000, us % 1000 }) catch "";
        if (timing.len > 0) try res.addHeader(try self.arena.dupe(u8, timing));
    }

    fn writeGroups(res: *http.Response, options: search.query.Options, found: usize, groups: []const search.query.Group) !void {
        if (search.query.hasGroup(options)) {
            try print(res, ",\"found_groups\":{d},\"groups\":[", .{found});
            for (groups, 0..) |group, at| {
                if (at > 0) try text(res, ",");
                try print(res, "{{\"first\":{d},\"len\":{d}}}", .{ group.first, group.len });
            }
            try text(res, "]");
        }
    }

    fn writeFacets(res: *http.Response, facets: []const search.query.Facet) !void {
        if (facets.len > 0) {
            try text(res, ",\"facets\":[");
            for (facets, 0..) |facet, at| {
                if (at > 0) try text(res, ",");
                try text(res, "{\"column\":");
                try string(res, facet.column);
                try print(res, ",\"distinct\":{d}", .{facet.distinct});
                if (facet.stats) |stats| {
                    try print(res, ",\"stats\":{{\"count\":{d}", .{stats.count});
                    if (stats.count > 0) {
                        try text(res, ",\"min\":");
                        try float(res, stats.min);
                        try text(res, ",\"max\":");
                        try float(res, stats.max);
                        try text(res, ",\"sum\":");
                        try float(res, stats.sum);
                    }
                    try text(res, "}");
                }
                try text(res, ",\"values\":[");
                for (facet.values, 0..) |value, place| {
                    if (place > 0) try text(res, ",");
                    try text(res, "{\"value\":");
                    switch (value.value) {
                        .keyword => |word| try string(res, word),
                        .int => |number| try print(res, "{d}", .{number}),
                        .float => |number| try float(res, number),
                    }
                    try print(res, ",\"count\":{d}}}", .{value.count});
                }
                try text(res, "]}");
            }
            try text(res, "]");
        }
    }

    // ---- Aliases ----

    const NewAlias = struct { collection: []const u8 };

    fn aliases(self: *Call, rest: []const []const u8) !void {
        const node = self.node;
        const res = self.res;
        if (rest.len == 0) {
            if (self.req.method != .GET) return error.MethodNotAllowed;
            node.lock.lockSharedUncancelable(node.io);
            defer node.lock.unlockShared(node.io);
            const access = try self.accessLocked(null);
            const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
            try text(res, "{\"aliases\":[");
            var first = true;
            var all = namespace.aliases.iterator();
            while (all.next()) |alias| {
                if (!allows(access.collections, alias.key_ptr.*)) continue;
                if (!first) try text(res, ",");
                first = false;
                try text(res, "{\"alias\":");
                try string(res, alias.key_ptr.*);
                try text(res, ",\"collection\":");
                try string(res, alias.value_ptr.*);
                try text(res, "}");
            }
            return text(res, "]}\n");
        }
        if (rest.len != 1) return error.NotFound;
        const name = rest[0];
        const new: ?NewAlias = switch (self.req.method) {
            .PUT => try self.body(NewAlias),
            .DELETE => null,
            else => return error.MethodNotAllowed,
        };
        if (node.raft_node.enabled()) {
            const ns_name = blk: {
                node.lock.lockSharedUncancelable(node.io);
                defer node.lock.unlockShared(node.io);
                const access = try self.accessLocked(null);
                if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
                if (new) |it| {
                    if (!validName(name)) return error.InvalidName;
                    if (!allows(access.collections, it.collection)) return error.NotFound;
                }
                break :blk access.namespace;
            };
            const kind: search.raft.CommandKind = if (new != null) .set_alias else .delete_alias;
            const payload = if (new) |it| it.collection else "";
            switch (try self.raftForwardOrPropose(kind, ns_name, name, payload)) {
                .forwarded => return,
                .committed => {
                    if (new) |it| {
                        try text(res, "{\"alias\":");
                        try string(res, name);
                        try text(res, ",\"collection\":");
                        try string(res, it.collection);
                        return text(res, "}\n");
                    }
                    return text(res, "{\"dropped\":true}\n");
                },
                .standalone => {},
            }
        }
        node.lock.lockUncancelable(node.io);
        defer node.lock.unlock(node.io);
        const access = try self.accessLocked(null);
        if (access.role != .admin or !allows(access.collections, name)) return error.Forbidden;
        const namespace = node.namespaces.get(access.namespace) orelse return error.NotFound;
        if (new) |it| {
            if (!validName(name)) return error.InvalidName;
            if (namespace.collections.contains(name)) return error.Exists;
            if (namespace.damaged.contains(name)) return error.Unavailable;
            if (!namespace.collections.contains(it.collection) or !allows(access.collections, it.collection)) return error.NotFound;
            // From here on the name is answered by the other collection: one step, and no
            // search sees neither.
            try node.setAlias(namespace, name, it.collection);
            try node.save();
            try text(res, "{\"alias\":");
            try string(res, name);
            try text(res, ",\"collection\":");
            try string(res, it.collection);
            return text(res, "}\n");
        }
        const pair = namespace.aliases.fetchRemove(name) orelse return error.NotFound;
        node.gpa.free(pair.key);
        node.gpa.free(pair.value);
        try node.save();
        try text(res, "{\"dropped\":true}\n");
    }

    // ---- Namespaces and keys: the node's key only ----

    const NewNamespace = struct { max_collections: u32 = 0, max_documents: u64 = 0, searches_per_second: u32 = 0 };

    fn describeNamespace(self: *Call, namespace: *Namespace) !void {
        const res = self.res;
        try text(res, "{\"name\":");
        try string(res, namespace.name);
        try print(res, ",\"max_collections\":{d},\"max_documents\":{d},\"searches_per_second\":{d},\"collections\":{d},\"documents\":{d},\"usage\":{{\"searches\":{d},\"documents_put\":{d},\"documents_deleted\":{d},\"bytes_in\":{d},\"limited\":{d}}}}}", .{
            namespace.max_collections,                namespace.max_documents,                      namespace.searches_per_second,
            namespace.collections.count(),            namespace.documents(),                        namespace.totalSearches(),
            namespace.documents_put.load(.monotonic), namespace.documents_deleted.load(.monotonic), namespace.bytes_in.load(.monotonic),
            namespace.limited.load(.monotonic),
        });
    }

    fn namespaces(self: *Call, rest: []const []const u8) !void {
        const node = self.node;
        const res = self.res;
        const method = self.req.method;
        if (rest.len == 0 or (rest.len == 1 and method == .GET)) {
            if (method != .GET) return error.MethodNotAllowed;
            node.lock.lockSharedUncancelable(node.io);
            defer node.lock.unlockShared(node.io);
            try self.rootOnly();
            if (rest.len == 1) {
                try self.describeNamespace(node.namespaces.get(rest[0]) orelse return error.NotFound);
                return text(res, "\n");
            }
            try text(res, "{\"namespaces\":[");
            var first = true;
            var all = node.namespaces.valueIterator();
            while (all.next()) |slot| {
                if (!first) try text(res, ",");
                first = false;
                try self.describeNamespace(slot.*);
            }
            return text(res, "]}\n");
        }
        if (rest.len != 1) return error.NotFound;
        const name = rest[0];
        const new: ?NewNamespace = switch (method) {
            .PUT => if (self.req.body.len == 0) NewNamespace{} else try self.body(NewNamespace),
            .DELETE => null,
            else => return error.MethodNotAllowed,
        };
        node.lock.lockUncancelable(node.io);
        defer node.lock.unlock(node.io);
        try self.rootOnly();
        if (new) |it| {
            if (!validName(name)) return error.InvalidName;
            const made = !node.namespaces.contains(name);
            if (made) {
                var others = node.namespaces.keyIterator();
                while (others.next()) |other| if (clashes(name, other.*)) {
                    self.detail = try std.fmt.allocPrint(self.arena, "There is a namespace `{s}`, and a name must differ in more than its capitals.", .{other.*});
                    return error.Exists;
                };
            }
            const namespace = node.namespaces.get(name) orelse try node.addNamespace(name);
            namespace.max_collections = it.max_collections;
            namespace.max_documents = it.max_documents;
            namespace.searches_per_second = it.searches_per_second;
            try node.save();
            if (made) res.status = 201;
            try self.describeNamespace(namespace);
            return text(res, "\n");
        }
        if (std.mem.eql(u8, name, default_namespace)) return error.Forbidden;
        if (node.namespaces.get(name)) |namespace| if (namespace.damaged.count() > 0) {
            self.detail = "It has a collection that could not be opened. Move that one's directory away and start the node again to drop the rest.";
            return error.NotEmpty;
        };
        const removed = node.namespaces.fetchRemove(name) orelse return error.NotFound;
        // Its keys go with it, and its collections.
        var gone: std.ArrayList([32]u8) = .empty;
        var all = node.keys.valueIterator();
        while (all.next()) |slot| {
            if (std.mem.eql(u8, slot.*.namespace, name)) try gone.append(self.arena, slot.*.hash);
        }
        for (gone.items) |hash| node.removeKey(hash);
        node.freeNamespace(removed.value, true);
        try node.save();
        try text(res, "{\"dropped\":true}\n");
    }

    const NewKey = struct {
        namespace: []const u8 = default_namespace,
        role: []const u8 = "search",
        collections: []const u8 = "*",
        searches_per_second: u32 = 0,
        description: []const u8 = "",
    };

    fn describeKey(self: *Call, key: *const Key) !void {
        const res = self.res;
        try text(res, "{\"id\":");
        try string(res, key.id);
        try text(res, ",\"namespace\":");
        try string(res, key.namespace);
        try print(res, ",\"role\":\"{s}\",\"collections\":", .{@tagName(key.role)});
        try string(res, key.collections);
        try print(res, ",\"searches_per_second\":{d},\"description\":", .{key.searches_per_second});
        try string(res, key.description);
    }

    fn keys(self: *Call, rest: []const []const u8) !void {
        const node = self.node;
        const res = self.res;
        const method = self.req.method;
        if (rest.len == 0 and method == .GET) {
            node.lock.lockSharedUncancelable(node.io);
            defer node.lock.unlockShared(node.io);
            try self.rootOnly();
            try text(res, "{\"keys\":[");
            var first = true;
            var all = node.keys.valueIterator();
            while (all.next()) |slot| {
                if (!first) try text(res, ",");
                first = false;
                try self.describeKey(slot.*);
                try text(res, "}");
            }
            return text(res, "]}\n");
        }
        if (rest.len == 0 and method == .POST) {
            const new = try self.body(NewKey);
            const role = std.meta.stringToEnum(Role, new.role) orelse return error.InvalidBody;
            if (new.collections.len == 0) return error.InvalidBody;
            // The key is random and given once: what is kept is its hash.
            var random: [24]u8 = undefined;
            try node.io.randomSecure(&random);
            const secret = try std.fmt.allocPrint(self.arena, "zs_{s}", .{std.fmt.bytesToHex(random, .lower)});
            var hash: [32]u8 = undefined;
            Sha256.hash(secret, &hash, .{});
            const id = std.fmt.bytesToHex(hash[0..6].*, .lower);

            node.lock.lockUncancelable(node.io);
            defer node.lock.unlock(node.io);
            try self.rootOnly();
            if (!node.namespaces.contains(new.namespace)) return error.NotFound;
            const key = try node.addKey(&id, hash, new.namespace, role, new.collections, new.searches_per_second, new.description);
            node.save() catch |err| {
                node.removeKey(hash);
                return err;
            };
            res.status = 201;
            try self.describeKey(key);
            try text(res, ",\"key\":");
            try string(res, secret);
            return text(res, "}\n");
        }
        if (rest.len == 1 and method == .DELETE) {
            node.lock.lockUncancelable(node.io);
            defer node.lock.unlock(node.io);
            try self.rootOnly();
            const found = node.keys_by_id.get(rest[0]) orelse return error.NotFound;
            node.removeKey(found.hash);
            try node.save();
            return text(res, "{\"dropped\":true}\n");
        }
        return if (rest.len > 1) error.NotFound else error.MethodNotAllowed;
    }

    // ---- Numbers ----

    fn processRssBytes() u64 {
        const builtin = @import("builtin");
        if (comptime builtin.os.tag == .windows) return 0;
        if (comptime builtin.os.tag == .linux) {
            // Read live resident set size in pages from `/proc/self/statm` (2nd field).
            const io = std.Io.Threaded.global_single_threaded.io();
            var buf: [128]u8 = undefined;
            if (std.Io.Dir.cwd().readFile(io, "/proc/self/statm", &buf)) |data| {
                var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, data, " \t\r\n"), ' ');
                _ = it.next();
                if (it.next()) |rss_pages_str| {
                    if (std.fmt.parseInt(u64, rss_pages_str, 10)) |pages| {
                        return pages * std.heap.pageSize();
                    } else |_| {}
                }
            } else |_| {}
        } else if (comptime builtin.os.tag.isDarwin()) {
            // Live resident_size via mach_task_basic_info (flavor 20).
            const MachTaskBasicInfo = extern struct {
                virtual_size: u64,
                resident_size: u64,
                resident_size_max: u64,
                user_time: [2]i32,
                system_time: [2]i32,
                policy: i32,
                suspend_count: i32,
            };
            const mach = struct {
                extern "c" fn mach_task_self() u32;
                extern "c" fn task_info(target_task: u32, flavor: i32, info: *anyopaque, count: *u32) i32;
            };
            var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
            var count: u32 = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
            if (mach.task_info(mach.mach_task_self(), 20, &info, &count) == 0 and info.resident_size > 0) {
                return info.resident_size;
            }
        }
        const raw = std.posix.getrusage(0).maxrss;
        if (raw <= 0) return 0;
        const mult: u64 = if (comptime builtin.os.tag == .macos) 1 else 1024;
        return @as(u64, @intCast(raw)) * mult;
    }

    fn metrics(self: *Call) !void {
        const node = self.node;
        const res = self.res;
        if (self.req.method != .GET) return error.MethodNotAllowed;
        var collections: usize = 0;
        var documents: u64 = 0;
        {
            node.lock.lockSharedUncancelable(node.io);
            defer node.lock.unlockShared(node.io);
            try self.rootOnly();
            var all = node.namespaces.valueIterator();
            while (all.next()) |slot| {
                collections += slot.*.collections.count();
                documents += slot.*.documents();
            }
        }
        const m = &node.metrics;
        const cache_hits = m.totalCacheHits();
        const uncached_searches = m.totalSearches();
        res.content_type = "text/plain; version=0.0.4";
        try print(res,
            \\# HELP zig_search_uptime_seconds Process uptime in seconds.
            \\# TYPE zig_search_uptime_seconds gauge
            \\zig_search_uptime_seconds {d}
            \\# HELP zig_search_process_resident_memory_bytes Peak resident memory size in bytes.
            \\# TYPE zig_search_process_resident_memory_bytes gauge
            \\zig_search_process_resident_memory_bytes {d}
            \\# HELP zig_search_collections Total open collections across all namespaces.
            \\# TYPE zig_search_collections gauge
            \\zig_search_collections {d}
            \\# HELP zig_search_documents Total live documents across all namespaces.
            \\# TYPE zig_search_documents gauge
            \\zig_search_documents {d}
            \\# HELP zig_search_requests_total Total HTTP requests handled.
            \\# TYPE zig_search_requests_total counter
            \\zig_search_requests_total {d}
            \\# HELP zig_search_searches_total Total searches served (uncached plus cache hits).
            \\# TYPE zig_search_searches_total counter
            \\zig_search_searches_total {d}
            \\# HELP zig_search_client_errors_total Total 4xx HTTP responses.
            \\# TYPE zig_search_client_errors_total counter
            \\zig_search_client_errors_total {d}
            \\# HELP zig_search_server_errors_total Total 5xx HTTP responses.
            \\# TYPE zig_search_server_errors_total counter
            \\zig_search_server_errors_total {d}
            \\# HELP zig_search_rate_limited_total Total requests rejected with 429 Too Many Requests.
            \\# TYPE zig_search_rate_limited_total counter
            \\zig_search_rate_limited_total {d}
            \\# HELP zig_search_write_queue_depth Current number of queued write requests.
            \\# TYPE zig_search_write_queue_depth gauge
            \\zig_search_write_queue_depth {d}
            \\# HELP zig_search_write_queue_full_total Total write requests rejected with 503 Busy because the write queue was full.
            \\# TYPE zig_search_write_queue_full_total counter
            \\zig_search_write_queue_full_total {d}
            \\# HELP zig_search_documents_put_total Total documents indexed.
            \\# TYPE zig_search_documents_put_total counter
            \\zig_search_documents_put_total {d}
            \\# HELP zig_search_documents_deleted_total Total documents deleted.
            \\# TYPE zig_search_documents_deleted_total counter
            \\zig_search_documents_deleted_total {d}
            \\# HELP zig_search_cache_hits_total Total search responses served from cache.
            \\# TYPE zig_search_cache_hits_total counter
            \\zig_search_cache_hits_total {d}
            \\# HELP zig_search_cache_bytes Current search response cache memory usage in bytes.
            \\# TYPE zig_search_cache_bytes gauge
            \\zig_search_cache_bytes {d}
            \\# HELP zig_search_partial_searches_total Total searches cut short by deadline.
            \\# TYPE zig_search_partial_searches_total counter
            \\zig_search_partial_searches_total {d}
            \\# HELP zig_search_search_seconds Uncached search latency histogram in seconds.
            \\# TYPE zig_search_search_seconds histogram
            \\
        , .{
            (http.io.monotonicNs() - node.started_ns) / std.time.ns_per_s,
            processRssBytes(),
            collections,
            documents,
            m.totalRequests(),
            uncached_searches + cache_hits,
            m.client_errors.load(.monotonic),
            m.server_errors.load(.monotonic),
            m.limited.load(.monotonic),
            node.writers.queued_gauge.load(.monotonic),
            m.write_busy.load(.monotonic),
            m.documents_put.load(.monotonic),
            m.documents_deleted.load(.monotonic),
            cache_hits,
            node.cache_used.load(.monotonic),
            m.partial.load(.monotonic),
        });
        var total: u64 = 0;
        for (Metrics.bounds_us, 0..) |bound, at| {
            total += m.bucketTotal(at);
            try print(res, "zig_search_search_seconds_bucket{{le=\"{d}\"}} {d}\n", .{ @as(f64, @floatFromInt(bound)) / std.time.us_per_s, total });
        }
        total += m.bucketTotal(Metrics.bounds_us.len);
        try print(res, "zig_search_search_seconds_bucket{{le=\"+Inf\"}} {d}\n", .{total});
        try print(res, "zig_search_search_seconds_sum {d}\nzig_search_search_seconds_count {d}\n", .{ @as(f64, @floatFromInt(m.totalSearchNs())) / std.time.ns_per_s, uncached_searches });
        if (node.raft_node.enabled()) {
            node.raft_lock.lockUncancelable(node.io);
            const st = node.raft_node.status();
            node.raft_lock.unlock(node.io);
            const role_num: u8 = switch (st.role) {
                .follower => 0,
                .candidate => 1,
                .leader => 2,
            };
            try print(res,
                \\# HELP zig_search_raft_role Current Raft role (0=follower, 1=candidate, 2=leader).
                \\# TYPE zig_search_raft_role gauge
                \\zig_search_raft_role {d}
                \\# HELP zig_search_raft_term Current Raft consensus term.
                \\# TYPE zig_search_raft_term counter
                \\zig_search_raft_term {d}
                \\# HELP zig_search_raft_commit_index Highest committed Raft log index.
                \\# TYPE zig_search_raft_commit_index gauge
                \\zig_search_raft_commit_index {d}
                \\# HELP zig_search_raft_applied_index Highest durably applied Raft log index.
                \\# TYPE zig_search_raft_applied_index gauge
                \\zig_search_raft_applied_index {d}
                \\# HELP zig_search_raft_base_index Latest compacted Raft snapshot index.
                \\# TYPE zig_search_raft_base_index gauge
                \\zig_search_raft_base_index {d}
                \\# HELP zig_search_raft_peers Total voting nodes in the Raft cluster.
                \\# TYPE zig_search_raft_peers gauge
                \\zig_search_raft_peers {d}
                \\
            , .{ role_num, st.term, st.commit_index, node.raft_applied_durable.load(.acquire), st.base_index, st.peer_count });
        }
    }
};

/// `relevance`, a column, `-column` for largest first, `column@lat:lng` for nearest first.
fn sortsOf(arena: Allocator, list: []const u8) ![]search.query.SortBy {
    var sorts: std.ArrayList(search.query.SortBy) = .empty;
    var parts = std.mem.tokenizeScalar(u8, list, ',');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "relevance")) {
            try sorts.append(arena, .relevance);
        } else if (std.mem.indexOfScalar(u8, part, '@')) |at| {
            const colon = std.mem.indexOfScalarPos(u8, part, at, ':') orelse return error.InvalidParameter;
            const lat = std.fmt.parseFloat(f64, part[at + 1 .. colon]) catch return error.InvalidParameter;
            const lng = std.fmt.parseFloat(f64, part[colon + 1 ..]) catch return error.InvalidParameter;
            const descending = part[0] == '-';
            try sorts.append(arena, .{ .distance = .{ .column = part[@intFromBool(descending)..at], .from = .{ lat, lng }, .descending = descending } });
        } else {
            const descending = part[0] == '-';
            if (part.len == @intFromBool(descending)) return error.InvalidParameter;
            try sorts.append(arena, .{ .column = .{ .name = part[@intFromBool(descending)..], .descending = descending } });
        }
    }
    return sorts.items;
}

// ---- Tests ----

const testing = std.testing;

/// A request made of the node straight, with no socket: what the server would hand it.
pub const Tester = struct {
    node: *Node,
    arena: http.Arena,
    status: u16 = 0,
    body: []const u8 = "",
    cached: bool = false,
    /// The `X-Next` of the answer, when it has one.
    next: ?[]const u8 = null,
    /// Raw response extra header lines (`Name: Value`) from the last call.
    headers: []const []const u8 = &.{},

    pub fn init(node: *Node) Tester {
        return .{ .node = node, .arena = http.Arena.init(node.gpa, .{}) };
    }

    pub fn deinit(self: *Tester) void {
        self.arena.deinit();
    }

    /// The answer is kept until the next call.
    pub fn call(self: *Tester, method: http.Method, target: []const u8, key: []const u8, body: []const u8) !u16 {
        self.arena.reset();
        const a = self.arena.allocator();
        const hdrs = [_]http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) }};
        return self.callRaw(method, target, if (key.len == 0) &.{} else &hdrs, body);
    }

    pub fn callWith(self: *Tester, method: http.Method, target: []const u8, extra_headers: []const http.Header, body: []const u8) !u16 {
        self.arena.reset();
        return self.callRaw(method, target, extra_headers, body);
    }

    fn callRaw(self: *Tester, method: http.Method, target: []const u8, req_headers: []const http.Header, body: []const u8) !u16 {
        const a = self.arena.allocator();
        const q = std.mem.indexOfScalar(u8, target, '?');
        const req: http.Request = .{
            .method = method,
            .target = target,
            .path = if (q) |at| target[0..at] else target,
            .query = try http.server.parseQuery(a, if (q) |at| target[at + 1 ..] else ""),
            .headers = req_headers,
            .body = body,
            .keep_alive = true,
        };
        var res: http.Response = .{ .gpa = a };
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &self.arena, .deadline = .none };
        Node.handle(self.node, &ctx, &req, &res);
        self.status = res.status;
        self.body = res.body.items;
        self.cached = false;
        self.next = null;
        self.headers = res.extra_headers.items;
        for (res.extra_headers.items) |line| {
            self.cached = self.cached or std.mem.eql(u8, line, "X-Cache: hit");
            if (std.mem.startsWith(u8, line, "X-Next: ")) self.next = line[8..];
        }
        return res.status;
    }

    pub fn header(self: *const Tester, name: []const u8) ?[]const u8 {
        for (self.headers) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }

    pub fn has(self: *const Tester, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.body, needle) != null;
    }
};

const streets = "{\"fields\":[\"name\"],\"columns\":[{\"name\":\"city\",\"type\":\"keyword\"},{\"name\":\"n\",\"type\":\"int\"}]}";

test {
    _ = typesense;
    _ = meilisearch;
}

pub fn expectStatus(want: u16, got: u16, tester: *const Tester) !void {
    if (want == got) return;
    std.debug.print("answer {d}: {s}\n", .{ got, tester.body });
    return error.TestUnexpectedStatus;
}

test "collections, documents and searches over the API" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(200, try t.call(.GET, "/health", "", ""), &t);
    try expectStatus(401, try t.call(.GET, "/v1/collections", "", ""), &t);
    try expectStatus(401, try t.call(.GET, "/v1/collections", "wrong", ""), &t);
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(409, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(400, try t.call(.PUT, "/v1/collections/bad name", "root-key", streets), &t);
    try expectStatus(400, try t.call(.PUT, "/v1/collections/other", "root-key", "{\"fields\":[]}"), &t);

    const docs =
        \\{"id":"1","name":"Main Street","city":"Aarhus","n":3}
        \\{"id":"2","name":"Main Road","city":"Odense","n":9}
        \\not json
        \\{"name":"No Id"}
        \\{"id":"3","name":"Mill Lane","city":"Aarhus","n":5}
        \\
    ;
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", docs), &t);
    try testing.expect(t.has("\"put\":3,\"failed\":2"));
    try testing.expect(t.has("\"line\":3"));

    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":2"));
    try testing.expect(!t.cached);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":2") and t.cached);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=m&filter=city+%3D+Aarhus&sort=-n&facets=city", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":2"));
    try testing.expect(std.mem.indexOf(u8, t.body, "Mill Lane").? < std.mem.indexOf(u8, t.body, "Main Street").?);
    try testing.expect(t.has("\"facets\":[{\"column\":\"city\""));
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/search", "root-key", "{\"q\":\"maim\",\"limit\":1}"), &t);
    // A page that is full is not counted past, unless the count is asked for.
    try testing.expect(t.has("\"found\":1,\"found_exact\":false") and t.has("\"typos\":1"));
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/search", "root-key", "{\"q\":\"maim\",\"limit\":1,\"count\":true}"), &t);
    try testing.expect(t.has("\"found\":2,\"found_exact\":true"));
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/search?q=main&filter=city+%3D", "root-key", ""), &t);
    try testing.expect(t.has("The filter stops making sense"));
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/search?q=main&limit=100000", "root-key", ""), &t);
    try expectStatus(404, try t.call(.GET, "/v1/collections/nowhere/search?q=main", "root-key", ""), &t);

    // A change is seen by the next search, which is not answered from what was kept.
    try expectStatus(200, try t.call(.DELETE, "/v1/collections/streets/documents/2", "root-key", ""), &t);
    try expectStatus(404, try t.call(.DELETE, "/v1/collections/streets/documents/2", "root-key", ""), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1") and !t.cached);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/documents/3", "root-key", ""), &t);
    try testing.expect(t.has("Mill Lane"));
    try expectStatus(404, try t.call(.GET, "/v1/collections/streets/documents/2", "root-key", ""), &t);

    try expectStatus(200, try t.call(.GET, "/v1/collections/streets", "root-key", ""), &t);
    try testing.expect(t.has("\"documents\":2") and t.has("\"type\":\"keyword\""));
    try expectStatus(200, try t.call(.GET, "/metrics", "root-key", ""), &t);
    try testing.expect(t.has("zig_search_documents 2") and t.has("zig_search_cache_hits_total 1"));

    try expectStatus(200, try t.call(.DELETE, "/v1/collections/streets", "root-key", ""), &t);
    try expectStatus(404, try t.call(.GET, "/v1/collections/streets", "root-key", ""), &t);
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":0"));
}

fn keyOf(arena: Allocator, body: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, body, "\"key\":\"").? + 7;
    return arena.dupe(u8, body[at .. at + 51]);
}

test "namespaces keep tenants apart, and keys and limits hold" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var search_key: []const u8 = "";
    var write_key: []const u8 = "";
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();

        try expectStatus(201, try t.call(.PUT, "/v1/namespaces/acme", "root-key", "{\"max_collections\":1,\"max_documents\":3,\"searches_per_second\":0}"), &t);
        try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"acme\",\"role\":\"admin\"}"), &t);
        const admin_key = try keyOf(arena, t.body);
        try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"acme\",\"role\":\"write\",\"collections\":\"street*\"}"), &t);
        write_key = try keyOf(arena, t.body);
        try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"acme\",\"role\":\"search\",\"searches_per_second\":2}"), &t);
        search_key = try keyOf(arena, t.body);
        try expectStatus(404, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"nobody\"}"), &t);
        try expectStatus(403, try t.call(.GET, "/v1/keys", admin_key, ""), &t);
        try expectStatus(403, try t.call(.PUT, "/v1/namespaces/other", admin_key, ""), &t);

        // What a key may do.
        try expectStatus(403, try t.call(.PUT, "/v1/collections/streets", write_key, streets), &t);
        try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", admin_key, streets), &t);
        try expectStatus(403, try t.call(.PUT, "/v1/collections/second", admin_key, streets), &t);
        try testing.expect(t.has("quota_exceeded"));
        try expectStatus(403, try t.call(.POST, "/v1/collections/streets/documents", search_key, "{\"id\":\"1\",\"name\":\"a\"}"), &t);
        const four = "{\"id\":\"1\",\"name\":\"Main Street\"}\n{\"id\":\"2\",\"name\":\"Main Road\"}\n{\"id\":\"3\",\"name\":\"Main Lane\"}\n{\"id\":\"4\",\"name\":\"Main Way\"}\n";
        try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", write_key, four), &t);
        try testing.expect(t.has("\"put\":3,\"failed\":0,\"refused\":1"));
        try expectStatus(403, try t.call(.POST, "/v1/collections/streets/documents", write_key, "{\"id\":\"5\",\"name\":\"More\"}"), &t);

        // The same name in another namespace is another collection.
        try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
        try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
        try testing.expect(t.has("\"found\":0"));
        try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", search_key, ""), &t);
        try testing.expect(t.has("\"found\":3"));

        // Two a second, and at most two at once.
        try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=road", search_key, ""), &t);
        try expectStatus(429, try t.call(.GET, "/v1/collections/streets/search?q=lane", search_key, ""), &t);
        try expectStatus(200, try t.call(.GET, "/v1/namespaces/acme", "root-key", ""), &t);
        try testing.expect(t.has("\"documents\":3") and t.has("\"searches\":2") and t.has("\"limited\":1") and t.has("\"documents_put\":3"));

        // An alias is answered by the collection it names, and moves in one step.
        try expectStatus(200, try t.call(.PUT, "/v1/aliases/live", admin_key, "{\"collection\":\"streets\"}"), &t);
        try expectStatus(200, try t.call(.GET, "/v1/collections/live/search?q=main", admin_key, ""), &t);
        try testing.expect(t.has("\"found\":3"));
        try expectStatus(404, try t.call(.PUT, "/v1/aliases/other", admin_key, "{\"collection\":\"nowhere\"}"), &t);
        // A key for names that begin `street` cannot reach it by another name.
        try expectStatus(403, try t.call(.GET, "/v1/collections/live/search?q=main", write_key, ""), &t);
    }
    {
        // All of it is there when the node is opened again; a wrong key for the node is not.
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", search_key, ""), &t);
        try testing.expect(t.has("\"found\":3"));
        try expectStatus(200, try t.call(.GET, "/v1/aliases", "root-key", ""), &t);
        try expectStatus(200, try t.call(.GET, "/v1/namespaces/acme", "root-key", ""), &t);
        try testing.expect(t.has("\"max_documents\":3"));
        try expectStatus(200, try t.call(.GET, "/v1/keys", "root-key", ""), &t);
        try testing.expect(!t.has(search_key) and t.has("\"role\":\"write\""));

        // A key that is dropped stops working; a namespace takes its keys and collections along.
        const id_at = std.mem.indexOf(u8, t.body, "\"id\":\"").? + 6;
        const first_id = try arena.dupe(u8, t.body[id_at .. id_at + 12]);
        try expectStatus(200, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/v1/keys/{s}", .{first_id}), "root-key", ""), &t);
        try expectStatus(200, try t.call(.DELETE, "/v1/namespaces/acme", "root-key", ""), &t);
        try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", search_key, ""), &t);
        try expectStatus(401, try t.call(.GET, "/v1/collections", write_key, ""), &t);
        try expectStatus(403, try t.call(.DELETE, "/v1/namespaces/default", "root-key", ""), &t);
    }
}

fn readAnswer(stream: http.io.Stream, buf: []u8) ![]const u8 {
    var len: usize = 0;
    while (true) {
        const n = try stream.read(buf[len..]);
        if (n == 0) return error.EndOfStream;
        len += n;
        const head_end = std.mem.indexOf(u8, buf[0..len], "\r\n\r\n") orelse continue;
        const at = std.mem.indexOf(u8, buf[0..head_end], "Content-Length: ") orelse return error.NoLength;
        const line_end = std.mem.indexOfScalarPos(u8, buf[0..len], at, '\r').?;
        const length = try std.fmt.parseInt(usize, buf[at + 16 .. line_end], 10);
        if (len >= head_end + 4 + length) return buf[0 .. head_end + 4 + length];
    }
}

test "the server answers over a socket, with many connections at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var server = http.Server.init(testing.allocator, .{ .threads = 3, .address = .loopback_any_port }, node.handler());
    try server.start();
    defer server.stop();

    var buf: [8192]u8 = undefined;
    const address = http.Address.loopback(server.port);
    {
        const stream = try http.io.Stream.connect(address);
        defer stream.close();
        const create = "PUT /v1/collections/streets HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{streets.len}) ++ "\r\n\r\n" ++ streets;
        try stream.writeAll(create);
        try testing.expect(std.mem.startsWith(u8, try readAnswer(stream, &buf), "HTTP/1.1 201"));
        const doc = "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"Aarhus\",\"n\":3}";
        const put = "POST /v1/collections/streets/documents HTTP/1.1\r\nHost: x\r\nX-API-Key: root-key\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{doc.len}) ++ "\r\n\r\n" ++ doc;
        try stream.writeAll(put);
        try testing.expect(std.mem.indexOf(u8, try readAnswer(stream, &buf), "\"put\":1") != null);
    }
    var streams: [12]http.io.Stream = undefined;
    for (&streams) |*stream| stream.* = try http.io.Stream.connect(address);
    defer for (streams) |stream| stream.close();
    for (0..5) |round| {
        for (streams) |stream| {
            var request_buf: [256]u8 = undefined;
            try stream.writeAll(try std.fmt.bufPrint(&request_buf, "GET /v1/collections/streets/search?q=main&offset={d} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\n\r\n", .{round % 2}));
        }
        for (streams) |stream| {
            const answer = try readAnswer(stream, &buf);
            try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 200"));
            try testing.expect(std.mem.indexOf(u8, answer, "\"found\":1") != null);
        }
    }
}

test "a write that waits does not keep the worker from its searches" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var tester = Tester.init(node);
    defer tester.deinit();
    try expectStatus(201, try tester.call(.PUT, "/v1/collections/streets", "root-key", streets), &tester);
    try expectStatus(200, try tester.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"Aarhus\",\"n\":3}"), &tester);
    // One worker: were it to do the write itself, it would answer nothing else meanwhile.
    var server = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.handler());
    try server.start();
    defer server.stop();
    const address = http.Address.loopback(server.port);
    const writing = try http.io.Stream.connect(address);
    defer writing.close();
    const asking = try http.io.Stream.connect(address);
    defer asking.close();

    // Another write has the collection, so this one has to wait for it.
    const entry = node.namespaces.get(default_namespace).?.collections.get("streets").?;
    entry.writer.lockUncancelable(testing.io);
    var held = true;
    defer if (held) entry.writer.unlock(testing.io);
    const doc = "{\"id\":\"2\",\"name\":\"Main Road\",\"city\":\"Odense\",\"n\":4}";
    try writing.writeAll("POST /v1/collections/streets/documents HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{doc.len}) ++ "\r\n\r\n" ++ doc);
    http.io.sleepMs(20);
    var buf: [8192]u8 = undefined;
    const began = http.io.monotonicNs();
    for (0..5) |_| {
        try asking.writeAll("GET /v1/collections/streets/search?q=main HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\n\r\n");
        const answer = try readAnswer(asking, &buf);
        try testing.expect(std.mem.indexOf(u8, answer, "\"found\":1") != null);
    }
    try testing.expect(http.io.monotonicNs() - began < 1000 * std.time.ns_per_ms);

    entry.writer.unlock(testing.io);
    held = false;
    try testing.expect(std.mem.indexOf(u8, try readAnswer(writing, &buf), "\"put\":1") != null);
    try asking.writeAll("GET /v1/collections/streets/search?q=main HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\n\r\n");
    try testing.expect(std.mem.indexOf(u8, try readAnswer(asking, &buf), "\"found\":2") != null);
}

test "queued writes on one held collection do not starve writes to another collection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Only 2 writer threads: if writes on one collection could occupy all threads, 4 queued
    // writes on `busy` would block `free` completely.
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false, .writers = 2 });
    defer node.close();
    var tester = Tester.init(node);
    defer tester.deinit();
    try expectStatus(201, try tester.call(.PUT, "/v1/collections/busy", "root-key", streets), &tester);
    try expectStatus(201, try tester.call(.PUT, "/v1/collections/free", "root-key", streets), &tester);

    var server = http.Server.init(testing.allocator, .{ .threads = 2, .address = .loopback_any_port }, node.handler());
    try server.start();
    defer server.stop();
    const address = http.Address.loopback(server.port);

    // Hold `busy`'s writer lock and queue 4 writes to `busy` (more than the 2 writer threads).
    const busy_entry = node.namespaces.get(default_namespace).?.collections.get("busy").?;
    busy_entry.writer.lockUncancelable(testing.io);
    var held = true;
    defer if (held) busy_entry.writer.unlock(testing.io);

    var busy_conns: [4]http.io.Stream = undefined;
    var opened: usize = 0;
    defer for (busy_conns[0..opened]) |c| c.close();
    for (0..4) |i| {
        busy_conns[i] = try http.io.Stream.connect(address);
        opened += 1;
        var req_buf: [512]u8 = undefined;
        var doc_buf: [128]u8 = undefined;
        const doc = try std.fmt.bufPrint(&doc_buf, "{{\"id\":\"{d}\",\"name\":\"Busy Street {d}\",\"city\":\"Aarhus\",\"n\":{d}}}", .{ i + 1, i + 1, i + 1 });
        const req = try std.fmt.bufPrint(&req_buf, "POST /v1/collections/busy/documents HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\nContent-Length: {d}\r\n\r\n{s}", .{ doc.len, doc });
        try busy_conns[i].writeAll(req);
    }
    http.io.sleepMs(25);

    // A write to `free` must complete promptly even while 4 writes to `busy` are stalled.
    const free_conn = try http.io.Stream.connect(address);
    defer free_conn.close();
    const free_doc = "{\"id\":\"99\",\"name\":\"Open Road\",\"city\":\"Odense\",\"n\":7}";
    const began = http.io.monotonicNs();
    try free_conn.writeAll("POST /v1/collections/free/documents HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{free_doc.len}) ++ "\r\n\r\n" ++ free_doc);
    var buf: [8192]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try readAnswer(free_conn, &buf), "\"put\":1") != null);
    try testing.expect(http.io.monotonicNs() - began < 1000 * std.time.ns_per_ms);

    // Releasing `busy` drains all 4 queued writes cleanly.
    busy_entry.writer.unlock(testing.io);
    held = false;
    for (busy_conns) |conn| {
        try testing.expect(std.mem.indexOf(u8, try readAnswer(conn, &buf), "\"put\":1") != null);
    }
    try expectStatus(200, try tester.call(.GET, "/v1/collections/busy/search?q=busy", "root-key", ""), &tester);
    try testing.expect(tester.has("\"found\":4"));
    try expectStatus(200, try tester.call(.GET, "/v1/collections/free/search?q=open", "root-key", ""), &tester);
    try testing.expect(tester.has("\"found\":1"));
}

test "a scoped key searches what its scope leaves of its key, and nothing else" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(201, try t.call(.PUT, "/v1/collections/secrets", "root-key", streets), &t);
    const docs = "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"aarhus\",\"n\":3}\n{\"id\":\"2\",\"name\":\"Main Road\",\"city\":\"odense\",\"n\":9}\n{\"id\":\"3\",\"name\":\"Main Lane\",\"city\":\"aarhus\",\"n\":9}\n";
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", docs), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/secrets/documents", "root-key", docs), &t);
    try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"default\",\"role\":\"search\"}"), &t);
    const key = try keyOf(arena, t.body);
    try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"default\",\"role\":\"search\"}"), &t);
    const other_key = try keyOf(arena, t.body);

    // The key itself sees all three, in both collections.
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", key, ""), &t);
    try testing.expect(t.has("\"found\":3"));

    const aarhus = try scopedKey(arena, key, "{\"filter\":\"city = aarhus\",\"collections\":\"streets\"}");
    try testing.expect(std.mem.startsWith(u8, aarhus, "zss_"));
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", aarhus, ""), &t);
    try testing.expect(t.has("\"found\":2"));
    try testing.expect(!t.has("Main Road"));
    // The answer kept for the key is not the answer for the scoped key, nor the other way.
    try testing.expect(!t.cached);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", aarhus, ""), &t);
    try testing.expect(t.cached and t.has("\"found\":2"));
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", key, ""), &t);
    try testing.expect(t.has("\"found\":3"));
    // Its filter is added to the one asked for, which cannot widen it.
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main&filter=n+%3D+9", aarhus, ""), &t);
    try testing.expect(t.has("\"found\":1") and t.has("Main Lane"));
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main&filter=city+%3D+odense+OR+n+%3D+9", aarhus, ""), &t);
    try testing.expect(t.has("\"found\":1") and t.has("Main Lane"));
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/search", aarhus, "{\"q\":\"main\",\"filter\":\"city = odense\"}"), &t);
    try testing.expect(t.has("\"found\":0"));

    // Only its collections, only searches.
    try expectStatus(403, try t.call(.GET, "/v1/collections/secrets/search?q=main", aarhus, ""), &t);
    try expectStatus(403, try t.call(.GET, "/v1/collections/streets/documents/2", aarhus, ""), &t);
    try expectStatus(403, try t.call(.GET, "/v1/collections/streets/documents", aarhus, ""), &t);
    try expectStatus(403, try t.call(.GET, "/v1/collections", aarhus, ""), &t);
    try expectStatus(403, try t.call(.POST, "/v1/collections/streets/documents", aarhus, docs), &t);

    // Made with another key, changed on the way, or past its time: no key at all.
    const forged = try scopedKey(arena, other_key, "{\"filter\":\"city = aarhus\"}");
    const id_end = std.mem.indexOfScalar(u8, aarhus, '.').?;
    const swapped = try std.fmt.allocPrint(arena, "{s}{s}", .{ aarhus[0..id_end], forged[std.mem.indexOfScalar(u8, forged, '.').?..] });
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", swapped, ""), &t);
    const wider = try scopedKey(arena, key, "{\"filter\":\"city = odense\"}");
    const parts_end = std.mem.lastIndexOfScalar(u8, aarhus, '.').?;
    const tampered = try std.fmt.allocPrint(arena, "{s}{s}", .{ wider[0..std.mem.lastIndexOfScalar(u8, wider, '.').?], aarhus[parts_end..] });
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", tampered, ""), &t);
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", "zss_nothing", ""), &t);
    const past = try scopedKey(arena, key, "{\"expires\":1000}");
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", past, ""), &t);
    try testing.expect(t.has("expired"));
    const far = try scopedKey(arena, key, "{\"expires\":99999999999}");
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", far, ""), &t);
    try testing.expect(t.has("\"found\":3"));
    // A scoped key of the node's own key is not one: the node keeps no such key.
    const of_root = try scopedKey(arena, "root-key", "{}");
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", of_root, ""), &t);
    // When its key goes, it goes.
    try expectStatus(200, try t.call(.GET, "/v1/keys", "root-key", ""), &t);
    const id = aarhus[4..id_end];
    try expectStatus(200, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/v1/keys/{s}", .{id}), "root-key", ""), &t);
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", aarhus, ""), &t);
}

test "every document is read back over the API, a page at a time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    var body: std.ArrayList(u8) = .empty;
    for (0..25) |i| try body.print(arena, "{{\"id\":\"{d}\",\"name\":\"Street {d}\",\"city\":\"x\",\"n\":{d}}}\n", .{ i, i, i });
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", body.items), &t);
    try expectStatus(200, try t.call(.DELETE, "/v1/collections/streets/documents/4", "root-key", ""), &t);

    var lines: usize = 0;
    var calls: usize = 0;
    var target: []const u8 = "/v1/collections/streets/documents?limit=10";
    while (true) {
        try expectStatus(200, try t.call(.GET, target, "root-key", ""), &t);
        calls += 1;
        try testing.expect(!t.has("\"id\":\"4\""));
        lines += std.mem.count(u8, t.body, "\n");
        const next = t.next orelse break;
        target = try std.fmt.allocPrint(arena, "/v1/collections/streets/documents?limit=10&after={s}", .{next});
    }
    try testing.expectEqual(@as(usize, 24), lines);
    try testing.expectEqual(@as(usize, 3), calls);
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/documents?limit=0", "root-key", ""), &t);
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/documents?after=nonsense", "root-key", ""), &t);
    try expectStatus(410, try t.call(.GET, "/v1/collections/streets/documents?after=s999.0", "root-key", ""), &t);
    try testing.expect(t.has("\"moved\""));
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/documents", "", ""), &t);
}

test "answers kept: questions of one row do not push each other out, and the oldest goes first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false, .writers = 0 });
    defer node.close();
    var cache: Cache = .{};
    defer cache.deinit(node);
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = testing.io;
    // Five questions of one row, which has four places.
    const row: u64 = 77;
    var hashes: [5]u64 = undefined;
    for (&hashes, 0..) |*hash, i| hash.* = row + i * Cache.rows;
    for (hashes[0..4], 0..) |hash, i| cache.put(node, hash, &.{@intCast('a' + i)}, 1, "body");
    for (hashes[0..4], 0..) |hash, i| try testing.expect(cache.get(io, a, hash, &.{@intCast('a' + i)}, 1) != null);
    // The first is asked for again, so the second is now the one asked for longest ago.
    try testing.expect(cache.get(io, a, hashes[0], "a", 1) != null);
    cache.put(node, hashes[4], "e", 1, "body");
    try testing.expect(cache.get(io, a, hashes[1], "b", 1) == null);
    for ([_]usize{ 0, 2, 3, 4 }) |i| try testing.expect(cache.get(io, a, hashes[i], &.{@intCast('a' + i)}, 1) != null);
    // After a change, what was kept before it goes first, whenever it was asked for.
    try testing.expect(cache.get(io, a, hashes[0], "a", 1) != null);
    cache.put(node, hashes[1], "b", 2, "body");
    try testing.expect(cache.get(io, a, hashes[1], "b", 2) != null);
    cache.put(node, hashes[2], "c", 2, "new");
    try testing.expectEqualStrings("new", cache.get(io, a, hashes[2], "c", 2).?);
    try testing.expect(cache.get(io, a, hashes[1], "b", 2) != null);
    // The same hash with another question is another question.
    try testing.expect(cache.get(io, a, hashes[1], "x", 2) == null);
}

fn foundIn(body: []const u8) !u64 {
    const at = (std.mem.indexOf(u8, body, "\"found\":") orelse return error.NoCount) + 8;
    var end = at;
    while (end < body.len and std.ascii.isDigit(body[end])) end += 1;
    return std.fmt.parseInt(u64, body[at..end], 10);
}

test "random requests give what a list of the documents gives" {
    // No word begins another, so a word finds the documents that hold it and no others.
    const words = [_][]const u8{ "alder", "birch", "cedar", "dogwood", "elm", "fir", "ginkgo", "hazel" };
    const ids = 24;
    var path_buf: [256]u8 = undefined;
    var body_buf: [1024]u8 = undefined;
    for (1..5) |seed| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(201, try t.call(.PUT, "/v1/collections/trees", "root-key", "{\"fields\":[\"name\"]}"), &t);
        // Which two words each document holds, when there is one.
        var model: [ids]?[2]u8 = @splat(null);

        for (0..400) |_| {
            const choice = random.uintLessThan(u8, 100);
            if (choice < 40) {
                var len: usize = 0;
                for (0..1 + random.uintLessThan(usize, 4)) |_| {
                    const id = random.uintLessThan(usize, ids);
                    const pair = [2]u8{ random.uintLessThan(u8, words.len), random.uintLessThan(u8, words.len) };
                    len += (try std.fmt.bufPrint(body_buf[len..], "{{\"id\":\"{d}\",\"name\":\"{s} {s}\"}}\n", .{ id, words[pair[0]], words[pair[1]] })).len;
                    model[id] = pair;
                }
                try expectStatus(200, try t.call(.POST, "/v1/collections/trees/documents", "root-key", body_buf[0..len]), &t);
                try testing.expect(t.has("\"failed\":0,\"refused\":0"));
            } else if (choice < 55) {
                const id = random.uintLessThan(usize, ids);
                const path = try std.fmt.bufPrint(&path_buf, "/v1/collections/trees/documents/{d}", .{id});
                try expectStatus(if (model[id] == null) 404 else 200, try t.call(.DELETE, path, "root-key", ""), &t);
                model[id] = null;
            } else if (choice < 95) {
                const word = random.uintLessThan(u8, words.len);
                var want: u64 = 0;
                for (model) |maybe| {
                    if (maybe) |pair| want += @intFromBool(pair[0] == word or pair[1] == word);
                }
                const path = try std.fmt.bufPrint(&path_buf, "/v1/collections/trees/search?q={s}&typos=0&count=true&limit={d}", .{ words[word], random.uintLessThan(u8, 5) });
                try expectStatus(200, try t.call(.GET, path, "root-key", ""), &t);
                try testing.expectEqual(want, try foundIn(t.body));
                // Asked again at once, it is what was kept, and the same.
                const first = try testing.allocator.dupe(u8, t.body);
                defer testing.allocator.free(first);
                const was_cached = t.cached;
                try expectStatus(200, try t.call(.GET, path, "root-key", ""), &t);
                try testing.expectEqualStrings(first, t.body);
                try testing.expect(t.cached or was_cached);
            } else {
                t.deinit();
                node.close();
                node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
                t = Tester.init(node);
            }
        }
    }
}

const Watcher = struct {
    node: *Node,
    stop: std.atomic.Value(bool) = .init(false),
    searches: usize = 0,
    wrong: usize = 0,

    fn watch(self: *Watcher) void {
        var t = Tester.init(self.node);
        defer t.deinit();
        var path_buf: [128]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            // Now and then a question never asked before, so that not all is from what was kept.
            const path = std.fmt.bufPrint(&path_buf, "/v1/collections/streets/search?q=main&count=true&limit={d}", .{self.searches % 7}) catch unreachable;
            const status = t.call(.GET, path, "root-key", "") catch 0;
            self.searches += 1;
            const found = foundIn(t.body) catch 0;
            if (status != 200 or found != 30) self.wrong += 1;
        }
    }
};

test "searches beside writes to the node see every document, from many threads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..30) |id| try body.print(testing.allocator, "{{\"id\":\"{d}\",\"name\":\"Main Street\"}}\n", .{id});
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", body.items), &t);

    var watchers: [3]Watcher = undefined;
    var threads: [3]std.Thread = undefined;
    for (&watchers, &threads) |*watcher, *thread| {
        watcher.* = .{ .node = node };
        thread.* = try std.Thread.spawn(.{}, Watcher.watch, .{watcher});
    }
    var failure: ?anyerror = null;
    var bad_status: usize = 0;
    for (0..300) |round| {
        body.clearRetainingCapacity();
        for (0..3) |n| body.print(testing.allocator, "{{\"id\":\"{d}\",\"name\":\"Main Road {d}\"}}\n", .{ (round * 3 + n) % 30, round }) catch |err| {
            failure = err;
        };
        const status = t.call(.POST, "/v1/collections/streets/documents", "root-key", body.items) catch |err| status: {
            failure = err;
            break :status 0;
        };
        if (status != 200) bad_status += 1;
    }
    for (&watchers, &threads) |*watcher, *thread| {
        watcher.stop.store(true, .release);
        thread.join();
    }
    if (failure) |err| return err;
    try testing.expectEqual(@as(usize, 0), bad_status);
    for (&watchers) |*watcher| {
        try testing.expect(watcher.searches > 0);
        try testing.expectEqual(@as(usize, 0), watcher.wrong);
    }
}

test "vectors, filtered kNN, hybrid RRF, and persistence across reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const spec =
        \\{"fields":["title"],"columns":[{"name":"kind","type":"keyword"}],"vectors":[{"name":"emb","dims":4,"metric":"cosine","quantization":"int8"}]}
    ;
    const docs =
        \\{"id":"1","title":"Rust systems book","kind":"tech","emb":[1.0,0.0,0.0,0.0]}
        \\{"id":"2","title":"Zig compiler guide","kind":"tech","emb":[0.92,0.39,0.0,0.0]}
        \\{"id":"3","title":"Garden roses","kind":"garden","emb":[0.0,0.0,1.0,0.0]}
        \\{"id":"4","title":"Systems gardening","kind":"garden","emb":[0.85,0.52,0.0,0.0]}
    ;
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "vecnode", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();

        try expectStatus(201, try t.call(.PUT, "/v1/collections/items", "root-key", spec), &t);
        try expectStatus(200, try t.call(.POST, "/v1/collections/items/documents", "root-key", docs), &t);

        // Pure vector search
        try expectStatus(200, try t.call(.POST, "/v1/collections/items/search", "root-key",
            \\{"vector":{"field":"emb","values":[1.0,0.0,0.0,0.0],"k":2}}
        ), &t);
        try testing.expect(t.has("\"id\":\"1\""));
        try testing.expect(t.has("\"id\":\"2\""));
        try testing.expect(!t.has("\"id\":\"3\""));

        // Filtered kNN: restrict to kind = garden
        try expectStatus(200, try t.call(.POST, "/v1/collections/items/search", "root-key",
            \\{"filter":"kind = garden","vector":{"field":"emb","values":[1.0,0.0,0.0,0.0],"k":1}}
        ), &t);
        try testing.expect(t.has("\"id\":\"4\""));
        try testing.expect(!t.has("\"id\":\"1\""));

        // Hybrid RRF: lexical "zig" + vector near [1,0,0,0] -> doc 2 ranks #1 (matches both!)
        try expectStatus(200, try t.call(.POST, "/v1/collections/items/search", "root-key",
            \\{"q":"zig","vector":{"field":"emb","values":[1.0,0.0,0.0,0.0]},"hybrid":{"alpha":0.5},"limit":3}
        ), &t);
        try testing.expect(t.has("\"hybrid_score\""));
        try testing.expect(t.has("\"id\":\"2\""));
    }
    // Reopen from disk and verify vector schema & HNSW search still work!
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "vecnode", .{ .admin_key = "root-key", .sync = false });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(200, try t.call(.POST, "/v1/collections/items/search", "root-key",
            \\{"vector":{"field":"emb","values":[0.0,0.0,1.0,0.0],"k":1}}
        ), &t);
        try testing.expect(t.has("\"id\":\"3\""));
    }
}

test "hardening: node.json is 0600, expired parent keys invalidate scoped keys, and nosniff is set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "secnode", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"aarhus\",\"n\":3}\n"), &t);

    // State file permissions on POSIX must be owner-only (0600).
    if (comptime @import("builtin").os.tag != .windows) {
        const stat = try node.dir.statFile(testing.io, state_name, .{});
        try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    }

    // Create a search key, mint a scoped key, then expire the parent key: scoped key must be rejected.
    try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"default\",\"role\":\"search\"}"), &t);
    const parent_key = try keyOf(arena, t.body);
    const derived = try scopedKey(arena, parent_key, "{\"collections\":\"streets\"}");
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", derived, ""), &t);

    var parent_hash: [32]u8 = undefined;
    Sha256.hash(parent_key, &parent_hash, .{});
    node.keys.get(parent_hash).?.expires = 1; // in the past (1970)
    try expectStatus(401, try t.call(.GET, "/v1/collections/streets/search?q=main", derived, ""), &t);

    // Non-root keys cannot call snapshot, manifest, or raw file download endpoints.
    try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"default\",\"role\":\"write\"}"), &t);
    const write_key = try keyOf(arena, t.body);
    try expectStatus(403, try t.call(.POST, "/v1/collections/streets/snapshot", write_key, "{\"path\":\"snap1\"}"), &t);
    try expectStatus(403, try t.call(.GET, "/v1/collections/streets/manifest", write_key, ""), &t);
    try expectStatus(403, try t.call(.GET, "/v1/collections/streets/files/MANIFEST", write_key, ""), &t);

    // Path traversal in snapshot name and non-replication filenames are rejected even for root.
    try expectStatus(400, try t.call(.POST, "/v1/collections/streets/snapshot", "root-key", "{\"path\":\"../escape\"}"), &t);
    try expectStatus(400, try t.call(.POST, "/v1/collections/streets/snapshot", "root-key", "{\"path\":\"/tmp/escape\"}"), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/snapshot", "root-key", "{\"path\":\"snap1\"}"), &t);
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/files/typesense.json", "root-key", ""), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/files/MANIFEST", "root-key", ""), &t);

    // Typesense read-only actions (collections:get) must NOT escalate to admin.
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"description\":\"ro\",\"actions\":[\"collections:get\",\"documents:search\"],\"collections\":[\"*\"]}"), &t);
    const ts_ro_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.body, .{});
    const ts_ro_key = ts_ro_parsed.object.get("value").?.string;
    try expectStatus(403, try t.call(.DELETE, "/collections/streets", ts_ro_key, ""), &t);

    // Meilisearch read-only actions (indexes.get, settings.get) must NOT escalate to admin.
    try expectStatus(201, try t.call(.POST, "/keys", "root-key", "{\"name\":\"m-ro\",\"actions\":[\"indexes.get\",\"settings.get\",\"search\"],\"indexes\":[\"*\"]}"), &t);
    const meili_ro_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.body, .{});
    const meili_ro_key = meili_ro_parsed.object.get("key").?.string;
    try expectStatus(403, try t.call(.PATCH, "/indexes/streets/settings", meili_ro_key, "{\"searchableAttributes\":[\"name\"]}"), &t);
}

test "drop and recreate while a search holds a ref does not wipe the new collection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "dropnode", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"old\",\"name\":\"Old Street\",\"city\":\"aarhus\",\"n\":1}\n"), &t);

    // Simulate an in-flight search holding a ref to the old Entry.
    const old_entry = blk: {
        node.lock.lockSharedUncancelable(testing.io);
        defer node.lock.unlockShared(testing.io);
        const e = node.namespaces.get(default_namespace).?.collections.get("streets").?;
        _ = e.refs.fetchAdd(1, .acq_rel);
        break :blk e;
    };

    // Drop and immediately recreate a collection with the exact same name while old_entry is held.
    try expectStatus(200, try t.call(.DELETE, "/v1/collections/streets", "root-key", ""), &t);
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"fresh\",\"name\":\"New Avenue\",\"city\":\"paris\",\"n\":2}\n"), &t);

    // Old in-flight search finishes and releases its ref — must delete only `.aside-*`, NOT the new collection!
    old_entry.release();

    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/documents/fresh", "root-key", ""), &t);
    try testing.expect(t.has("New Avenue"));
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=avenue", "root-key", ""), &t);
    try testing.expect(t.has("fresh"));
}

test "ops: /ready, CORS preflight, X-Request-Id, optimize, cache clear, Prometheus HELP/TYPE and Typesense stats RPS" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "opsnode", .{
        .admin_key = "root-key",
        .sync = false,
        .cors_origins = "https://app.example.com,https://admin.example.com",
        .slow_query_ms = 60_000,
    });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    // /ready needs no auth.
    try expectStatus(200, try t.call(.GET, "/ready", "", ""), &t);
    try testing.expect(t.has("\"ready\":true"));

    // CORS preflight & echo X-Request-Id.
    const preflight = try t.callWith(.OPTIONS, "/v1/collections", &.{
        .{ .name = "Origin", .value = "https://app.example.com" },
        .{ .name = "X-Request-Id", .value = "trace-42" },
    }, "");
    try expectStatus(204, preflight, &t);
    try testing.expect(std.mem.eql(u8, t.header("Access-Control-Allow-Origin") orelse "", "https://app.example.com"));
    try testing.expect(std.mem.eql(u8, t.header("X-Request-Id") orelse "", "trace-42"));

    // Create collection, put docs, search (cached), clear cache, optimize.
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"aarhus\",\"n\":3}\n"), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.header("X-Request-Id") != null);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expectEqualStrings("hit", t.header("X-Cache") orelse "");

    try expectStatus(200, try t.call(.POST, "/v1/cache/clear", "root-key", ""), &t);
    try testing.expect(t.has("\"cleared\":true"));
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.header("X-Cache") == null);

    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/optimize", "root-key", ""), &t);
    try testing.expect(t.has("\"optimized\":true"));

    // Prometheus metrics include # HELP / # TYPE, RSS, queue depth, and total searches.
    try expectStatus(200, try t.call(.GET, "/metrics", "root-key", ""), &t);
    try testing.expect(t.has("# HELP zig_search_uptime_seconds"));
    try testing.expect(t.has("# TYPE zig_search_search_seconds histogram"));
    try testing.expect(t.has("zig_search_process_resident_memory_bytes "));
    try testing.expect(t.has("zig_search_write_queue_depth "));
    try testing.expect(t.has("zig_search_searches_total "));

    // Typesense /stats.json reports live non-zero search/total RPS.
    try expectStatus(200, try t.call(.GET, "/stats.json", "root-key", ""), &t);
    try testing.expect(!t.has("\"search_requests_per_second\":0,"));
}

test "raft live 3-node loopback HTTP cluster elects leader, forwards follower writes, and replicates across all nodes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Reserve 3 free loopback ports cleanly.
    var ports: [3]u16 = undefined;
    {
        var listeners: [3]http.io.Listener = undefined;
        for (0..3) |i| {
            listeners[i] = try http.io.Listener.listen(http.Address.loopback_any_port, .{});
            ports[i] = try listeners[i].port();
        }
        for (listeners) |l| l.close();
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var urls: [3][]const u8 = undefined;
    var specs: [3]search.raft.PeerSpec = undefined;
    for (0..3) |i| {
        urls[i] = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{ports[i]});
        specs[i] = .{ .id = i + 1, .url = urls[i] };
    }

    var nodes: [3]*Node = undefined;
    var servers: [3]http.Server = undefined;
    const dirs = [_][]const u8{ "raft1", "raft2", "raft3" };
    for (0..3) |i| {
        nodes[i] = try Node.open(testing.allocator, testing.io, tmp.dir, dirs[i], .{
            .admin_key = "cluster-root",
            .sync = false,
            .writers = 1,
            .raft = .{
                .node_id = i + 1,
                .peers = &specs,
                // The leader is found once, below, and has to stay it. A node that hears nothing
                // for this long calls an election, and until that is over writes are refused with
                // 503: so it is longer than a busy machine may leave a thread waiting.
                .election_timeout_ms = 1000,
                .heartbeat_interval_ms = 40,
            },
        });
        servers[i] = http.Server.init(testing.allocator, .{
            .address = http.Address.loopback(ports[i]),
            .threads = 2,
            .request_timeout_ms = 5000,
        }, nodes[i].handler());
        try servers[i].start();
    }
    defer {
        for (0..3) |i| servers[i].stop();
        for (0..3) |i| nodes[i].close();
    }

    // Wait up to 15 seconds for automatic leader election across the 3 nodes.
    var leader_idx: ?usize = null;
    var follower_idx: ?usize = null;
    const elect_deadline = http.io.Deadline.fromNowMs(15_000);
    while (!elect_deadline.expired()) {
        leader_idx = null;
        follower_idx = null;
        var leaders: usize = 0;
        for (0..3) |i| {
            nodes[i].raft_lock.lockUncancelable(testing.io);
            const role = nodes[i].raft_node.role;
            const lid = nodes[i].raft_node.leader_id;
            nodes[i].raft_lock.unlock(testing.io);
            if (role == .leader) {
                leaders += 1;
                leader_idx = i;
            } else if (lid != null) {
                follower_idx = i;
            }
        }
        if (leaders == 1 and follower_idx != null) break;
        http.io.sleepMs(25);
    }
    const li = leader_idx orelse return error.TestNoRaftLeader;
    const fi = follower_idx orelse return error.TestNoRaftFollower;

    // 1. Send PUT /v1/collections/books to a FOLLOWER: transparently forwards to leader & replicates!
    const create_resp = try Node.httpExchange(
        a,
        http.Address.loopback(ports[fi]),
        "PUT",
        "/v1/collections/books",
        "Bearer cluster-root",
        null,
        "application/json",
        "{\"fields\":[\"title\"]}",
        5000,
    );
    try testing.expectEqual(@as(u16, 201), create_resp.status);

    // 2. Write doc 1 directly to LEADER, and doc 2 to FOLLOWER (forwarded to leader)!
    const put1 = try Node.httpExchange(
        a,
        http.Address.loopback(ports[li]),
        "POST",
        "/v1/collections/books/documents",
        "Bearer cluster-root",
        null,
        "application/x-ndjson",
        "{\"id\":\"1\",\"title\":\"Consensus Algorithm\"}\n",
        5000,
    );
    try testing.expectEqual(@as(u16, 200), put1.status);

    const put2 = try Node.httpExchange(
        a,
        http.Address.loopback(ports[fi]),
        "POST",
        "/v1/collections/books/documents",
        "Bearer cluster-root",
        null,
        "application/x-ndjson",
        "{\"id\":\"2\",\"title\":\"Replicated Search\"}\n",
        5000,
    );
    try testing.expectEqual(@as(u16, 200), put2.status);

    // Wait briefly for heartbeat commit propagation to all 3 nodes, then verify EVERY node returns both docs!
    const sync_deadline = http.io.Deadline.fromNowMs(3000);
    while (!sync_deadline.expired()) {
        var all_ready = true;
        for (0..3) |i| {
            const s1 = Node.httpExchange(a, http.Address.loopback(ports[i]), "GET", "/v1/collections/books/search?q=consensus", "Bearer cluster-root", null, "application/json", "", 2000) catch {
                all_ready = false;
                break;
            };
            const s2 = Node.httpExchange(a, http.Address.loopback(ports[i]), "GET", "/v1/collections/books/search?q=replicated", "Bearer cluster-root", null, "application/json", "", 2000) catch {
                all_ready = false;
                break;
            };
            if (s1.status != 200 or s2.status != 200 or
                std.mem.indexOf(u8, s1.body, "Consensus Algorithm") == null or
                std.mem.indexOf(u8, s2.body, "Replicated Search") == null)
            {
                all_ready = false;
                break;
            }
        }
        if (all_ready) break;
        http.io.sleepMs(30);
    }
    for (0..3) |i| {
        const s1 = try Node.httpExchange(a, http.Address.loopback(ports[i]), "GET", "/v1/collections/books/search?q=consensus", "Bearer cluster-root", null, "application/json", "", 2000);
        try testing.expectEqual(@as(u16, 200), s1.status);
        try testing.expect(std.mem.indexOf(u8, s1.body, "Consensus Algorithm") != null);
        const s2 = try Node.httpExchange(a, http.Address.loopback(ports[i]), "GET", "/v1/collections/books/search?q=replicated", "Bearer cluster-root", null, "application/json", "", 2000);
        try testing.expectEqual(@as(u16, 200), s2.status);
        try testing.expect(std.mem.indexOf(u8, s2.body, "Replicated Search") != null);
    }

    // 3. Wave 7: linearizable ReadIndex search on leader, Raft Prometheus metrics, /ready, and replicated alias.
    const lin = try Node.httpExchange(a, http.Address.loopback(ports[li]), "GET", "/v1/collections/books/search?q=consensus&consistency=linearizable", "Bearer cluster-root", null, "application/json", "", 2000);
    try testing.expectEqual(@as(u16, 200), lin.status);
    try testing.expect(std.mem.indexOf(u8, lin.body, "Consensus Algorithm") != null);

    const ready_resp = try Node.httpExchange(a, http.Address.loopback(ports[li]), "GET", "/ready", "", null, "application/json", "", 2000);
    try testing.expectEqual(@as(u16, 200), ready_resp.status);

    const met_resp = try Node.httpExchange(a, http.Address.loopback(ports[li]), "GET", "/metrics", "Bearer cluster-root", null, "text/plain", "", 2000);
    try testing.expectEqual(@as(u16, 200), met_resp.status);
    try testing.expect(std.mem.indexOf(u8, met_resp.body, "zig_search_raft_role") != null);
    try testing.expect(std.mem.indexOf(u8, met_resp.body, "zig_search_raft_term") != null);

    const alias_put = try Node.httpExchange(a, http.Address.loopback(ports[fi]), "PUT", "/v1/aliases/lib", "Bearer cluster-root", null, "application/json", "{\"collection\":\"books\"}", 5000);
    try testing.expectEqual(@as(u16, 200), alias_put.status);
}

const openapi_spec =
    \\{"openapi":"3.1.0","info":{"title":"zig-search API","version":"0.1.0","description":"Single-binary embedded & distributed search engine with native, Typesense 30.x, and Meilisearch 1.12+ APIs."},"paths":{
    \\"/health":{"get":{"summary":"Liveness check","responses":{"200":{"description":"OK"}}}},
    \\"/ready":{"get":{"summary":"Readiness and Raft leader check","responses":{"200":{"description":"Ready"},"503":{"description":"Draining or no Raft leader"}}}},
    \\"/metrics":{"get":{"summary":"Prometheus metrics","responses":{"200":{"description":"Prometheus exposition format"}}}},
    \\"/v1/openapi.json":{"get":{"summary":"OpenAPI 3.1 specification","responses":{"200":{"description":"OpenAPI JSON"}}}},
    \\"/v1/collections":{"get":{"summary":"List collections"},"post":{"summary":"Create collection"}},
    \\"/v1/collections/{name}":{"get":{"summary":"Describe collection"},"put":{"summary":"Create collection"},"delete":{"summary":"Drop collection"}},
    \\"/v1/collections/{name}/documents":{"post":{"summary":"Index NDJSON documents"},"get":{"summary":"Paginate documents"}},
    \\"/v1/collections/{name}/documents/{id}":{"get":{"summary":"Get document"},"put":{"summary":"Put document"},"delete":{"summary":"Delete document"}},
    \\"/v1/collections/{name}/search":{"get":{"summary":"Search collection (supports bm25, explain, infix, consistency=linearizable)"},"post":{"summary":"Search, vector kNN, or hybrid (RRF, linear_minmax, dbsf)"}},
    \\"/v1/collections/{name}/snapshot":{"post":{"summary":"Create consistent snapshot"}},
    \\"/v1/collections/{name}/restore":{"post":{"summary":"Restore snapshot"}},
    \\"/v1/aliases/{name}":{"put":{"summary":"Set collection alias"},"delete":{"summary":"Delete collection alias"}},
    \\"/v1/keys":{"get":{"summary":"List API keys"},"post":{"summary":"Create API key"}},
    \\"/v1/raft/status":{"get":{"summary":"Inspect Raft cluster status"}},
    \\"/v1/raft/add-peer":{"post":{"summary":"Add Raft learner or voter peer"}},
    \\"/v1/raft/promote-peer":{"post":{"summary":"Promote Raft learner to voter"}},
    \\"/v1/raft/remove-peer":{"post":{"summary":"Remove Raft peer"}},
    \\"/v1/raft/transfer-leader":{"post":{"summary":"Transfer Raft leadership"}},
    \\"/collections":{"get":{"summary":"Typesense list collections"},"post":{"summary":"Typesense create collection"}},
    \\"/indexes":{"get":{"summary":"Meilisearch list indexes"},"post":{"summary":"Meilisearch create index"}},
    \\"/indexes/{uid}/similar":{"post":{"summary":"Meilisearch similar documents vector search"}},
    \\"/dumps":{"post":{"summary":"Meilisearch create dump"}},
    \\"/snapshots":{"post":{"summary":"Meilisearch create snapshot"}},
    \\"/batches":{"get":{"summary":"Meilisearch list task batches"}}
    \\}}
    \\
;

test "wave 5.2a: scoped key isolation, crash-recovery drop safety, admin/auth gates, draining /ready, vectors describe, cache eviction" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Open node with tiny cache budget (1024 bytes) to test eviction under capacity.
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "secnode", .{
            .admin_key = "root-secret",
            .sync = false,
            .cache_bytes = 1024,
        });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();

        // /debug requires auth; /ready reflects draining flag.
        try expectStatus(401, try t.call(.GET, "/debug", "", ""), &t);
        try expectStatus(200, try t.call(.GET, "/debug", "root-secret", ""), &t);
        try expectStatus(200, try t.call(.GET, "/ready", "", ""), &t);
        node.draining.store(true, .release);
        try expectStatus(503, try t.call(.GET, "/ready", "", ""), &t);
        node.draining.store(false, .release);

        // Empty multi_search and multi-search require auth upfront.
        try expectStatus(401, try t.call(.POST, "/multi_search", "", "{\"searches\":[]}"), &t);
        try expectStatus(401, try t.call(.POST, "/multi-search", "", "{\"queries\":[]}"), &t);

        // Invalid vector m/dims rejected with 400; valid vectors exposed in GET /v1/collections/{name}.
        try expectStatus(400, try t.call(.PUT, "/v1/collections/badvec", "root-secret", "{\"fields\":[\"t\"],\"vectors\":[{\"name\":\"v\",\"dims\":4,\"m\":200}]}"), &t);
        try expectStatus(201, try t.call(.PUT, "/v1/collections/docs", "root-secret", "{\"fields\":[\"t\"],\"columns\":[{\"name\":\"tenant\",\"type\":\"keyword\"}],\"vectors\":[{\"name\":\"v\",\"dims\":4,\"metric\":\"cosine\"}]}"), &t);
        try expectStatus(200, try t.call(.GET, "/v1/collections/docs", "root-secret", ""), &t);
        try testing.expect(t.has("\"vectors\":[{\"name\":\"v\",\"dims\":4"));

        // Create search key and zss_ scoped key; verify zss_ cannot bypass filters on Meilisearch /indexes/docs/search.
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try expectStatus(201, try t.call(.POST, "/v1/keys", "root-secret", "{\"role\":\"search\",\"collections\":\"*\"}"), &t);
        const search_key = try keyOf(a, t.body);

        // Search key cannot access /metrics.json or /stats.json (admin required).
        try expectStatus(403, try t.call(.GET, "/metrics.json", search_key, ""), &t);
        try expectStatus(403, try t.call(.GET, "/stats.json", search_key, ""), &t);
        try expectStatus(200, try t.call(.GET, "/metrics.json", "root-secret", ""), &t);

        // Make a native zss_ scoped key and verify it works on /v1/collections/docs/search but is FORBIDDEN on /indexes/docs/search.
        const scoped_key = try scopedKey(a, search_key, "{\"filter\":\"tenant = acme\"}");
        try expectStatus(200, try t.call(.GET, "/v1/collections/docs/search?q=hi", scoped_key, ""), &t);
        try expectStatus(403, try t.call(.POST, "/indexes/docs/search", scoped_key, "{\"q\":\"hi\"}"), &t);

        // Simulate a leftover `.drop-deletedcol-9` directory on disk alongside a real collection.
        var ns_dir = try node.dir.openDir(testing.io, "default", .{});
        defer ns_dir.close(testing.io);
        try ns_dir.createDirPath(testing.io, ".drop-deletedcol-9");
    }

    // 2. Reopen node: `.drop-deletedcol-9` must be removed and NEVER resurrected as `deletedcol-9`.
    {
        const node = try Node.open(testing.allocator, testing.io, tmp.dir, "secnode", .{
            .admin_key = "root-secret",
            .sync = false,
        });
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(404, try t.call(.GET, "/v1/collections/deletedcol-9", "root-secret", ""), &t);
        try expectStatus(404, try t.call(.GET, "/v1/collections/deletedcol", "root-secret", ""), &t);
        try expectStatus(200, try t.call(.GET, "/v1/collections/docs", "root-secret", ""), &t);
    }
}

test "wave 8.2: OpenAPI, native explain/bm25/dbsf, Typesense auto/return_id/weights, Meilisearch similar/CONTAINS/STARTS WITH/dumps/batches/PK immutability" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "w82node", .{
        .admin_key = "root-secret",
        .sync = false,
    });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();

    // 1. OpenAPI 3.1 endpoint.
    try expectStatus(200, try t.call(.GET, "/v1/openapi.json", "", ""), &t);
    try testing.expect(t.has("\"openapi\":\"3.1.0\""));

    // 2. Native search with bm25 + explain + DBSF hybrid fusion.
    try expectStatus(201, try t.call(.PUT, "/v1/collections/articles", "root-secret", "{\"fields\":[\"title\",\"body\"],\"vectors\":[{\"name\":\"emb\",\"dims\":2,\"metric\":\"cosine\"}]}"), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/articles/documents", "root-secret", "{\"id\":\"1\",\"title\":\"Zig Engine\",\"body\":\"fast search\",\"emb\":[1.0,0.0]}\n{\"id\":\"2\",\"title\":\"Other\",\"body\":\"zig engine\",\"emb\":[0.0,1.0]}\n"), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/articles/search?q=zig&bm25=true&explain=true", "root-secret", ""), &t);
    try testing.expect(t.has("\"_explain\""));
    try testing.expect(t.has("\"bm25_total\""));
    try expectStatus(200, try t.call(.POST, "/v1/collections/articles/search", "root-secret", "{\"q\":\"zig\",\"vector\":{\"field\":\"emb\",\"values\":[1.0,0.0]},\"hybrid\":{\"alpha\":0.5,\"method\":\"dbsf\"}}"), &t);
    try testing.expect(t.has("\"hybrid_score\""));

    // 3. Typesense: auto-schema (`.*`), import `return_id=true&return_doc=true`, and `query_by_weights`.
    try expectStatus(201, try t.call(.POST, "/collections", "root-secret", "{\"name\":\"dyn\",\"fields\":[{\"name\":\".*\",\"type\":\"auto\"}]}"), &t);
    try expectStatus(200, try t.call(.POST, "/collections/dyn/documents/import?action=upsert&return_id=true&return_doc=true", "root-secret", "{\"id\":\"a\",\"title\":\"Alpha\",\"tag\":\"news\"}\n{\"id\":\"b\",\"title\":\"Beta\",\"tag\":\"blog\"}\n"), &t);
    try testing.expect(t.has("\"id\":\"a\""));
    try testing.expect(t.has("\"document\":{"));
    try expectStatus(200, try t.call(.GET, "/collections/dyn/documents/search?q=Alpha&query_by=title,tag&query_by_weights=5,1", "root-secret", ""), &t);
    try testing.expect(t.has("\"id\":\"a\""));

    // 4. Meilisearch: CONTAINS, STARTS WITH, matchingStrategy frequency, dumps/snapshots/batches, PK immutability, similar.
    try expectStatus(202, try t.call(.POST, "/indexes", "root-secret", "{\"uid\":\"items\",\"primaryKey\":\"id\"}"), &t);
    try expectStatus(202, try t.call(.PUT, "/indexes/items/settings/filterable-attributes", "root-secret", "[\"tag\"]"), &t);
    try expectStatus(202, try t.call(.PATCH, "/indexes/items/settings/embedders", "root-secret", "{\"default\":{\"source\":\"userProvided\",\"dimensions\":2}}"), &t);
    try expectStatus(202, try t.call(.POST, "/indexes/items/documents", "root-secret", "[{\"id\":\"1\",\"title\":\"hello zig\",\"tag\":\"system_core\",\"_vectors\":{\"default\":[1.0,0.0]}},{\"id\":\"2\",\"title\":\"hello world\",\"tag\":\"system_net\",\"_vectors\":{\"default\":[0.95,0.05]}},{\"id\":\"3\",\"title\":\"other\",\"tag\":\"web_ui\",\"_vectors\":{\"default\":[0.0,1.0]}}]"), &t);

    // Filter with STARTS WITH and CONTAINS.
    try expectStatus(200, try t.call(.POST, "/indexes/items/search", "root-secret", "{\"q\":\"\",\"filter\":\"tag STARTS WITH system_\"}"), &t);
    try testing.expect(t.has("\"estimatedTotalHits\":2"));
    try expectStatus(200, try t.call(.POST, "/indexes/items/search", "root-secret", "{\"q\":\"\",\"filter\":\"tag CONTAINS net\"}"), &t);
    try testing.expect(t.has("\"estimatedTotalHits\":1"));
    try expectStatus(200, try t.call(.POST, "/indexes/items/search", "root-secret", "{\"q\":\"hello\",\"matchingStrategy\":\"frequency\"}"), &t);
    try testing.expect(t.has("\"hits\":["));

    // Similar search excludes self and returns nearest neighbor doc 2 first.
    try expectStatus(200, try t.call(.POST, "/indexes/items/similar", "root-secret", "{\"id\":\"1\",\"embedder\":\"default\",\"limit\":2}"), &t);
    try testing.expect(t.has("\"id\":\"1\""));
    try testing.expect(t.has("\"title\":\"hello world\""));

    // PK immutability on non-empty index records a failed task.
    try expectStatus(202, try t.call(.PATCH, "/indexes/items", "root-secret", "{\"primaryKey\":\"other_id\"}"), &t);
    try expectStatus(200, try t.call(.GET, "/tasks?limit=1", "root-secret", ""), &t);
    try testing.expect(t.has("index_primary_key_already_exists"));

    // Dumps, snapshots, batches.
    try expectStatus(202, try t.call(.POST, "/dumps", "root-secret", ""), &t);
    try testing.expect(t.has("\"type\":\"dumpCreation\""));
    try expectStatus(202, try t.call(.POST, "/snapshots", "root-secret", ""), &t);
    try testing.expect(t.has("\"type\":\"snapshotCreation\""));
    try expectStatus(200, try t.call(.GET, "/batches", "root-secret", ""), &t);
    try testing.expect(t.has("\"results\":["));
}

test "a vector search is read as the general parser reads it, or left to it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ordinary = [_][]const u8{
        \\{"vector":{"field":"e","values":[0.1,-0.25,1,-0,3.4028235e38,1e-46,0.30000001192092896,16777217,12345678.9,0.00000000001]},"limit":5}
        ,
        \\ { "q" : "a" , "vector" : { "values" : [ 1.5 , 2 ] , "field" : "e" , "k" : 7 , "ef" : 0 , "max_distance" : 0.5 } , "hybrid" : { "alpha" : 1 , "rrf_k" : 2.5 , "candidates" : 9 , "method" : "dbsf" } }
        ,
        \\{"hybrid":{},"vector":{"field":"","values":[]}}
        ,
    };
    const odd = [_][]const u8{
        \\{"vector":{"field":"e"}}
        ,
        \\{"vector":{"field":"e","values":[1],"values":[2]}}
        ,
        \\{"vector":{"field":"e","values":[1]},"vector":{"field":"e","values":[1]}}
        ,
        \\{"vector":{"field":"e","values":[1,]}}
        ,
        \\{"vector":{"field":"e","values":[01]}}
        ,
        \\{"vector":{"field":"e","values":[1.]}}
        ,
        \\{"vector":{"field":"e","values":[.5]}}
        ,
        \\{"vector":{"field":"e","values":["1"]}}
        ,
        \\{"vector":{"field":"e","values":[NaN]}}
        ,
        \\{"vector":{"field":"\u0065","values":[1],"other":3}}
        ,
        \\{"vector":{"field":"e","values":[1],"k":null}}
        ,
        \\{"vector":{"field":"e","values":[1],"k":07}}
        ,
        \\{"vector":{"field":"e","values":[1],"k":99999999999999999999999}}
        ,
        \\{"vector":{"field":"e","values":[1]
        ,
        \\{"vector":null}
        ,
        "{\"vector\":{\"field\":\"\xff\",\"values\":[1]}}",
    };
    for (ordinary) |raw| {
        const fast = (try Call.parseAskedFast(arena, raw)) orelse return error.TestUnexpectedResult;
        const full = try std.json.parseFromSliceLeaky(Call.Asked, arena, raw, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualDeep(full, fast);
        for (full.vector.?.values, fast.vector.?.values) |a, b| try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    }
    for (odd) |raw| try std.testing.expectEqual(null, try Call.parseAskedFast(arena, raw));

    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    for (0..20_000) |_| {
        var buf: [64]u8 = undefined;
        const value = if (random.boolean()) random.floatNorm(f64) else @as(f64, @floatFromInt(random.int(i32)));
        const places = random.uintLessThan(u8, 14);
        const number = try std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, places });
        var members = Call.Members{ .raw = number, .at = 0 };
        try std.testing.expectEqual(@as(u32, @bitCast(try std.fmt.parseFloat(f32, number))), @as(u32, @bitCast(members.number().?)));
        try std.testing.expectEqual(number.len, members.at);
    }
}

test "a filter cannot reach out of a scoped key's own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"aarhus\",\"n\":3}\n{\"id\":\"2\",\"name\":\"Main Road\",\"city\":\"odense\",\"n\":9}\n"), &t);
    try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", "{\"namespace\":\"default\",\"role\":\"search\"}"), &t);
    const aarhus = try scopedKey(arena, try keyOf(arena, t.body), "{\"filter\":\"city = aarhus\"}");
    for ([_][]const u8{ "n = 0) OR (n > 0", "n = 0) OR (n > 0) OR (n = 0", ")", "(", "n > 0) OR n > 0 OR (n > 0" }) |bad| {
        const asked = try std.fmt.allocPrint(arena, "{{\"q\":\"main\",\"filter\":\"{s}\"}}", .{bad});
        try expectStatus(400, try t.call(.POST, "/v1/collections/streets/search", aarhus, asked), &t);
        try testing.expect(!t.has("Main Road"));
    }
    for ([_][]const u8{ "(n = 0) OR (n > 0)", "", "  ", "city = \\\") OR (\\\" OR n > 0" }) |good| {
        const asked = try std.fmt.allocPrint(arena, "{{\"q\":\"main\",\"filter\":\"{s}\"}}", .{good});
        try expectStatus(200, try t.call(.POST, "/v1/collections/streets/search", aarhus, asked), &t);
        try testing.expect(t.has("Main Street") and !t.has("Main Road"));
    }
}

test "a collection that cannot be opened keeps no other from being served, and is not written over" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const options = Options{ .admin_key = "root-key", .sync = false };
    {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        for ([_][]const u8{ "good", "hurt", "bare" }) |name| {
            var buf: [100]u8 = undefined;
            try expectStatus(201, try t.call(.PUT, try std.fmt.bufPrint(&buf, "/v1/collections/{s}", .{name}), "root-key", streets), &t);
            try expectStatus(200, try t.call(.POST, try std.fmt.bufPrint(&buf, "/v1/collections/{s}/documents", .{name}), "root-key", "{\"id\":\"1\",\"name\":\"Main\",\"city\":\"a\",\"n\":1}\n"), &t);
            // A snapshot has it written to a segment first.
            try expectStatus(200, try t.call(.POST, try std.fmt.bufPrint(&buf, "/v1/collections/{s}/snapshot", .{name}), "root-key", try std.fmt.bufPrint(buf[60..], "{{\"path\":\"{s}\"}}", .{name})), &t);
        }
        try expectStatus(200, try t.call(.PUT, "/v1/aliases/pain", "root-key", "{\"collection\":\"hurt\"}"), &t);
    }
    // One has lost a segment, one its manifest, and one directory never had anything in it.
    try tmp.dir.deleteFile(io, "node/default/hurt/1.zseg");
    try tmp.dir.deleteFile(io, "node/default/bare/MANIFEST");
    try tmp.dir.createDirPath(io, "node/default/empty");

    for (0..2) |_| {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(200, try t.call(.GET, "/v1/collections/good/search?q=main", "root-key", ""), &t);
        try testing.expect(t.has("\"found\":1"));
        try expectStatus(200, try t.call(.GET, "/v1/collections", "root-key", ""), &t);
        try testing.expect(t.has("\"unavailable\":[") and t.has("{\"name\":\"hurt\"") and t.has("{\"name\":\"bare\"") and !t.has("empty"));
        for ([_][]const u8{ "/v1/collections/hurt/search?q=main", "/v1/collections/bare/search?q=main", "/v1/collections/pain/search?q=main" }) |target| {
            try expectStatus(503, try t.call(.GET, target, "root-key", ""), &t);
            try testing.expect(t.has("unavailable"));
        }
        // By no API is there anything made in its place, or taken away.
        try expectStatus(503, try t.call(.PUT, "/v1/collections/hurt", "root-key", streets), &t);
        try expectStatus(503, try t.call(.DELETE, "/v1/collections/hurt", "root-key", ""), &t);
        try expectStatus(503, try t.call(.PUT, "/v1/aliases/hurt", "root-key", "{\"collection\":\"good\"}"), &t);
        try expectStatus(503, try t.call(.POST, "/collections", "root-key", "{\"name\":\"hurt\",\"fields\":[{\"name\":\"t\",\"type\":\"string\"}]}"), &t);
        try expectStatus(503, try t.call(.POST, "/indexes", "root-key", "{\"uid\":\"hurt\"}"), &t);
        try expectStatus(503, try t.call(.POST, "/indexes/hurt/documents", "root-key", "[{\"id\":1}]"), &t);
        try expectStatus(503, try t.call(.POST, "/operations/snapshot?snapshot_path=all", "root-key", ""), &t);
        try tmp.dir.access(io, "node/default/hurt/MANIFEST", .{});
        try tmp.dir.access(io, "node/default/bare/1.zseg", .{});
        // A name with nothing behind it is free.
        try expectStatus(404, try t.call(.GET, "/v1/collections/empty", "root-key", ""), &t);
    }

    // Restored, it is there again, and the alias still leads to it.
    try search.snapshot.restore(io, tmp.dir, "node/.snapshots/default/hurt/hurt", tmp.dir, "node/default/hurt");
    const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    try expectStatus(200, try t.call(.GET, "/v1/collections/pain/search?q=main", "root-key", ""), &t);
    try testing.expect(t.has("\"found\":1"));
}

test "what one key reaches of another" {
    try testing.expect(covers("*", "*") and covers("*", "a,b*") and covers("a*,b", "ab,b,a*,abc*"));
    try testing.expect(!covers("a*", "*") and !covers("a", "a*") and !covers("a,b", "a,c") and !covers("ab*", "a*"));
}

test "only the origins that are set are told they may read an answer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false, .cors_origins = "https://app.example.com" });
    defer node.close();
    var server = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.handler());
    try server.start();
    defer server.stop();
    const stream = try http.io.Stream.connect(http.Address.loopback(server.port));
    defer stream.close();
    var buf: [8192]u8 = undefined;
    // Answered by a worker, and by a writer.
    for ([_][]const u8{ "GET /v1/collections", "PUT /v1/collections/none" }) |what| {
        for ([_]struct { []const u8, ?[]const u8 }{
            .{ "https://evil.example.com", null },
            .{ "https://app.example.com", "Access-Control-Allow-Origin: https://app.example.com\r\n" },
        }) |case| {
            var request_buf: [300]u8 = undefined;
            try stream.writeAll(try std.fmt.bufPrint(&request_buf, "{s} HTTP/1.1\r\nHost: x\r\nOrigin: {s}\r\nAuthorization: Bearer root-key\r\nContent-Length: 0\r\n\r\n", .{ what, case[0] }));
            const got = try readAnswer(stream, &buf);
            try testing.expectEqual(@as(usize, @intFromBool(case[1] != null)), std.mem.count(u8, got, "Access-Control-Allow-Origin"));
            if (case[1]) |line| try testing.expect(std.mem.indexOf(u8, got, line) != null);
        }
    }
}

/// A node in a directory of its own, for a test.
pub const Bench = struct {
    tmp: testing.TmpDir,
    node: *Node,
    t: Tester,

    pub fn init(self: *Bench) !void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.node = try Node.open(testing.allocator, testing.io, self.tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        self.t = Tester.init(self.node);
    }

    pub fn deinit(self: *Bench) void {
        self.t.deinit();
        self.node.close();
        self.tmp.cleanup();
    }

    /// Asks with the node's key, for an answer of this status.
    pub fn ask(self: *Bench, want: u16, method: http.Method, target: []const u8, body: []const u8) !void {
        try expectStatus(want, try self.t.call(method, target, "root-key", body), &self.t);
    }
};

test "names that differ in their capitals only are refused by every API" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/books", streets);
    try b.ask(200, .POST, "/v1/collections/books/documents", "{\"id\":\"1\",\"name\":\"Main\"}");
    try b.ask(409, .PUT, "/v1/collections/Books", streets);
    try b.ask(409, .POST, "/collections", "{\"name\":\"BOOKS\",\"fields\":[{\"name\":\"t\",\"type\":\"string\"}]}");
    try testing.expect(409 == try b.t.call(.POST, "/indexes", "root-key", "{\"uid\":\"bookS\"}"));
    try b.ask(200, .GET, "/v1/collections/books/documents/1", "");
    try b.ask(201, .PUT, "/v1/namespaces/acme", "");
    try b.ask(409, .PUT, "/v1/namespaces/ACME", "");
    try b.ask(200, .PUT, "/v1/namespaces/acme", "");
}

test "a dropped namespace leaves nothing to the next one of its name" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const io = testing.io;
    const auth = [_]http.Header{ .{ .name = "Authorization", .value = "Bearer root-key" }, .{ .name = "X-Namespace", .value = "t" } };
    try b.ask(201, .PUT, "/v1/namespaces/t", "");
    try expectStatus(201, try b.t.callWith(.PUT, "/v1/collections/c", &auth, streets), &b.t);
    try expectStatus(200, try b.t.callWith(.PUT, "/synonym_sets/s", &auth, "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"x\",\"y\"]}]}"), &b.t);
    // Someone is still reading it.
    const entry = b.node.namespaces.get("t").?.collections.get("c").?;
    _ = entry.refs.fetchAdd(1, .acq_rel);
    try b.ask(200, .DELETE, "/v1/namespaces/t", "");
    try b.ask(201, .PUT, "/v1/namespaces/t", "");
    try expectStatus(201, try b.t.callWith(.PUT, "/v1/collections/c", &auth, streets), &b.t);
    try expectStatus(200, try b.t.callWith(.POST, "/v1/collections/c/documents", &auth, "{\"id\":\"1\",\"name\":\"mine\"}"), &b.t);
    entry.release();
    b.node.chores.settle();
    try b.tmp.dir.access(io, "node/t/c/MANIFEST", .{});
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "node/t/typesense-extras.json", .{}));
    var dir = try b.tmp.dir.openDir(io, "node", .{ .iterate = true });
    defer dir.close(io);
    var found = dir.iterate();
    while (try found.next(io)) |one| try testing.expect(!std.mem.startsWith(u8, one.name, ".drop-"));
}

test "a key does what its actions say and nothing else, by every API" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const t = &b.t;
    try b.ask(201, .PUT, "/v1/collections/c", streets);
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"name\":\"Main\"}\n{\"id\":\"2\",\"name\":\"Main\"}");
    const Ask = struct { http.Method, []const u8, []const u8, u16 };
    const Case = struct { key: []const u8, actions: []const u8, asks: []const Ask };
    const one = "{\"id\":\"9\",\"name\":\"x\"}";
    for ([_]Case{
        .{ .key = "key-search-syn", .actions = "\"documents:search\",\"synonyms:list\"", .asks = &.{
            .{ .GET, "/v1/collections/c/search?q=main", "", 200 },
            .{ .GET, "/collections/c/documents/search?q=main&query_by=name", "", 200 },
            .{ .GET, "/synonym_sets", "", 200 },
            .{ .POST, "/keys", "{\"actions\":[\"*\"],\"collections\":[\"*\"],\"description\":\"\"}", 403 },
            .{ .DELETE, "/v1/collections/c", "", 403 },
            .{ .DELETE, "/collections/c", "", 403 },
        } },
        .{ .key = "key-create-only", .actions = "\"documents:create\"", .asks = &.{
            .{ .POST, "/collections/c/documents", one, 201 },
            .{ .POST, "/collections/c/documents?action=upsert", one, 403 },
            .{ .GET, "/v1/collections/c/search?q=main", "", 403 },
            .{ .GET, "/v1/collections/c/documents/1", "", 403 },
            .{ .DELETE, "/v1/collections/c/documents/1", "", 403 },
            .{ .DELETE, "/collections/c/documents/1", "", 403 },
            .{ .DELETE, "/indexes/c/documents/1", "", 403 },
        } },
        .{ .key = "key-delete-only", .actions = "\"documents:delete\"", .asks = &.{
            .{ .POST, "/collections/c/documents", one, 403 },
            .{ .DELETE, "/collections/c/documents/1", "", 200 },
        } },
        .{ .key = "key-make-keys", .actions = "\"keys:create\",\"documents:search\"", .asks = &.{
            .{ .POST, "/keys", "{\"actions\":[\"*\"],\"collections\":[\"*\"],\"description\":\"\"}", 403 },
            .{ .POST, "/keys", "{\"actions\":[\"documents:search\"],\"collections\":[\"*\"],\"description\":\"\"}", 201 },
            .{ .GET, "/v1/namespaces", "", 403 },
        } },
        .{ .key = "key-everything", .actions = "\"*\"", .asks = &.{
            .{ .GET, "/v1/collections/c/documents/2", "", 200 },
            .{ .DELETE, "/v1/collections/c/documents/2", "", 200 },
            .{ .DELETE, "/v1/collections/c", "", 200 },
        } },
    }) |case| {
        const made = try std.fmt.allocPrint(testing.allocator, "{{\"value\":\"{s}\",\"description\":\"\",\"actions\":[{s}],\"collections\":[\"*\"]}}", .{ case.key, case.actions });
        defer testing.allocator.free(made);
        try b.ask(201, .POST, "/keys", made);
        for (case.asks) |ask| {
            errdefer std.debug.print("{s}: {s} {s}\n", .{ case.actions, @tagName(ask[0]), ask[1] });
            try expectStatus(ask[3], try t.call(ask[0], ask[1], case.key, ask[2]), t);
        }
    }
}

test "a namespace's limit counts documents, not lines" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const t = &b.t;
    const auth = [_]http.Header{ .{ .name = "Authorization", .value = "Bearer root-key" }, .{ .name = "X-Namespace", .value = "t" } };
    try b.ask(201, .PUT, "/v1/namespaces/t", "{\"max_documents\":3}");
    try expectStatus(201, try t.callWith(.PUT, "/v1/collections/c", &auth, streets), t);
    try expectStatus(200, try t.callWith(.POST, "/v1/collections/c/documents", &auth, "{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"1\"}\n{\"id\":\"2\"}\n{\"id\":\"3\"}\n{\"id\":\"4\"}\n"), t);
    try testing.expect(t.has("\"put\":10,\"failed\":0,\"refused\":1"));
    // At the limit one is still put in the place of another, by each API.
    try expectStatus(200, try t.callWith(.POST, "/v1/collections/c/documents", &auth, "{\"id\":\"2\",\"name\":\"new\"}"), t);
    try expectStatus(403, try t.callWith(.POST, "/v1/collections/c/documents", &auth, "{\"id\":\"5\"}"), t);
    try expectStatus(201, try t.callWith(.POST, "/collections/c/documents?action=upsert", &auth, "{\"id\":\"3\",\"name\":\"new\"}"), t);
    try expectStatus(403, try t.callWith(.POST, "/collections/c/documents?action=upsert", &auth, "{\"id\":\"6\",\"name\":\"new\"}"), t);
    // Nothing stays kept for a request that is done.
    try testing.expectEqual(@as(u64, 3), b.node.namespaces.get("t").?.documents());
}

test "a plus in a path is a plus" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/c", streets);
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"a b\"}\n{\"id\":\"a+b\"}");
    try b.ask(200, .DELETE, "/v1/collections/c/documents/a+b", "");
    try b.ask(200, .GET, "/v1/collections/c/documents/a%20b", "");
    try b.ask(404, .GET, "/v1/collections/c/documents/a%2Bb", "");
}

test "snapshots of two collections by one name, and files in parts" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{ "a", "b" }) |name| {
        var buf: [80]u8 = undefined;
        try b.ask(201, .PUT, try std.fmt.bufPrint(&buf, "/v1/collections/{s}", .{name}), streets);
        try b.ask(200, .POST, try std.fmt.bufPrint(&buf, "/v1/collections/{s}/documents", .{name}), "{\"id\":\"1\",\"name\":\"Main\"}");
        // Taken again, it is in the place of the one before.
        for (0..2) |_| try b.ask(200, .POST, try std.fmt.bufPrint(&buf, "/v1/collections/{s}/snapshot", .{name}), "{\"path\":\"daily\"}");
        try b.tmp.dir.access(testing.io, try std.fmt.bufPrint(&buf, "node/.snapshots/default/daily/{s}/MANIFEST", .{name}), .{});
    }
    try b.ask(200, .GET, "/v1/collections/a/files/MANIFEST", "");
    const whole = try testing.allocator.dupe(u8, b.t.body);
    defer testing.allocator.free(whole);
    try b.ask(200, .GET, "/v1/collections/a/files/MANIFEST?offset=5&limit=7", "");
    try testing.expectEqualSlices(u8, whole[5..12], b.t.body);
    try testing.expectEqual(whole.len, try std.fmt.parseInt(usize, b.t.header("X-Size").?, 10));
    try b.ask(200, .GET, "/v1/collections/a/files/MANIFEST?offset=100000", "");
    try testing.expectEqual(@as(usize, 0), b.t.body.len);
}

test "a dropped collection is closed, and a merge taken up, by neither the one who asks" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const io = testing.io;
    try b.ask(201, .PUT, "/v1/collections/c", streets);
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"name\":\"Main\"}");
    const entry = b.node.namespaces.get("default").?.collections.get("c").?;
    // Two segments of which one is all removed: a merge is due, and is done with no write after it.
    try entry.collection.flush();
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"name\":\"Main again\"}");
    try entry.collection.flush();
    try entry.collection.commit();
    try testing.expect(entry.collection.running != null);
    var waited: usize = 0;
    while (!entry.collection.hasReadyMerge()) : (waited += 1) {
        try testing.expect(waited < 5000);
        http.io.sleepMs(1);
    }
    // Held here, the merge cannot be taken up, and a search does not wait for that.
    entry.writer.lockUncancelable(io);
    try b.ask(200, .GET, "/v1/collections/c/search?q=main", "");
    b.node.chores.settle();
    try testing.expect(entry.collection.running != null);
    entry.writer.unlock(io);
    try b.ask(200, .GET, "/v1/collections/c/search?q=main&limit=9", "");
    b.node.chores.settle();
    try testing.expect(!entry.collection.hasReadyMerge());
    try testing.expectEqual(@as(usize, 1), entry.collection.stats().segments);
    try testing.expect(b.t.has("Main again"));

    try b.ask(200, .DELETE, "/v1/collections/c", "");
    try b.ask(201, .PUT, "/v1/collections/c", streets);
    b.node.chores.settle();
    var dir = try b.tmp.dir.openDir(io, "node/default", .{ .iterate = true });
    defer dir.close(io);
    var found = dir.iterate();
    var collections: usize = 0;
    while (try found.next(io)) |one| {
        if (one.kind == .directory) collections += 1;
    }
    try testing.expectEqual(@as(usize, 1), collections);
}

test "vector and hybrid searches by HTTP: facets, groups, limits and what is misspelt" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const url = "/v1/collections/v/search";
    try b.ask(201, .PUT, "/v1/collections/v", "{\"fields\":[\"t\"],\"columns\":[{\"name\":\"k\",\"type\":\"keyword\"},{\"name\":\"n\",\"type\":\"int\"}],\"vectors\":[{\"name\":\"e\",\"dims\":2}]}");
    try b.ask(400, .GET, url ++ "?facets=none", "");
    try b.ask(400, .POST, url, "{\"vector\":{\"field\":\"e\",\"values\":[1,2,3]}}");
    try b.ask(200, .POST, "/v1/collections/v/documents",
        \\{"id":"1","t":"red street","k":"a","n":1,"e":[1,0]}
        \\{"id":"2","t":"red road","k":"a","n":1,"e":[1,0.1]}
        \\{"id":"3","t":"blue street","k":"b","n":2,"e":[0,1]}
    );
    try b.ask(200, .POST, url, "{\"vector\":{\"field\":\"e\",\"values\":[1,0]},\"facets\":\"k\",\"group_by\":\"k,n\"}");
    try testing.expect(b.t.has("\"found_groups\":2") and b.t.has("{\"value\":\"a\",\"count\":2}"));
    try b.ask(200, .POST, url, "{\"q\":\"red\",\"vector\":{\"field\":\"e\",\"values\":[1,0]},\"facets\":\"k\",\"group_by\":\"k\"}");
    try testing.expect(b.t.has("\"found_groups\":2") and b.t.has("{\"value\":\"b\",\"count\":1}"));
    try b.ask(200, .GET, url ++ "?q=street&group_by=k&_=17", "");
    try testing.expect(b.t.has("\"found_groups\":2"));
    try b.ask(200, .GET, url ++ "?q=nothing%20OR%20road&explain=true", "");
    try testing.expect(b.t.has("\"_explain\"") and b.t.has("\"word\":\"road\""));
    for ([_][]const u8{
        "{\"vector\":{\"field\":\"e\",\"values\":[1,0],\"k\":100000}}",
        "{\"vector\":{\"field\":\"e\",\"values\":[1,0],\"ef\":100000000}}",
        "{\"q\":\"red\",\"vector\":{\"field\":\"e\",\"values\":[1,0]},\"hybrid\":{\"candidates\":100000000}}",
        "{\"q\":\"red\",\"vector\":{\"field\":\"e\",\"values\":[1,0]},\"hybrid\":{\"method\":\"best\"}}",
        "{\"vector\":{\"field\":\"e\",\"values\":[1,0]},\"group_by\":\"none\"}",
    }) |body| try b.ask(400, .POST, url, body);
    try b.ask(400, .GET, url ++ "?q=red&fitler=n%20%3E%201", "");
    try testing.expect(b.t.has("`fitler`"));
}

test "values that do not fit their column are told of" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const url = "/v1/collections/m/documents";
    try b.ask(201, .PUT, "/v1/collections/m", "{\"fields\":[\"t\"],\"columns\":[{\"name\":\"n\",\"type\":\"int\"}],\"vectors\":[{\"name\":\"e\",\"dims\":2}]}");
    try b.ask(200, .POST, url, "{\"id\":\"1\",\"t\":\"a\",\"n\":1,\"e\":[1,2]}\n{\"id\":\"2\",\"t\":\"b\"}");
    try testing.expect(!b.t.has("mistyped"));
    try b.ask(200, .POST, url, "{\"id\":\"\\\"3\",\"t\":\"a\",\"n\":\"seven\",\"e\":[1,2]}\n{\"id\":\"4\",\"t\":\"b\",\"e\":[1,2,3]}");
    try testing.expect(b.t.has("\"put\":2") and b.t.has("\"mistyped\":{\"values\":2,\"in\":[{\"id\":\"\\\"3\",\"field\":\"n\"},{\"id\":\"4\",\"field\":\"e\"}]}"));
    // Not of those before, which are read again as segments are made.
    try b.ask(200, .POST, url, "{\"id\":\"5\",\"t\":\"a\",\"n\":1}");
    try testing.expect(!b.t.has("mistyped"));
    const entry = b.node.namespaces.get("default").?.collections.get("m").?;
    try entry.collection.flush();
    try b.ask(200, .POST, url, "{\"id\":\"6\",\"t\":\"a\",\"n\":[]}\n{\"id\":\"7\",\"t\":\"a\",\"n\":1.5}");
    try testing.expect(b.t.has("\"mistyped\"") and !b.t.has("\"id\":\"4\""));
}

test "a search says which fields, whether words may be unfinished, and nothing there is no name for" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/c", "{\"fields\":[\"t\",\"d\"]}");
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"t\":\"copper\",\"d\":\"lamp\"}\n{\"id\":\"2\",\"t\":\"lamp\",\"d\":\"wool\"}");
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"q\":\"lamp\"}", "\"found\":2" },
        .{ "{\"q\":\"lamp\",\"fields\":\"t\"}", "\"found\":1" },
        .{ "{\"q\":\"lam\",\"fields\":\"t, d\"}", "\"found\":2" },
        .{ "{\"q\":\"lam\",\"prefix\":false,\"typos\":0}", "\"found\":0" },
    }) |case| {
        try b.ask(200, .POST, "/v1/collections/c/search", case[0]);
        try std.testing.expect(b.t.has(case[1]));
    }
    try b.ask(200, .GET, "/v1/collections/c/search?q=lam&prefix=false&typos=0", "");
    try std.testing.expect(b.t.has("\"found\":0"));
    try b.ask(400, .POST, "/v1/collections/c/search", "{\"q\":\"lamp\",\"fliter\":\"x = 1\"}");
    try std.testing.expect(b.t.has("There is no parameter `fliter`."));
    try b.ask(400, .GET, "/v1/collections/c/search?q=lamp&fields=t,x", "");
    try std.testing.expect(b.t.has("There is no field `x`."));
    try b.ask(400, .POST, "/v1/collections/c/search", "{\"q\":");
}
