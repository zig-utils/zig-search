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
const whence = @import("whence.zig");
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
    /// By the Meilisearch API, a field that is new or is now used another way makes the index
    /// again. One of more documents than this is so after the request is answered, and what
    /// is written after it waits its turn: see `meilisearch.Queue`.
    rebuild_at_once: u64 = 10_000,
    /// Maximum number of queued write requests before returning 503 Busy.
    max_write_queue: usize = 1024,
    /// Optional CORS `Access-Control-Allow-Origin` policy: empty disables CORS, `"*"` allows
    /// any origin, or a comma-separated list of exact allowed origins.
    cors_origins: []const u8 = "",
    /// The addresses of the operator's own proxies, `127.0.0.1,10.0.0.0/8`, which are believed
    /// when they say who a request is from. See `whence.client`.
    trusted_proxies: []const u8 = "",
    /// Log search requests slower than this many milliseconds as structured JSON to stderr (0 = off).
    slow_query_ms: u64 = 0,
    /// Optional multi-writer Raft consensus configuration (disabled when `node_id == 0`).
    raft: search.raft.Config = .{},
};

pub const default_namespace = "default";
const state_name = "node.json";
const state_tmp = "node.json.tmp";
/// When each key was last used, by its id. Apart from the state, since it is this node's own
/// and nothing is lost with it.
const uses_name = "key-use.json";
const uses_tmp = "key-use.json.tmp";
/// How often it is written at most, in seconds.
const uses_every = 600;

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
    limits: whence.Limits = .{},
    /// Seconds since 1970; 0 when it was not used yet.
    last_used: std.atomic.Value(i64) = .init(0),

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

    /// Sets where the key may be used from.
    pub fn limit(self: *Key, limits: whence.Limits) !void {
        self.limits = try limits.dupe(self.arena.allocator());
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
    /// What there still is of a namespace, when it is dropped, for those at work in one of its
    /// collections. Every entry holds a count of it.
    pub const Life = struct {
        const SearchShard = struct { count: Counter = .init(0) };

        /// Searches that were answered. See `Call.countSearch`.
        search_shards: [Metrics.num_shards]SearchShard align(128) = @splat(.{}),
        refs: std.atomic.Value(u32) = .init(1),
        /// Set before the snapshots of a dropped namespace are taken away. Who makes one looks
        /// here after it is made: either it was there to be taken away, or its maker does it.
        dropped: std.atomic.Value(bool) = .init(false),

        pub fn retain(self: *Life) *Life {
            _ = self.refs.fetchAdd(1, .acq_rel);
            return self;
        }

        pub fn release(self: *Life, gpa: Allocator) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) gpa.destroy(self);
        }

        inline fn recordSearch(self: *Life, worker_id: usize) void {
            add(&self.search_shards[worker_id & (Metrics.num_shards - 1)].count, 1);
        }
    };

    name: []const u8,
    life: *Life,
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

    pub fn totalSearches(self: *const Namespace) u64 {
        var sum: u64 = 0;
        for (&self.life.search_shards) |*s| sum += s.count.load(.monotonic);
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
    /// That of its namespace.
    life: *Namespace.Life,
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
    /// On a clustered node: a write is kept that searches do not see yet. See `Node.raftFinish`.
    unsettled: std.atomic.Value(bool) = .init(false),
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
    /// for it. The same for tables of ids that writes left in memory. Costs two atomic loads
    /// (<1 ns) when there is neither.
    pub inline fn maybeTakeUpMerge(self: *Entry) void {
        if (!self.collection.hasReadyMerge() and !self.collection.hasIdleIds()) return;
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
        if (self.dropped.load(.acquire)) return;
        if (self.collection.hasReadyMerge()) {
            self.collection.log.commit(self.collection.options.sync) catch return;
            self.collection.takeUp(false) catch {};
        }
        if (self.collection.hasIdleIds()) self.collection.restIds();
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
        self.life.release(node.gpa);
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
    NotReplicated,
    NoLeader,
    Unconfirmed,
    NotApplied,
};

pub const Failure = struct { status: u16, code: []const u8, message: []const u8 };

pub fn failureOf(err: anyerror) Failure {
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
        error.NotReplicated => .{ .status = 501, .code = "not_replicated", .message = "This node is one of a cluster, and what is written by this API would not reach the others. Use the /v1 API, or a node by itself." },
        error.NoLeader => .{ .status = 503, .code = "no_leader", .message = "The cluster has no leader that can be reached just now. Nothing was written: try again." },
        error.LogFull => .{ .status = 503, .code = "busy", .message = "Too much is waiting to be applied. Nothing was written: try again later." },
        error.Unconfirmed => .{ .status = 503, .code = "unconfirmed", .message = "It is not known whether this was written: most of the cluster did not say so in time. It may still be. To write it again does no harm." },
        error.NotApplied => .{ .status = 500, .code = "not_applied", .message = "This node cannot do what the cluster's log says." },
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
        allowed_origins: []const u8 = "",
        allowed_ips: []const u8 = "",
    };
};

/// Who is asking, as far as the rest of a request needs it. Nothing here points into the node.
pub const Access = struct {
    root: bool,
    role: Role,
    namespace: []const u8,
    collections: []const u8,
    /// Where the key may be used from, as it holds for the keys it makes and sees too.
    limits: whence.Limits = .{},
};

const scoped_prefix = "zss_";
/// Where snapshots and dumps are, a directory for each namespace. No namespace has this name.
pub const snapshots_dir = ".snapshots";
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
/// How a request came to the node.
const Came = struct {
    /// See `Call.outside`.
    outside: bool = false,
    /// Who opened the connection, where that is known already: see `Call.clientIp`.
    peer: ?whence.Ip = null,

    fn peerOf(ctx: *const http.Ctx) ?whence.Ip {
        const stream = ctx.stream orelse return null;
        var address: std.c.sockaddr.in = undefined;
        var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getpeername(stream.fd, @ptrCast(&address), &len) != 0 or address.family != std.c.AF.INET) return null;
        return .v4(@bitCast(address.addr));
    }
};

const Job = struct {
    later: *http.server.Later,
    req: http.Request,
    came: Came = .{},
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
    /// Whether to write down when the keys were used.
    uses: bool = false,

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

    /// Asks for the times the keys were used to be written down.
    fn noteUses(self: *Chores) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.uses = true;
        self.changed.broadcast();
    }

    fn work(self: *Chores) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.uses) {
                self.uses = false;
                self.busy = true;
                self.mutex.unlock();
                const node: *Node = @alignCast(@fieldParentPtr("chores", self));
                node.saveUses();
                self.mutex.lock();
                self.busy = false;
                continue;
            }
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
        while (self.thread != null and (self.busy or self.uses or self.first[0] != null or self.first[1] != null)) self.changed.wait(&self.mutex);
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
    /// When `uses_name` was last asked for, in seconds since 1970.
    uses_saved: std.atomic.Value(i64) = .init(0),
    cache_used: Counter = .init(0),
    analytics_pending: Counter = .init(0),
    metrics: Metrics = .{},
    started_ns: u64,
    writers: Writers = .{},
    chores: Chores = .{},
    meili_queue: meilisearch.Queue = .{},
    raft_lock: Io.Mutex = .init,
    raft_apply_lock: Io.Mutex = .init,
    raft_node: search.raft.Node,
    raft_auth: []u8 = &.{},
    raft_stopping: std.atomic.Value(bool) = .init(false),
    raft_last_contact_ns: Counter = .init(0),
    raft_leader_since_ns: Counter = .init(0),
    raft_applied_durable: Counter = .init(0),
    raft_thread: ?std.Thread = null,
    raft_apply_thread: ?std.Thread = null,
    raft_links: std.ArrayList(*Link) = .empty,
    /// Each goes up when there is news: entries to send, a new commit index to tell of or to
    /// apply up to, and entries that were applied.
    raft_news: std.atomic.Value(u32) = .init(0),
    raft_beat: std.atomic.Value(u32) = .init(0),
    raft_commit: std.atomic.Value(u32) = .init(0),
    raft_done: std.atomic.Value(u32) = .init(0),
    /// Where how far the log was applied is kept. For the one that applies.
    raft_applied: ?search.raft.Applied = null,
    /// Why the next entry could not be applied, as `@intFromError`, or 0. See `raftBroken`.
    raft_stall: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(0),
    raft_retry_ns: u64 = 0,
    /// Set when this node has lost some of what it had, until it has been sent it again.
    raft_resync: std.atomic.Value(bool) = .init(false),
    /// `raft.resync` is on disk, and so this outlasts a stop. For the one that applies.
    raft_marked: bool = false,
    /// `node.json` is behind what was applied.
    raft_state_unsaved: bool = false,
    raft_said_unsaved: bool = false,
    /// Collections whose last write is kept and not yet shown to searches.
    raft_unsettled: std.atomic.Value(u32) = .init(0),
    raft_wait_lock: Io.Mutex = .init,
    raft_waiters: std.ArrayList(*Waiter) = .empty,
    /// The manifest of the shipment under `ship_dir`, or nothing.
    raft_ship_lock: Io.Mutex = .init,
    raft_ship: []const u8 = "",
    raft_ship_index: Counter = .init(0),
    raft_ship_used_ns: Counter = .init(0),
    raft_incoming_lock: Io.Mutex = .init,
    raft_incoming: ?Incoming = null,
    // Locks are taken in this order: `raft_ship_lock` or `raft_incoming_lock`,
    // `raft_apply_lock`, `lock`, an entry's writer, `raft_lock`, `raft_wait_lock`.
    aside_seq: Counter = .init(0),
    signers: typesense.Signers = .{},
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

        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        if (self.raft_node.enabled()) {
            try self.raftOpen(arena);
        } else if (search.raft.Node.isThere(io, dir)) {
            // What it took on by itself the others would never have.
            return error.ClusterNode;
        }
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
        if (bytes) |json| try self.loadState(arena, json);
        self.loadUses(arena);
        self.uses_saved.store(Io.Timestamp.now(io, .real).toSeconds(), .monotonic);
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
            errdefer {
                self.stopRaft();
                self.stopWriters(self.writers.threads);
                self.chores.stop();
                gpa.free(self.writers.threads);
                gpa.free(self.writers.active_lanes);
            }
            try self.raftOpened();
            self.applyRaftCommitted();
            self.raft_thread = try std.Thread.spawn(.{}, raftLoop, .{self});
            self.raft_apply_thread = try std.Thread.spawn(.{}, raftApplyLoop, .{self});
        } else meilisearch.Queue.goOn(self);
        return self;
    }

    fn stopRaft(self: *Node) void {
        self.raft_stopping.store(true, .release);
        for ([_]*std.atomic.Value(u32){ &self.raft_news, &self.raft_beat, &self.raft_commit, &self.raft_done }) |word| poke(word);
        for ([_]*?std.Thread{ &self.raft_thread, &self.raft_apply_thread }) |slot| {
            if (slot.*) |thread| thread.join();
            slot.* = null;
        }
    }

    /// Opens the namespaces, aliases and keys that `writeState` wrote. There are none yet.
    fn loadState(self: *Node, arena: Allocator, json: []const u8) !void {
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
            try key.limit(.{ .origins = from.allowed_origins, .ips = from.allowed_ips });
        }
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
        self.stopRaft();
        self.stopWriters(self.writers.threads);
        self.meili_queue.stop(self.gpa);
        self.chores.stop();
        typesense.flushAllAnalytics(self);
        self.saveUses();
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
        self.signers.deinit(gpa);
        if (self.raft_auth.len > 0) gpa.free(self.raft_auth);
        if (self.raft_applied) |*applied| applied.close();
        self.raftForgetIncoming();
        gpa.free(self.raft_ship);
        self.raft_waiters.deinit(gpa);
        self.raft_node.deinit();
    }

    pub fn freeKey(gpa: Allocator, key: *Key) void {
        var arena = key.arena;
        arena.deinit();
        gpa.destroy(key);
    }

    fn freeNamespace(self: *Node, namespace: *Namespace, drop: bool) void {
        const gpa = self.gpa;
        if (drop) namespace.life.dropped.store(true, .seq_cst);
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
        if (drop) self.meili_queue.forget(gpa, namespace.name);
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
        namespace.life.release(gpa);
        gpa.free(namespace.name);
        gpa.destroy(namespace);
    }

    /// Copies a collection to `path`, under the snapshots of its namespace. An earlier copy
    /// there stays until the new one is whole. The entry's writer is held.
    pub fn snapshot(self: *Node, arena: Allocator, entry: *Entry, path: []const u8) !search.snapshot.Info {
        const made = self.copyOut(arena, entry, path);
        if (!entry.life.dropped.load(.seq_cst)) return made;
        self.takeBack(path);
        return error.NotFound;
    }

    /// Takes a snapshot away whose namespace was dropped while it was made, with the
    /// directories above it that have nothing else in them.
    pub fn takeBack(self: *Node, path: []const u8) void {
        self.dir.deleteTree(self.io, path) catch {};
        var above = std.fs.path.dirname(path);
        while (above) |dir| : (above = std.fs.path.dirname(dir)) {
            if (std.mem.eql(u8, dir, snapshots_dir)) return;
            self.dir.deleteDir(self.io, dir) catch return;
        }
    }

    /// Moves the snapshots and dumps of a namespace out of the way, and says where they are to
    /// be deleted, which takes a while and is for when the lock is let go of. A node that
    /// stops before that does it when it starts. Null when there are none.
    fn setSnapshotsAside(self: *Node, arena: Allocator, name: []const u8) !?[]const u8 {
        const from = try std.fmt.allocPrint(arena, snapshots_dir ++ "/{s}", .{name});
        const to = try std.fmt.allocPrint(arena, ".drop-{s}-{d}", .{ name, self.aside_seq.fetchAdd(1, .monotonic) + 1 });
        self.dir.deleteTree(self.io, to) catch {};
        self.dir.rename(from, self.dir, to, self.io) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return to;
    }

    /// As `setSnapshotsAside`, for a name that is no namespace: what one that is gone may have
    /// left, dropped by a node that stopped too soon or that did not see to its snapshots.
    fn setLeftSnapshotsAside(self: *Node, arena: Allocator, name: []const u8) !?[]const u8 {
        if (!validName(name) or self.namespaces.contains(name)) return null;
        // On many drives they would be those of the other.
        var others = self.namespaces.keyIterator();
        while (others.next()) |other| if (clashes(name, other.*)) return null;
        return self.setSnapshotsAside(arena, name);
    }

    fn copyOut(self: *Node, arena: Allocator, entry: *Entry, path: []const u8) !search.snapshot.Info {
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
                if (std.mem.eql(u8, one.name, meilisearch.Queue.directory)) dir.deleteTree(self.io, one.name) catch {};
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
        const life = try gpa.create(Namespace.Life);
        errdefer gpa.destroy(life);
        life.* = .{};
        namespace.* = .{ .name = try gpa.dupe(u8, name), .life = life };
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
        self.setAside(entry) catch {};
        entry.dropped.store(true, .release);
        entry.release();
    }

    /// Moves the directory of an entry that is to be dropped, so that no start finds it.
    fn setAside(self: *Node, entry: *Entry) !void {
        if (entry.aside != null) return;
        const seq = self.aside_seq.fetchAdd(1, .monotonic) + 1;
        var buf: [256]u8 = undefined;
        const from = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ entry.namespace, entry.name });
        const to = try std.fmt.allocPrint(self.gpa, "{s}/.drop-{s}-{d}", .{ entry.namespace, entry.name, seq });
        errdefer self.gpa.free(to);
        try self.dir.rename(from, self.dir, to, self.io);
        entry.aside = to;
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
        entry.* = .{ .node = self, .namespace = kept_namespace, .life = namespace.life.retain(), .name = owned_name, .collection = collection, .name_box = .init(box) };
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
        try self.writeState(&res);
        try self.writeStateFile(res.body.items);
    }

    fn writeState(self: *Node, out: *http.Response) !void {
        var res = out.*;
        defer out.* = res;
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
            for ([_][]const u8{ "allowed_origins", "allowed_ips" }, [_][]const u8{ key.limits.origins, key.limits.ips }) |name, list| {
                if (list.len == 0) continue;
                try print(&res, ",\"{s}\":", .{name});
                try string(&res, list);
            }
            try text(&res, "}");
        }
        try text(&res, "]}\n");
    }

    fn writeStateFile(self: *Node, bytes: []const u8) !void {
        const io = self.io;
        {
            const file = try self.dir.createFile(io, state_tmp, .{ .permissions = if (comptime @import("builtin").os.tag != .windows) .fromMode(0o600) else .default_file });
            defer file.close(io);
            if (comptime @import("builtin").os.tag != .windows) {
                file.setPermissions(io, .fromMode(0o600)) catch {};
            }
            try file.writePositionalAll(io, bytes, 0);
            try search.power.syncFile(io, file);
        }
        try self.dir.rename(state_tmp, self.dir, state_name, io);
        if (self.dir.openFile(io, ".", .{})) |file| {
            defer file.close(io);
            search.power.syncFile(io, file) catch {};
        } else |_| {}
    }

    /// Notes that a key was used. The lock is held, shared or alone.
    fn used(self: *Node, key: *Key) void {
        const now = Io.Timestamp.now(self.io, .real).toSeconds();
        // Most often it was used this very second, and there is nothing to write.
        if (key.last_used.load(.monotonic) >= now) return;
        key.last_used.store(now, .monotonic);
        const saved = self.uses_saved.load(.monotonic);
        if (now - saved < uses_every) return;
        if (self.uses_saved.cmpxchgStrong(saved, now, .monotonic, .monotonic) == null) self.chores.noteUses();
    }

    /// Writes down when each key was used. What cannot be written is not worth a failure: the
    /// times are then those of the last start.
    fn saveUses(self: *Node) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        self.writeUses(scratch.allocator()) catch |err| std.log.warn("{s}: {s}", .{ uses_name, @errorName(err) });
    }

    fn writeUses(self: *Node, arena: Allocator) !void {
        var out: std.ArrayList(u8) = .empty;
        {
            self.lock.lockSharedUncancelable(self.io);
            defer self.lock.unlockShared(self.io);
            try out.append(arena, '{');
            var all = self.keys.valueIterator();
            while (all.next()) |slot| {
                const at = slot.*.last_used.load(.monotonic);
                if (at == 0) continue;
                try out.appendSlice(arena, if (out.items.len > 1) ",\n" else "\n");
                try appendJsonString(arena, &out, slot.*.id);
                try out.print(arena, ":{d}", .{at});
            }
            try out.appendSlice(arena, "}\n");
        }
        try self.dir.writeFile(self.io, .{ .sub_path = uses_tmp, .data = out.items });
        try self.dir.rename(uses_tmp, self.dir, uses_name, self.io);
    }

    fn loadUses(self: *Node, arena: Allocator) void {
        const bytes = self.dir.readFileAlloc(self.io, uses_name, arena, .unlimited) catch return;
        const saved = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return;
        if (saved != .object) return;
        var all = saved.object.iterator();
        while (all.next()) |one| {
            const key = self.keys_by_id.get(one.key_ptr.*) orelse continue;
            if (one.value_ptr.* == .integer) key.last_used.store(one.value_ptr.integer, .monotonic);
        }
    }

    pub fn handler(self: *Node) http.Handler {
        return .{ .context = self, .handle = handle };
    }

    /// For a port that others than the node's owner reach, when the owner has one of their
    /// own: what is for the owner alone is not to be had here, whoever asks. See
    /// `Call.outside`.
    pub fn outsideHandler(self: *Node) http.Handler {
        return .{ .context = self, .handle = handleOutside };
    }

    /// Whether a request changes something, and so may wait for a drive or for its turn.
    fn changes(req: *const http.Request) bool {
        // Taking in all that another node has may take a while; the rest must not wait its turn.
        if (std.mem.startsWith(u8, req.path, "/v1/raft/")) return std.mem.startsWith(u8, req.path, "/v1/raft/snapshot");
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
        self.take(ctx, req, res, .{});
    }

    fn handleOutside(context: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Node = @ptrCast(@alignCast(context));
        self.take(ctx, req, res, .{ .outside = true });
    }

    fn take(self: *Node, ctx: *http.Ctx, req: *const http.Request, res: *http.Response, came: Came) void {
        self.metrics.recordRequest(ctx.worker_id);
        if (self.writers.threads.len > 0 and changes(req)) {
            if (ctx.later()) |later| return self.handOver(later, req, .{ .outside = came.outside, .peer = came.peer orelse Came.peerOf(ctx) });
        }
        self.answer(ctx, req, res, came);
    }

    /// Leaves a request for the writers. Its body stays where the worker has it; the rest is
    /// copied, since that is gone when this returns.
    fn handOver(self: *Node, later: *http.server.Later, req: *const http.Request, came: Came) void {
        later.res.allow_origin = null;
        const job = copy(later, req) catch {
            later.res.status = 500;
            return later.finish();
        };
        job.came = came;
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
            self.answer(&ctx, &job.req, &later.res, job.came);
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

    fn answer(self: *Node, ctx: *http.Ctx, req: *const http.Request, res: *http.Response, came: Came) void {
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

        var call = Call{ .node = self, .ctx = ctx, .req = req, .res = res, .arena = res.gpa, .outside = came.outside, .peer = came.peer };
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
        return httpExchangeOpts(arena, addr, method, target, auth_value, namespace_header, content_type, body, timeout_ms, "");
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
        /// More header lines, each with its end.
        more: []const u8,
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
        try req_buf.appendSlice(arena, more);
        try req_buf.appendSlice(arena, "\r\n");
        try req_buf.appendSlice(arena, body);
        try stream.writeAll(req_buf.items);

        var raw: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (raw.items.len < 64 * 1024 * 1024) {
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
        const body_got = raw.items[head_end + 4 ..];
        // Half an answer is none.
        var lines = std.mem.splitSequence(u8, raw.items[0..head_end], "\r\n");
        while (lines.next()) |line| {
            const at = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..at], "Content-Length")) continue;
            const said = std.fmt.parseInt(usize, std.mem.trim(u8, line[at + 1 ..], " "), 10) catch return error.InvalidResponse;
            if (body_got.len < said) return error.InvalidResponse;
        }
        return .{ .status = status, .body = body_got };
    }

    /// Posts one message to a peer, with time enough for what is in it.
    fn raftPost(self: *Node, arena: Allocator, addr: http.Address, target: []const u8, content_type: []const u8, body: []const u8, least_ms: u32) ![]const u8 {
        const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.raft_auth});
        const timeout_ms: u32 = @intCast(@min(least_ms + body.len / 4000, 600_000));
        const resp = try httpExchange(arena, addr, "POST", target, auth, null, content_type, body, timeout_ms);
        return switch (resp.status) {
            200 => resp.body,
            401, 403 => error.PeerHasOtherKey,
            413 => error.PeerTakesLess,
            503 => error.PeerBusy,
            else => error.PeerRefused,
        };
    }

    fn poke(word: *std.atomic.Value(u32)) void {
        _ = word.fetchAdd(1, .acq_rel);
        http.io.wakeAtomic(word);
    }

    /// Why this node can neither lead nor go on applying the log, if it cannot.
    fn raftBroken(self: *const Node) ?anyerror {
        const stall = self.raft_stall.load(.acquire);
        if (stall != 0) return @errorFromInt(stall);
        if (self.raft_resync.load(.acquire)) return error.CorruptCollection;
        return null;
    }

    fn raftSay(event: []const u8, err: ?anyerror, index: u64) void {
        if (@import("builtin").is_test) return;
        std.debug.print("{{\"level\":\"error\",\"event\":\"{s}\",\"error\":\"{s}\",\"index\":{d}}}\n", .{ event, if (err) |e| @errorName(e) else "", index });
    }

    /// Calls elections, gives up leading when it has to, and keeps a sender for each peer.
    fn raftLoop(self: *Node) void {
        var seed_bytes: [8]u8 = undefined;
        self.io.randomSecure(&seed_bytes) catch {
            std.mem.writeInt(u64, &seed_bytes, http.io.monotonicNs() ^ (self.raft_node.node_id *% 0x9e3779b97f4a7c15), .little);
        };
        var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_bytes, .little));
        var cur_jitter_ms: u64 = 0;
        var last_jitter_term: u64 = std.math.maxInt(u64);
        while (!self.raft_stopping.load(.acquire)) {
            const now = http.io.monotonicNs();
            const broken = self.raftBroken() != null;
            var role: search.raft.Role = .follower;
            var term: u64 = 0;
            var election_ms: u64 = 300;
            {
                self.raft_lock.lockUncancelable(self.io);
                defer self.raft_lock.unlock(self.io);
                term = self.raft_node.current_term;
                election_ms = @max(@as(u64, 60), self.raft_node.election_timeout_ms);
                if (self.raft_node.role == .leader and self.raft_node.quorumSize() > 1) {
                    // One that cannot apply what it is given lets another lead.
                    if (broken) self.raft_node.stepDownForTransfer();
                    // CheckQuorum: a leader that has not heard from a quorum within 2*election_ms (after a grace window) steps down.
                    const lease_ns = election_ms * 2 * std.time.ns_per_ms;
                    if (now -| self.raft_leader_since_ns.load(.monotonic) > lease_ns) _ = self.raft_node.checkQuorum(now, lease_ns);
                }
                role = self.raft_node.role;
            }
            self.raftTendLinks();
            if (role != .leader and !broken) {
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
            http.io.sleepMs(20);
        }
        for (self.raft_links.items) |link| {
            link.thread.join();
            self.gpa.destroy(link);
        }
        self.raft_links.deinit(self.gpa);
        self.raft_links = .empty;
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
                if (p.id == self.raft_node.node_id or p.is_learner) continue;
                if (parsePeerUrl(p.url)) |addr| {
                    targets.append(a, .{ .id = p.id, .addr = addr }) catch continue;
                }
            }
        }

        // Phase 1: Pre-Vote probe (never increments cluster terms when partitioned).
        const pv_body = std.fmt.allocPrint(a, "{{\"term\":{d},\"candidate_id\":{d},\"last_log_index\":{d},\"last_log_term\":{d},\"pre_vote\":true}}", .{
            pre_vote.term, pre_vote.candidate_id, pre_vote.last_log_index, pre_vote.last_log_term,
        }) catch return;
        const VoteJson = struct { term: u64, vote_granted: bool };
        var pre_grants: usize = 1;
        for (targets.items) |t| {
            if (self.raft_stopping.load(.acquire)) return;
            const answer_body = self.raftPost(a, t.addr, "/v1/raft/vote", "application/json", pv_body, 250) catch continue;
            const parsed = std.json.parseFromSliceLeaky(VoteJson, a, answer_body, .{ .ignore_unknown_fields = true }) catch continue;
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
            self.raft_node.save(self.io, self.dir) catch |err| {
                // Its own vote is a vote: one it may forget is not asked on.
                self.raft_node.stepDownForTransfer();
                return raftSay("raft_not_saved", err, 0);
            };
            // The only one with a vote.
            if (self.raft_node.role == .leader) return self.raftLeads();
        }
        const rv_body = std.fmt.allocPrint(a, "{{\"term\":{d},\"candidate_id\":{d},\"last_log_index\":{d},\"last_log_term\":{d},\"pre_vote\":false}}", .{
            req_vote.term, req_vote.candidate_id, req_vote.last_log_index, req_vote.last_log_term,
        }) catch return;
        for (targets.items) |t| {
            if (self.raft_stopping.load(.acquire)) return;
            const answer_body = self.raftPost(a, t.addr, "/v1/raft/vote", "application/json", rv_body, 250) catch continue;
            const parsed = std.json.parseFromSliceLeaky(VoteJson, a, answer_body, .{ .ignore_unknown_fields = true }) catch continue;
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            if (!self.raft_node.handleVoteReply(t.id, .{ .term = parsed.term, .vote_granted = parsed.vote_granted })) continue;
            return self.raftLeads();
        }
    }

    /// Begins to lead. The lock is held.
    fn raftLeads(self: *Node) void {
        self.raft_leader_since_ns.store(http.io.monotonicNs(), .monotonic);
        // Raft Section 5.4.2: append a no-op entry in the new term so prior-term entries commit promptly.
        self.raftAppendLocked(.noop, "", "", "") catch |err| {
            self.raft_node.stepDownForTransfer();
            return raftSay("raft_not_saved", err, 0);
        };
        poke(&self.raft_beat);
    }

    /// Whether there is no other node, and so none that could send this one what it lost.
    fn raftAlone(self: *Node) bool {
        self.raft_lock.lockUncancelable(self.io);
        defer self.raft_lock.unlock(self.io);
        return self.raft_node.remotePeerCount() == 0;
    }

    /// Adds an entry to the leader's log and to its disk, or to neither. The lock is held.
    fn raftAppendLocked(self: *Node, kind: search.raft.CommandKind, ns_name: []const u8, col_name: []const u8, payload: []const u8) !void {
        const index = try self.raft_node.propose(kind, ns_name, col_name, payload);
        self.raft_node.save(self.io, self.dir) catch |err| {
            self.raft_node.takeBack(index);
            return err;
        };
        poke(&self.raft_news);
        if (self.raft_node.commit_index >= index) poke(&self.raft_commit);
    }

    // -- One thread sends a peer the log and another tells it that there is a leader, so that a
    // large write on its way to a slow peer does not look like a leader that is gone, and a
    // peer that does not answer holds up no other.

    const Link = struct { node: *Node, peer: u64, beats: bool, thread: std.Thread = undefined, gone: std.atomic.Value(bool) = .init(false) };

    /// Starts the threads of peers that have none, and clears away those of peers that are gone.
    fn raftTendLinks(self: *Node) void {
        var i: usize = 0;
        while (i < self.raft_links.items.len) {
            const link = self.raft_links.items[i];
            if (!link.gone.load(.acquire)) {
                i += 1;
                continue;
            }
            link.thread.join();
            self.gpa.destroy(link);
            _ = self.raft_links.swapRemove(i);
        }
        var ids: [64]u64 = undefined;
        var count: usize = 0;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            for (self.raft_node.peers.items) |p| {
                if (p.id == self.raft_node.node_id or count == ids.len) continue;
                ids[count] = p.id;
                count += 1;
            }
        }
        for (ids[0..count]) |id| for ([_]bool{ false, true }) |beats| {
            const there = for (self.raft_links.items) |link| {
                if (link.peer == id and link.beats == beats) break true;
            } else false;
            if (there) continue;
            self.raft_links.ensureUnusedCapacity(self.gpa, 1) catch return;
            const link = self.gpa.create(Link) catch return;
            link.* = .{ .node = self, .peer = id, .beats = beats };
            link.thread = std.Thread.spawn(.{}, raftLink, .{link}) catch {
                self.gpa.destroy(link);
                return;
            };
            self.raft_links.appendAssumeCapacity(link);
        };
    }

    const Sent = enum { more, idle, failed, gone };

    fn raftLink(link: *Link) void {
        defer link.gone.store(true, .release);
        const self = link.node;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const word = if (link.beats) &self.raft_beat else &self.raft_news;
        while (!self.raft_stopping.load(.acquire)) {
            _ = scratch.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
            const seen = word.load(.acquire);
            const sent = if (link.beats) self.raftSendBeat(scratch.allocator(), link.peer) else self.raftSendLog(scratch.allocator(), link.peer);
            switch (sent) {
                .gone => return,
                .more => {},
                .idle => http.io.waitAtomic(word, seen, .fromNowMs(if (link.beats) @max(20, self.raft_node.heartbeat_interval_ms) else 250)),
                .failed => http.io.sleepMs(if (link.beats) 50 else 100),
            }
        }
    }

    fn raftTrouble(self: *Node, id: u64, err: anyerror) Sent {
        self.raft_lock.lockUncancelable(self.io);
        defer self.raft_lock.unlock(self.io);
        const p = self.raft_node.peer(id) orelse return .gone;
        // Said once, and not again until it is something else.
        if ((p.trouble == null or p.trouble.? != err) and err != error.ConnectionRefused and err != error.ConnectionTimedOut) raftSay("raft_peer_failed", err, id);
        p.trouble = err;
        return .failed;
    }

    const AppendJson = struct { term: u64, success: bool, match_index: u64 = 0, conflict_index: u64 = 0, applied: u64 = 0, resync: bool = false };

    /// Takes in what a peer answered to something sent at `sent_ns`.
    fn raftHeard(self: *Node, id: u64, beat: bool, sent_ns: u64, json: AppendJson) void {
        const reply = search.raft.AppendEntriesReply{
            .term = json.term,
            .success = json.success,
            .match_index = json.match_index,
            .conflict_index = json.conflict_index,
            .applied = json.applied,
            .resync = json.resync,
        };
        self.raft_lock.lockUncancelable(self.io);
        defer self.raft_lock.unlock(self.io);
        const before = self.raft_node.commit_index;
        self.raft_node.recordPeerAck(id, sent_ns);
        if (beat) self.raft_node.handleHeartbeatReply(id, reply) else self.raft_node.handleAppendReply(id, reply);
        if (!beat) if (self.raft_node.peer(id)) |p| {
            p.trouble = null;
        };
        if (reply.term > self.raft_node.store.term) self.raft_node.save(self.io, self.dir) catch |err| raftSay("raft_not_saved", err, 0);
        if (beat and (reply.resync or !reply.success)) poke(&self.raft_news);
        if (self.raft_node.commit_index > before) {
            poke(&self.raft_commit);
            poke(&self.raft_beat);
        }
    }

    fn raftSendBeat(self: *Node, a: Allocator, id: u64) Sent {
        var addr: http.Address = undefined;
        var body: []const u8 = undefined;
        var wait_ms: u32 = 0;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            const p = self.raft_node.peer(id) orelse return .gone;
            const args = self.raft_node.buildHeartbeat(id) orelse return .idle;
            addr = parsePeerUrl(p.url) orelse return .idle;
            body = search.raft.encodeAppend(a, args) catch return .failed;
            wait_ms = @max(250, self.raft_node.election_timeout_ms);
        }
        const sent_ns = http.io.monotonicNs();
        const got = self.raftPost(a, addr, "/v1/raft/append", octets, body, wait_ms) catch return .failed;
        const json = std.json.parseFromSliceLeaky(AppendJson, a, got, .{ .ignore_unknown_fields = true }) catch return .failed;
        self.raftHeard(id, true, sent_ns, json);
        return .idle;
    }

    const octets = "application/octet-stream";

    fn raftSendLog(self: *Node, a: Allocator, id: u64) Sent {
        var addr: http.Address = undefined;
        var body: []const u8 = "";
        var term: u64 = 0;
        var all_from: ?u64 = null;
        {
            self.raft_lock.lockUncancelable(self.io);
            defer self.raft_lock.unlock(self.io);
            const node = &self.raft_node;
            const p = node.peer(id) orelse return .gone;
            if (node.role != .leader) return .idle;
            addr = parsePeerUrl(p.url) orelse {
                p.trouble = error.InvalidPeerUrl;
                return .idle;
            };
            term = node.current_term;
            if (node.needsSnapshot(id)) {
                // Nothing is got ready for a peer that is not there: the log is kept from the
                // shipment on, and would grow for as long as it is away.
                if (p.last_ack_ns == 0 or http.io.monotonicNs() -| p.last_ack_ns > 2 * std.time.ns_per_s) return .failed;
                all_from = @max(node.base_index, if (p.resync) p.applied else 0);
            } else {
                if (p.match_index == node.lastLogIndex()) return .idle;
                var args = node.buildAppendEntries(id) catch return .idle;
                args.entries = search.raft.Node.oneMessage(args.entries, 64, 1024 * 1024);
                body = search.raft.encodeAppend(a, args) catch return .failed;
            }
        }
        if (all_from) |at_least| {
            self.raftShip(a, addr, id, term, at_least) catch |err| return self.raftTrouble(id, err);
            return .more;
        }
        const sent_ns = http.io.monotonicNs();
        const got = self.raftPost(a, addr, "/v1/raft/append", octets, body, 2000) catch |err| return self.raftTrouble(id, err);
        const json = std.json.parseFromSliceLeaky(AppendJson, a, got, .{ .ignore_unknown_fields = true }) catch |err| return self.raftTrouble(id, err);
        self.raftHeard(id, false, sent_ns, json);
        return .more;
    }

    // -- A peer that is further behind than the log reaches, or that has lost what it had, is
    // sent the files of every collection as they were after one entry, and what `node.json`
    // said then. It puts them together aside, and takes them up when it has all of them.

    const ship_dir = ".raft-snapshot";
    const incoming_dir = ".raft-incoming";
    const incoming_part = incoming_dir ++ "/manifest.part";
    const incoming_whole = incoming_dir ++ "/manifest.json";
    const resync_name = "raft.resync";
    const ship_part = 4 * 1024 * 1024;
    const ship_kept_ns = 60 * std.time.ns_per_s;

    const ShippedFile = struct { path: []const u8, size: u64, sha256: []const u8 };
    const Shipment = struct { index: u64, term: u64, state: []const u8, files: []const ShippedFile };
    const ShipJson = struct { term: u64, success: bool, done: bool = false, match_index: u64 = 0 };

    /// The manifest of a shipment that holds at least the entry at `at_least`: the last one
    /// made, or a new one.
    fn raftShipment(self: *Node, a: Allocator, at_least: u64) ![]const u8 {
        const io = self.io;
        self.raft_ship_lock.lockUncancelable(io);
        defer self.raft_ship_lock.unlock(io);
        if (self.raft_ship.len > 0 and self.raft_ship_index.load(.acquire) >= at_least) return a.dupe(u8, self.raft_ship);
        self.raftUnship();

        var state: http.Response = .{ .gpa = a };
        var files: std.ArrayList(ShippedFile) = .empty;
        var made = Shipment{ .index = 0, .term = 0, .state = "", .files = &.{} };
        {
            // Nothing is applied meanwhile: what is taken is the state after one entry.
            self.raft_apply_lock.lockUncancelable(io);
            defer self.raft_apply_lock.unlock(io);
            if (self.raftBroken()) |err| return err;
            {
                self.raft_lock.lockUncancelable(io);
                defer self.raft_lock.unlock(io);
                made.index = self.raft_node.last_applied;
                made.term = self.raft_node.termAt(made.index) orelse return error.NotAppliedYet;
            }
            if (made.index < at_least) return error.NotAppliedYet;
            var entries: std.ArrayList(*Entry) = .empty;
            defer for (entries.items) |entry| entry.release();
            {
                self.lock.lockSharedUncancelable(io);
                defer self.lock.unlockShared(io);
                try self.writeState(&state);
                var all = self.namespaces.valueIterator();
                while (all.next()) |ns| {
                    if (ns.*.damaged.count() > 0) return error.Unavailable;
                    var each = ns.*.collections.valueIterator();
                    while (each.next()) |slot| {
                        try entries.append(a, slot.*);
                        _ = slot.*.refs.fetchAdd(1, .acq_rel);
                    }
                }
            }
            for (entries.items) |entry| {
                entry.writer.lockUncancelable(io);
                defer entry.writer.unlock(io);
                const under = try std.fmt.allocPrint(a, "{s}/{s}", .{ entry.namespace, entry.name });
                const names = try search.snapshot.capture(a, io, &entry.collection, self.dir, try std.fmt.allocPrint(a, ship_dir ++ "/{s}", .{under}));
                for (names) |name| try files.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ under, name }), .size = 0, .sha256 = "" });
            }
            // From now on the log is kept from here.
            self.raft_ship_used_ns.store(http.io.monotonicNs(), .monotonic);
            self.raft_ship_index.store(made.index, .release);
        }
        errdefer self.raftUnship();
        for (files.items) |*file| {
            if (self.raft_stopping.load(.acquire)) return error.Stopping;
            const hash = try search.snapshot.hashFile(io, self.dir, try std.fmt.allocPrint(a, ship_dir ++ "/{s}", .{file.path}));
            file.size = hash.size;
            file.sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash.sha256, .lower));
        }
        made.state = state.body.items;
        made.files = files.items;
        const manifest = try std.json.Stringify.valueAlloc(a, made, .{});
        self.raft_ship = try self.gpa.dupe(u8, manifest);
        return manifest;
    }

    /// Lets go of the shipment. Its lock is held.
    fn raftUnship(self: *Node) void {
        self.gpa.free(self.raft_ship);
        self.raft_ship = "";
        self.raft_ship_index.store(0, .release);
        self.dir.deleteTree(self.io, ship_dir) catch {};
    }

    fn raftShip(self: *Node, a: Allocator, addr: http.Address, id: u64, term: u64, at_least: u64) !void {
        const manifest = try self.raftShipment(a, at_least);
        const ship = try std.json.parseFromSliceLeaky(Shipment, a, manifest, .{});
        const who = try std.fmt.allocPrint(a, "term={d}&leader={d}&index={d}", .{ term, self.raft_node.node_id, ship.index });
        const has_it = self.raftShipPost(a, addr, id, try std.fmt.allocPrint(a, "/v1/raft/snapshot?{s}", .{who}), manifest, 30_000) catch |err| {
            // Not kept for one that is gone.
            if (err == error.ConnectionRefused or err == error.ConnectionTimedOut) self.raft_ship_used_ns.store(0, .monotonic);
            return err;
        };
        if (has_it) return;

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const buf = try a.alloc(u8, ship_part);
        for (ship.files, 0..) |one, number| {
            const file = try self.dir.openFile(self.io, try std.fmt.allocPrint(a, ship_dir ++ "/{s}", .{one.path}), .{});
            defer file.close(self.io);
            var offset: u64 = 0;
            while (true) {
                _ = scratch.reset(.retain_capacity);
                const n = try file.readPositionalAll(self.io, buf[0..@intCast(@min(buf.len, one.size - offset))], offset);
                const target = try std.fmt.allocPrint(scratch.allocator(), "/v1/raft/snapshot-part?{s}&file={d}&offset={d}", .{ who, number, offset });
                _ = try self.raftShipPost(scratch.allocator(), addr, id, target, buf[0..n], 30_000);
                offset += n;
                if (offset >= one.size) break;
                if (n == 0) return error.EndOfStream;
            }
        }
        if (!try self.raftShipPost(a, addr, id, try std.fmt.allocPrint(a, "/v1/raft/snapshot-done?{s}", .{who}), "", 60_000)) return error.PeerRefused;
    }

    /// Whether the peer now has what the shipment holds.
    fn raftShipPost(self: *Node, a: Allocator, addr: http.Address, id: u64, target: []const u8, body: []const u8, wait_ms: u32) !bool {
        if (self.raft_stopping.load(.acquire)) return error.Stopping;
        const sent_ns = http.io.monotonicNs();
        const got = try self.raftPost(a, addr, target, octets, body, wait_ms);
        self.raft_ship_used_ns.store(http.io.monotonicNs(), .monotonic);
        const json = try std.json.parseFromSliceLeaky(ShipJson, a, got, .{ .ignore_unknown_fields = true });
        self.raft_lock.lockUncancelable(self.io);
        defer self.raft_lock.unlock(self.io);
        self.raft_node.recordPeerAck(id, sent_ns);
        if (json.done or json.term > self.raft_node.current_term) {
            self.raft_node.handleSnapshotReply(id, .{ .term = json.term, .success = json.success, .match_index = json.match_index });
            if (self.raft_node.peer(id)) |p| p.trouble = null;
            try self.raft_node.save(self.io, self.dir);
        }
        if (self.raft_node.role != .leader) return error.NotLeader;
        if (!json.success) return error.PeerRefused;
        return json.done;
    }

    /// What of a shipment has come in.
    const Incoming = struct {
        arena: std.heap.ArenaAllocator,
        ship: Shipment,
        whole: []bool,
    };

    fn raftForgetIncoming(self: *Node) void {
        if (self.raft_incoming) |*incoming| incoming.arena.deinit();
        self.raft_incoming = null;
    }

    fn shippedPath(path: []const u8) bool {
        var parts = std.mem.splitScalar(u8, path, '/');
        for (0..2) |_| if (!validName(parts.next() orelse return false)) return false;
        const name = parts.next() orelse return false;
        if (parts.next() != null) return false;
        return Call.isReplicationFile(name) or std.mem.eql(u8, name, "typesense.json") or std.mem.eql(u8, name, "meilisearch.json");
    }

    /// Makes ready for a shipment. True when there is nothing in it that is not here.
    fn raftOffered(self: *Node, manifest: []const u8, index: u64) !bool {
        self.raftForgetIncoming();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const ship = std.json.parseFromSliceLeaky(Shipment, a, try a.dupe(u8, manifest), .{}) catch return error.InvalidBody;
        if (ship.index != index) return error.InvalidParameter;
        if (!self.raft_resync.load(.acquire) and self.raft_applied_durable.load(.acquire) >= index) {
            arena.deinit();
            return true;
        }
        for (ship.files) |file| if (!shippedPath(file.path) or file.sha256.len != 64) return error.InvalidBody;
        try self.dir.deleteTree(self.io, incoming_dir);
        for (ship.files) |file| try self.dir.createDirPath(self.io, try std.fmt.allocPrint(a, incoming_dir ++ "/{s}", .{std.fs.path.dirname(file.path).?}));
        try self.dir.createDirPath(self.io, incoming_dir);
        {
            // It has the hashes of the keys in it.
            const file = try search.raft.createPrivate(self.io, self.dir, incoming_part);
            defer file.close(self.io);
            try file.writePositionalAll(self.io, manifest, 0);
            try search.power.syncFile(self.io, file);
        }
        const whole = try a.alloc(bool, ship.files.len);
        @memset(whole, false);
        self.raft_incoming = .{ .arena = arena, .ship = ship, .whole = whole };
        return false;
    }

    fn raftTakePart(self: *Node, index: u64, number: usize, offset: u64, bytes: []const u8) !void {
        const incoming = if (self.raft_incoming) |*it| it else return error.NotFound;
        if (incoming.ship.index != index or number >= incoming.ship.files.len) return error.NotFound;
        const one = incoming.ship.files[number];
        if (offset > one.size or bytes.len > one.size - offset) return error.InvalidParameter;
        var buf: [320]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, incoming_dir ++ "/{s}", .{one.path});
        const file = try self.dir.createFile(self.io, path, .{ .read = true, .truncate = offset == 0 });
        defer file.close(self.io);
        try file.writePositionalAll(self.io, bytes, offset);
        if (offset + bytes.len < one.size) return;
        try search.power.syncFile(self.io, file);
        const hash = try search.snapshot.hashFile(self.io, self.dir, path);
        if (hash.size != one.size or !std.mem.eql(u8, &std.fmt.bytesToHex(hash.sha256, .lower), one.sha256)) return error.InvalidBody;
        incoming.whole[number] = true;
    }

    /// Takes up a shipment that has come in whole, in the place of all this node had.
    fn raftTakeUp(self: *Node, index: u64) !void {
        const io = self.io;
        const incoming = if (self.raft_incoming) |*it| it else return error.NotFound;
        if (incoming.ship.index != index) return error.NotFound;
        for (incoming.whole) |whole| if (!whole) return error.NotFound;
        defer self.raftForgetIncoming();
        const a = incoming.arena.allocator();
        const ship = incoming.ship;

        self.raft_apply_lock.lockUncancelable(io);
        defer self.raft_apply_lock.unlock(io);
        // Until it is done nothing is applied, and a node that is stopped in the middle goes
        // on with it when it starts: once the manifest has this name, all of it is there. The
        // manifest goes when another shipment comes, so there has to be a mark besides it
        // before anything here is taken away.
        try self.raftMark();
        self.raft_resync.store(true, .release);
        try self.dir.rename(incoming_part, self.dir, incoming_whole, io);
        self.syncPath(incoming_dir);
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            var names: std.ArrayList([]const u8) = .empty;
            var all = self.namespaces.keyIterator();
            while (all.next()) |name| try names.append(a, try a.dupe(u8, name.*));
            var hashes: std.ArrayList([32]u8) = .empty;
            var each = self.keys.keyIterator();
            while (each.next()) |hash| try hashes.append(a, hash.*);
            for (hashes.items) |hash| self.removeKey(hash);
            for (names.items) |name| self.freeNamespace(self.namespaces.fetchRemove(name).?.value, true);
            try self.raftPlace(a, ship, names.items);
            try self.loadState(a, ship.state);
            // Those dropped while this node was away.
            for (names.items) |name| {
                const left = (self.setLeftSnapshotsAside(a, name) catch null) orelse continue;
                self.dir.deleteTree(io, left) catch {};
            }
            var there = self.namespaces.valueIterator();
            while (there.next()) |ns| if (ns.*.damaged.count() > 0) return error.CorruptCollection;
        }
        {
            self.raft_lock.lockUncancelable(io);
            defer self.raft_lock.unlock(io);
            self.raft_node.adoptSnapshot(ship.index, ship.term);
            // It may have been further, and lost what it had.
            self.raft_node.last_applied = ship.index;
            try self.raft_node.save(io, self.dir);
        }
        try self.raft_applied.?.reset(ship.index);
        self.raft_applied_durable.store(ship.index, .release);
        self.raft_state_unsaved = false;
        self.dir.deleteFile(io, incoming_whole) catch {};
        self.raftUnmark();
        search.power.syncDir(io, self.dir);
        self.dir.deleteTree(io, incoming_dir) catch {};
        self.raft_stall.store(0, .release);
        self.raft_unsettled.store(0, .release);
        self.raft_resync.store(false, .release);
        self.raftResolve(ship.index, null, .lost);
        poke(&self.raft_commit);
    }

    /// Puts the files of a shipment where they belong, and nothing else is left there. What
    /// came in stays as it is, so that this can be done again.
    fn raftPlace(self: *Node, a: Allocator, ship: Shipment, before: []const []const u8) !void {
        const io = self.io;
        for (before) |name| try self.dir.deleteTree(io, name);
        const saved = std.json.parseFromSliceLeaky(Saved, a, ship.state, .{ .ignore_unknown_fields = true }) catch return error.InvalidBody;
        for (saved.namespaces) |ns| {
            if (!validName(ns.name)) return error.InvalidBody;
            try self.dir.deleteTree(io, ns.name);
            try self.dir.createDirPath(io, ns.name);
        }
        for (ship.files) |file| {
            const from = try std.fmt.allocPrint(a, incoming_dir ++ "/{s}", .{file.path});
            const under = std.fs.path.dirname(file.path).?;
            try self.dir.createDirPath(io, under);
            // What is never written again can be the same file; the rest must be its own.
            if (std.mem.endsWith(u8, file.path, ".zseg") or std.mem.endsWith(u8, file.path, ".ids"))
                try search.snapshot.linkOrCopy(io, self.dir, from, self.dir, file.path, true)
            else
                _ = try search.snapshot.copyFile(io, self.dir, from, self.dir, file.path, true);
        }
        for (ship.files) |file| if (std.mem.endsWith(u8, file.path, "/MANIFEST")) self.syncPath(std.fs.path.dirname(file.path).?);
        for (saved.namespaces) |ns| self.syncPath(ns.name);
        try self.writeStateFile(ship.state);
    }

    fn syncPath(self: *Node, path: []const u8) void {
        var dir = self.dir.openDir(self.io, path, .{}) catch return;
        defer dir.close(self.io);
        search.power.syncDir(self.io, dir);
    }

    /// Notes that this node has lost some of what it had, for as long as it takes to be sent
    /// all of it again, and over restarts: if that cannot be written down now, it is tried
    /// again by `applyRaftCommitted`.
    fn raftNeedAll(self: *Node) void {
        // By itself it goes on with what is left, as a node of no cluster does.
        if (self.raftAlone()) return;
        self.raft_resync.store(true, .release);
        self.raftMark() catch |err| raftSay("raft_resync_not_noted", err, 0);
    }

    /// Writes down that what is here is not to be relied on.
    fn raftMark(self: *Node) !void {
        if (self.raft_marked) return;
        const file = try self.dir.createFile(self.io, resync_name, .{});
        defer file.close(self.io);
        try search.power.syncFile(self.io, file);
        search.power.syncDir(self.io, self.dir);
        self.raft_marked = true;
    }

    /// The other way about. If the file stays, all is sent once more after a restart.
    fn raftUnmark(self: *Node) void {
        self.raft_marked = false;
        self.dir.deleteFile(self.io, resync_name) catch {};
    }

    /// Reads what this node kept of the cluster, before anything else of it is read.
    fn raftOpen(self: *Node, a: Allocator) !void {
        const io = self.io;
        const node = &self.raft_node;
        try node.load(io, self.dir);
        if (node.cut_bytes > 0) raftSay("raft_log_cut", null, node.lastLogIndex());
        self.dir.deleteTree(io, ship_dir) catch {};
        switch (node.found) {
            // What there is of `raft.applied` is seen to when it is known that this is a new node.
            .nothing => return,
            .legacy => {
                raftSay("raft_state_of_earlier_version", null, node.lastLogIndex());
                self.raft_applied = try search.raft.Applied.create(io, self.dir, node.base_index);
                try node.save(io, self.dir);
            },
            .state => self.raft_applied = try search.raft.Applied.open(io, self.dir) orelse return error.CorruptRaftState,
        }
        self.dir.deleteFile(io, search.raft.legacy_name) catch {};
        if (self.dir.readFileAlloc(io, incoming_whole, a, .unlimited)) |manifest| {
            const ship = std.json.parseFromSliceLeaky(Shipment, a, manifest, .{}) catch return error.CorruptRaftState;
            if (ship.index >= node.base_index) {
                const before: []const u8 = self.dir.readFileAlloc(io, state_name, a, .unlimited) catch "{}";
                const saved = std.json.parseFromSliceLeaky(Saved, a, before, .{ .ignore_unknown_fields = true }) catch return error.CorruptNode;
                var names: std.ArrayList([]const u8) = .empty;
                for (saved.namespaces) |ns| if (validName(ns.name)) try names.append(a, ns.name);
                try self.raftPlace(a, ship, names.items);
                node.adoptSnapshot(ship.index, ship.term);
                try node.save(io, self.dir);
                try self.raft_applied.?.reset(ship.index);
                self.raftUnmark();
            }
            self.dir.deleteFile(io, incoming_whole) catch {};
            search.power.syncDir(io, self.dir);
        } else |err| if (err != error.FileNotFound) return err;
        self.dir.deleteTree(io, incoming_dir) catch {};

        const applied = self.raft_applied.?.index;
        if (applied < node.base_index or applied > node.lastLogIndex()) return error.CorruptRaftState;
        node.last_applied = applied;
        node.commit_index = @max(node.commit_index, applied);
        self.raft_applied_durable.store(applied, .release);
        if (self.dir.access(io, resync_name, .{})) |_| {
            self.raft_marked = true;
            self.raft_resync.store(true, .release);
        } else |err| if (err != error.FileNotFound) return err;
    }

    /// Goes on from `raftOpen` when the collections are open.
    fn raftOpened(self: *Node) !void {
        var damaged = false;
        var empty = self.keys.count() == 0;
        var all = self.namespaces.valueIterator();
        while (all.next()) |slot| {
            const ns = slot.*;
            if (ns.damaged.count() > 0) damaged = true;
            if (ns.collections.count() + ns.damaged.count() + ns.aliases.count() > 0 or ns.extras != null) empty = false;
            if (!std.mem.eql(u8, ns.name, default_namespace) or ns.max_collections + ns.max_documents + ns.searches_per_second > 0) empty = false;
            // Whole records are kept after damage to a log, and those in it are lost.
            var each = ns.collections.valueIterator();
            while (each.next()) |entry| if (entry.*.collection.log_damage > 0) {
                damaged = true;
            };
        }
        if (self.raft_node.found == .nothing) {
            // The other nodes know nothing of it, and would never be told.
            if (!empty) return error.NotEmptyForCluster;
            self.raft_applied = try search.raft.Applied.create(self.io, self.dir, 0);
            try self.raft_node.save(self.io, self.dir);
        }
        if (damaged) self.raftNeedAll();
    }

    // -- Applying the log --

    /// What came of a write that was replicated: the same on every node.
    pub const Outcome = struct {
        /// Why it was not done, when it was refused.
        err: ?anyerror = null,
        detail: ?[]const u8 = null,
        /// There was none of that name before.
        made: bool = false,
        put: u64 = 0,
        failed: u64 = 0,
        refused: u64 = 0,
        notes: []const u8 = "",
        mistyped: []const u8 = "",
        /// It is done and kept, and searches of this node do not see it yet, for this reason.
        trouble: ?anyerror = null,
    };

    /// Someone who waits to hear what came of an entry.
    const Waiter = struct {
        index: u64,
        term: u64,
        arena: Allocator,
        state: State = .waiting,

        const State = union(enum) {
            waiting,
            done: Outcome,
            /// This node could not do it. It goes on trying.
            stuck: anyerror,
            /// Another entry took its place, or it is not known.
            lost,
        };
    };

    /// Tells who waits for the entry at `index`. With no term, for that or an earlier one.
    fn raftResolve(self: *Node, index: u64, term: ?u64, state: Waiter.State) void {
        {
            self.raft_wait_lock.lockUncancelable(self.io);
            defer self.raft_wait_lock.unlock(self.io);
            for (self.raft_waiters.items) |waiter| {
                if (if (term == null) waiter.index > index else waiter.index != index) continue;
                if (waiter.state == .done) continue;
                waiter.state = if (term != null and waiter.term != term.?) .lost else state;
                switch (waiter.state) {
                    .done => |*outcome| {
                        outcome.notes = waiter.arena.dupe(u8, outcome.notes) catch "";
                        outcome.mistyped = waiter.arena.dupe(u8, outcome.mistyped) catch "";
                        if (outcome.detail) |detail| outcome.detail = waiter.arena.dupe(u8, detail) catch null;
                    },
                    else => {},
                }
            }
        }
        poke(&self.raft_done);
    }

    /// Waits for what comes of an entry and stops waiting for it, until `deadline`.
    fn raftAwait(self: *Node, waiter: *Waiter, deadline: http.io.Deadline) Waiter.State {
        while (true) {
            const seen = self.raft_done.load(.acquire);
            {
                self.raft_wait_lock.lockUncancelable(self.io);
                defer self.raft_wait_lock.unlock(self.io);
                if (waiter.state != .waiting or deadline.expired()) {
                    for (self.raft_waiters.items, 0..) |one, i| if (one == waiter) {
                        _ = self.raft_waiters.swapRemove(i);
                        break;
                    };
                    return waiter.state;
                }
            }
            http.io.waitAtomic(&self.raft_done, seen, .min(deadline, .fromNowMs(250)));
        }
    }

    fn raftApplyLoop(self: *Node) void {
        var settled_ns: u64 = 0;
        while (!self.raft_stopping.load(.acquire)) {
            const seen = self.raft_commit.load(.acquire);
            self.applyRaftCommitted();
            const now = http.io.monotonicNs();
            if (now -| settled_ns > std.time.ns_per_s) {
                settled_ns = now;
                self.raftSettle();
                self.raftDropShipment(now);
            }
            self.raftCompact(now);
            http.io.waitAtomic(&self.raft_commit, seen, .fromNowMs(100));
        }
    }

    /// Applies committed entries in the order of the log, each once. One that the request is
    /// to blame for is refused, on every node alike, and is done with. One that this node is
    /// to blame for is not passed over: it is tried again until it is done, nothing after it
    /// is applied, and the node says so to all who ask it.
    fn applyRaftCommitted(self: *Node) void {
        self.raft_apply_lock.lockUncancelable(self.io);
        defer self.raft_apply_lock.unlock(self.io);
        if (self.raft_resync.load(.acquire)) {
            // Said when it first failed.
            self.raftMark() catch {};
            return;
        }
        if (self.raft_stall.load(.acquire) != 0 and http.io.monotonicNs() < self.raft_retry_ns) return;

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        while (!self.raft_stopping.load(.acquire)) {
            const entry = blk: {
                self.raft_lock.lockUncancelable(self.io);
                defer self.raft_lock.unlock(self.io);
                break :blk self.raft_node.nextCommitted() orelse return;
            };
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            const outcome = self.applyRaftEntry(scratch.allocator(), entry) catch |err| blk: {
                if (err == error.Unavailable and self.raftAlone()) break :blk refused(err);
                return self.raftStuck(entry, err);
            };
            self.raft_applied.?.write(entry.index, self.options.sync) catch |err| return self.raftStuck(entry, err);
            {
                self.raft_lock.lockUncancelable(self.io);
                defer self.raft_lock.unlock(self.io);
                self.raft_node.markApplied(entry.index);
            }
            self.raft_applied_durable.store(entry.index, .release);
            self.raft_stall.store(0, .release);
            self.raftResolve(entry.index, entry.term, .{ .done = outcome });
        }
    }

    fn raftStuck(self: *Node, entry: search.raft.LogEntry, err: anyerror) void {
        if (self.raft_stall.swap(@intFromError(err), .acq_rel) != @intFromError(err)) raftSay("raft_apply_failed", err, entry.index);
        self.raft_retry_ns = http.io.monotonicNs() + 250 * std.time.ns_per_ms;
        switch (err) {
            // Trying again does not mend these.
            error.InvalidSegment, error.CorruptCollection, error.CorruptLog, error.Unavailable => self.raftNeedAll(),
            else => {},
        }
        self.raftResolve(entry.index, entry.term, .{ .stuck = err });
    }

    fn raftCompact(self: *Node, now: u64) void {
        self.raft_lock.lockUncancelable(self.io);
        defer self.raft_lock.unlock(self.io);
        if (self.raft_node.compactTarget()) |wanted| {
            // A peer that is being sent a shipment goes on from there.
            const shipped = self.raft_ship_index.load(.acquire);
            const in_use = shipped != 0 and now -| self.raft_ship_used_ns.load(.monotonic) < ship_kept_ns;
            const target = if (in_use and self.raft_node.logBytes() < self.raft_node.limits.log_full_bytes) @min(wanted, shipped) else wanted;
            self.raft_node.compact(target);
        }
        if (self.raft_node.save(self.io, self.dir)) |_| {
            self.raft_said_unsaved = false;
        } else |err| if (!self.raft_said_unsaved) {
            self.raft_said_unsaved = true;
            raftSay("raft_not_saved", err, self.raft_node.lastLogIndex());
        }
    }

    /// Lets go of a shipment that no peer has asked for in a while: it keeps files on disk
    /// that merges have done away with.
    fn raftDropShipment(self: *Node, now: u64) void {
        if (self.raft_ship_index.load(.acquire) == 0 or now -| self.raft_ship_used_ns.load(.monotonic) < ship_kept_ns) return;
        if (!self.raft_ship_lock.tryLock()) return;
        defer self.raft_ship_lock.unlock(self.io);
        self.raftUnship();
    }

    /// Tries again to show searches what is kept and could not be shown before.
    fn raftSettle(self: *Node) void {
        if (self.raft_unsettled.load(.acquire) == 0) return;
        self.raft_apply_lock.lockUncancelable(self.io);
        defer self.raft_apply_lock.unlock(self.io);
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        var left: u32 = 0;
        var all = self.namespaces.valueIterator();
        while (all.next()) |ns| {
            var each = ns.*.collections.valueIterator();
            while (each.next()) |slot| {
                const entry = slot.*;
                if (!entry.unsettled.load(.acquire)) continue;
                if (entry.writer.tryLock()) {
                    defer entry.writer.unlock(self.io);
                    _ = self.raftFinish(entry) catch {};
                    add(&entry.generation, 1);
                }
                if (entry.unsettled.load(.acquire)) left += 1;
            }
        }
        self.raft_unsettled.store(left, .release);
    }

    /// Commits what was changed in a collection. Fails when it is not kept. When it is, and
    /// only writing out a segment or showing it to searches went wrong, that is said and seen
    /// to later: to do the write again would not help. The entry's writer is held.
    fn raftFinish(self: *Node, entry: *Entry) !?anyerror {
        const wrong: anyerror = blk: {
            entry.collection.commit() catch |err| {
                if (entry.collection.read_only or entry.collection.log.dirty()) return err;
                break :blk err;
            };
            entry.collection.refresh() catch |err| break :blk err;
            entry.unsettled.store(false, .release);
            return null;
        };
        if (!entry.unsettled.swap(true, .acq_rel)) {
            _ = self.raft_unsettled.fetchAdd(1, .acq_rel);
            raftSay("raft_not_shown", wrong, 0);
        }
        return wrong;
    }

    fn refused(err: anyerror) Outcome {
        return .{ .err = err };
    }

    /// Does what an entry says. An error is of this node, and what every node would say of the
    /// request is in the outcome. Doing it a second time leaves things as the first did: a
    /// node that stops before it has noted that it was done does it again.
    fn applyRaftEntry(self: *Node, arena: Allocator, e: search.raft.LogEntry) !Outcome {
        const io = self.io;
        if (self.raft_state_unsaved) {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            try self.raftSaveState();
        }
        switch (e.kind) {
            .noop => return .{},
            .upsert_doc, .delete_doc => {
                var room: u64 = std.math.maxInt(u64);
                const entry = blk: {
                    self.lock.lockSharedUncancelable(io);
                    defer self.lock.unlockShared(io);
                    const ns = self.namespaces.get(e.namespace) orelse return refused(error.NotFound);
                    const entry = ns.resolve(e.collection) orelse {
                        try ns.checkWhole(e.collection);
                        return refused(error.NotFound);
                    };
                    if (ns.max_documents != 0) room = ns.max_documents -| ns.documents();
                    _ = entry.refs.fetchAdd(1, .acq_rel);
                    break :blk entry;
                };
                defer entry.release();
                entry.writer.lockUncancelable(io);
                defer entry.writer.unlock(io);
                defer add(&entry.generation, 1);
                if (e.kind == .delete_doc) {
                    const there = try entry.collection.delete(e.payload);
                    const trouble = try self.raftFinish(entry);
                    return if (there) .{ .trouble = trouble } else refused(error.NotFound);
                }
                const put = try putLines(arena, entry, e.payload, room, true);
                const trouble = try self.raftFinish(entry);
                return .{ .put = put.put, .failed = put.failed, .refused = put.refused, .notes = put.notes, .mistyped = try mistypedOf(arena, entry), .trouble = trouble };
            },
            else => {},
        }
        var left: ?[]const u8 = null;
        defer if (left) |path| self.dir.deleteTree(io, path) catch {};
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        switch (e.kind) {
            .noop, .upsert_doc, .delete_doc => unreachable,
            .create_collection => {
                var detail: ?[]const u8 = null;
                const new = parsePayload(Call.NewCollection, arena, e.payload) catch |err| return ofPayload(err);
                const schema = Call.schemaOf(arena, new, &detail) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return .{ .err = err, .detail = detail },
                };
                const ns = self.namespaces.get(e.namespace) orelse return refused(error.NotFound);
                if (!validName(e.collection)) return refused(error.InvalidName);
                try ns.checkWhole(e.collection);
                if (ns.collections.contains(e.collection) or ns.aliases.contains(e.collection)) return refused(error.Exists);
                if (ns.clash(e.collection)) |other| return .{ .err = error.Exists, .detail = try std.fmt.allocPrint(arena, "There is a collection `{s}`, and a name must differ in more than its capitals.", .{other}) };
                if (ns.max_collections != 0 and ns.collections.count() >= ns.max_collections) return refused(error.QuotaExceeded);
                try self.makeCollection(ns, e.collection, schema);
                return .{ .made = true };
            },
            .drop_collection => {
                const ns = self.namespaces.get(e.namespace) orelse return refused(error.NotFound);
                try ns.checkWhole(e.collection);
                if (!ns.collections.contains(e.collection)) return refused(error.NotFound);
                // First, so that no start in between finds them pointing at nothing.
                if (try self.dropAliasesTo(arena, ns, e.collection)) try self.raftSaveState();
                // Were it left under its name, it would be back after a restart, here only.
                try self.setAside(ns.collections.get(e.collection).?);
                self.retireEntryLocked(ns.collections.fetchRemove(e.collection).?.value);
                if (self.options.sync) self.syncPath(ns.name);
                return .{};
            },
            .set_alias => {
                const ns = self.namespaces.get(e.namespace) orelse return refused(error.NotFound);
                if (!validName(e.collection)) return refused(error.InvalidName);
                if (ns.collections.contains(e.collection)) return refused(error.Exists);
                try ns.checkWhole(e.collection);
                try ns.checkWhole(e.payload);
                if (!ns.collections.contains(e.payload)) return refused(error.NotFound);
                try self.setAlias(ns, e.collection, e.payload);
                try self.raftSaveState();
                return .{};
            },
            .delete_alias => {
                const ns = self.namespaces.get(e.namespace) orelse return refused(error.NotFound);
                const pair = ns.aliases.fetchRemove(e.collection) orelse return refused(error.NotFound);
                self.gpa.free(pair.key);
                self.gpa.free(pair.value);
                try self.raftSaveState();
                return .{};
            },
            .put_namespace => {
                const new = parsePayload(Call.NewNamespace, arena, e.payload) catch |err| return ofPayload(err);
                if (!validName(e.namespace)) return refused(error.InvalidName);
                const made = !self.namespaces.contains(e.namespace);
                if (made) {
                    var others = self.namespaces.keyIterator();
                    while (others.next()) |other| if (clashes(e.namespace, other.*)) {
                        return .{ .err = error.Exists, .detail = try std.fmt.allocPrint(arena, "There is a namespace `{s}`, and a name must differ in more than its capitals.", .{other.*}) };
                    };
                }
                const ns = self.namespaces.get(e.namespace) orelse try self.addNamespace(e.namespace);
                ns.max_collections = new.max_collections;
                ns.max_documents = new.max_documents;
                ns.searches_per_second = new.searches_per_second;
                try self.raftSaveState();
                return .{ .made = made };
            },
            .drop_namespace => {
                if (std.mem.eql(u8, e.namespace, default_namespace)) return refused(error.Forbidden);
                const ns = self.namespaces.get(e.namespace) orelse {
                    // Of this node alone, and so not in what every node says.
                    left = self.setLeftSnapshotsAside(arena, e.namespace) catch null;
                    return refused(error.NotFound);
                };
                if (ns.damaged.count() > 0) return error.Unavailable;
                left = try self.dropNamespaceLocked(arena, e.namespace);
                try self.raftSaveState();
                return .{};
            },
            .put_key => {
                const new = parsePayload(NewClusterKey, arena, e.payload) catch |err| return ofPayload(err);
                const role = std.meta.stringToEnum(Role, new.role) orelse return refused(error.InvalidBody);
                var hash: [32]u8 = undefined;
                if (new.hash.len != 64 or new.id.len == 0) return refused(error.InvalidBody);
                _ = std.fmt.hexToBytes(&hash, new.hash) catch return refused(error.InvalidBody);
                if (!self.namespaces.contains(new.namespace)) return refused(error.NotFound);
                if (!self.keys.contains(hash)) {
                    if (self.keys_by_id.contains(new.id)) return refused(error.Exists);
                    const key = try self.addKey(new.id, hash, new.namespace, role, new.collections, new.searches_per_second, new.description);
                    errdefer self.removeKey(hash);
                    try key.limit(.{ .origins = new.allowed_origins, .ips = new.allowed_ips });
                }
                try self.raftSaveState();
                return .{ .made = true };
            },
            .drop_key => {
                const key = self.keys_by_id.get(e.collection) orelse return refused(error.NotFound);
                self.removeKey(key.hash);
                try self.raftSaveState();
                return .{};
            },
        }
    }

    const NewClusterKey = struct { id: []const u8, hash: []const u8, namespace: []const u8, role: []const u8, collections: []const u8, searches_per_second: u32 = 0, description: []const u8 = "", allowed_origins: []const u8 = "", allowed_ips: []const u8 = "" };

    fn parsePayload(comptime T: type, arena: Allocator, payload: []const u8) error{ OutOfMemory, InvalidBody }!T {
        return std.json.parseFromSliceLeaky(T, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidBody,
        };
    }

    fn ofPayload(err: error{ OutOfMemory, InvalidBody }) error{OutOfMemory}!Outcome {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidBody => refused(error.InvalidBody),
        };
    }

    /// Writes down the namespaces, aliases and keys. If that fails it is done before the next
    /// entry is applied, whatever that is.
    fn raftSaveState(self: *Node) !void {
        self.raft_state_unsaved = true;
        try self.save();
        self.raft_state_unsaved = false;
    }

    // -- What the API does with or without other nodes. The lock is held alone. --

    fn makeCollection(self: *Node, ns: *Namespace, name: []const u8, schema: search.collection.Schema) !void {
        const io = self.io;
        var dir = try self.dir.openDir(io, ns.name, .{});
        defer dir.close(io);
        // What a dropped collection of this name may have left, if it was still being read.
        dir.deleteTree(io, name) catch {};
        var collection = try Collection.create(self.gpa, io, dir, name, schema, .{ .sync = self.options.sync });
        errdefer {
            collection.close();
            dir.deleteTree(io, name) catch {};
        }
        _ = try self.addEntry(ns, name, collection);
    }

    /// Whether there were any.
    fn dropAliasesTo(self: *Node, arena: Allocator, ns: *Namespace, name: []const u8) !bool {
        var gone: std.ArrayList([]const u8) = .empty;
        var all = ns.aliases.iterator();
        while (all.next()) |alias| {
            if (std.mem.eql(u8, alias.value_ptr.*, name)) try gone.append(arena, alias.key_ptr.*);
        }
        for (gone.items) |alias| {
            const pair = ns.aliases.fetchRemove(alias).?;
            self.gpa.free(pair.key);
            self.gpa.free(pair.value);
        }
        return gone.items.len > 0;
    }

    /// Its keys go with it, its collections, and its snapshots and dumps. What is left is to be
    /// saved. Gives what is to be deleted when the lock is let go of, if anything is: see
    /// `setSnapshotsAside`.
    fn dropNamespaceLocked(self: *Node, arena: Allocator, name: []const u8) !?[]const u8 {
        var gone: std.ArrayList([32]u8) = .empty;
        var all = self.keys.valueIterator();
        while (all.next()) |slot| {
            if (std.mem.eql(u8, slot.*.namespace, name)) try gone.append(arena, slot.*.hash);
        }
        // Before the node forgets it, so that a node that stops in between still has the
        // namespace, and it can be dropped again.
        const life = self.namespaces.get(name).?.life;
        life.dropped.store(true, .seq_cst);
        errdefer life.dropped.store(false, .seq_cst);
        const left = try self.setSnapshotsAside(arena, name);
        for (gone.items) |hash| self.removeKey(hash);
        self.freeNamespace(self.namespaces.fetchRemove(name).?.value, true);
        return left;
    }

    const Put = struct { put: u64 = 0, failed: u64 = 0, refused: u64 = 0, notes: []const u8 = "", mistyped: []const u8 = "" };

    /// Of the documents put last, those that are kept and cannot be found by one of their
    /// values. Known when they have been refreshed. The entry's writer is held.
    fn mistypedOf(arena: Allocator, entry: *Entry) ![]const u8 {
        const misfits = &entry.collection.misfits;
        if (misfits.values == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, ",\"mistyped\":{{\"values\":{d},\"in\":[", .{misfits.values});
        for (misfits.some[0..misfits.count], 0..) |*one, at| {
            if (at > 0) try out.append(arena, ',');
            try out.print(arena, "{{\"id\":{s},\"field\":{s}}}", .{
                try std.json.Stringify.valueAlloc(arena, @as([]const u8, one.id[0..one.id_len]), .{}),
                try std.json.Stringify.valueAlloc(arena, one.column, .{}),
            });
        }
        try out.appendSlice(arena, "]}");
        return out.items;
    }

    /// Puts documents, one a line, and says of each that could not be put why. With `strict`
    /// it gives up at a failure that is not the document's own. The entry's writer is held.
    fn putLines(arena: Allocator, entry: *Entry, body: []const u8, room: u64, strict: bool) !Put {
        var out = Put{};
        var notes: std.ArrayList(u8) = .empty;
        entry.collection.misfits.forget();
        var batch = entry.collection.beginBatch();
        batch.room = room;
        batch.addressed = true;
        defer batch.end();
        var lines = std.mem.splitScalar(u8, body, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const err = if (batch.put(line)) |_| {
                out.put += 1;
                continue;
            } else |err| err;
            switch (err) {
                error.OutOfMemory => return err,
                error.QuotaExceeded => {
                    out.refused += 1;
                    continue;
                },
                // Of the document alone, and so the same wherever it is put.
                error.NoId, error.UnaddressableId, error.NotAnObject, error.TooDeep, error.RecordTooLong => {},
                else => if (strict) return err,
            }
            out.failed += 1;
            if (out.failed <= 20) {
                if (notes.items.len > 0) try notes.append(arena, ',');
                try notes.print(arena, "{{\"line\":{d},\"error\":\"{s}\"}}", .{ number, @errorName(err) });
            }
        }
        out.notes = notes.items;
        return out;
    }
};

/// One request.
pub const Call = struct {
    node: *Node,
    ctx: *http.Ctx,
    req: *const http.Request,
    res: *http.Response,
    arena: Allocator,
    /// Whether it came by a port that is not the owner's, where the node's own key is a key
    /// like any other nobody made, and what is about the whole node is not answered.
    outside: bool = false,
    peer: ?whence.Ip = null,
    /// The generation of the collection entered last, as it was when it was entered. An answer
    /// made with the namespace's sets of then is kept as one of then.
    entered: u64 = 0,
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
    /// Whether asking the same again is to give another answer, which is then not kept.
    never_same: bool = false,
    /// For a request done after it was answered: who asked, as was made sure of then, and
    /// the task it is.
    granted: ?Access = null,
    later: ?struct { task: u64, again: bool } = null,
    /// Whether the searches of this request are parts of one answer, and those answered so
    /// far. See `countSearch`.
    in_parts: bool = false,
    parts: std.ArrayList(*Namespace.Life) = .empty,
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
        if (self.outside and ownersOnly(path)) {
            self.detail = "This is answered on the node's admin port only.";
            return error.Forbidden;
        }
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
                    const reason: ?[]const u8 = if (self.node.raft_resync.load(.acquire))
                        "raft_resync"
                    else if (self.node.raft_stall.load(.acquire) != 0)
                        "raft_apply_failed"
                    else if (self.node.raft_unsettled.load(.acquire) != 0)
                        "raft_not_shown"
                    else
                        null;
                    if (reason) |it| {
                        self.res.status = 503;
                        return print(self.res, "{{\"ready\":false,\"reason\":\"{s}\"}}\n", .{it});
                    }
                }
                return text(self.res, "{\"ready\":true}\n");
            }
            if (path.len == 1 and std.mem.eql(u8, path[0], "metrics")) return self.metrics();
            if (path.len >= 1 and std.mem.eql(u8, path[0], "keys") and meilisearch.wantsKeys(self, path[1..])) {
                self.as_meilisearch = true;
                try self.onlyHere();
                return meilisearch.route(self, path);
            }
            if (path.len >= 1 and meilisearch.handles(path[0])) {
                self.as_meilisearch = true;
                try self.onlyHere();
                return meilisearch.route(self, path);
            }
            if (path.len >= 1 and typesense.handles(path[0])) {
                self.as_typesense = true;
                try self.onlyHere();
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

    /// Whether a path is about the node or its keys and not about a tenant's collections. It
    /// is asked of the path as it was taken apart, so no way of writing one goes round it.
    fn ownersOnly(path: []const []const u8) bool {
        if (path.len == 0) return false;
        const native = std.mem.eql(u8, path[0], "v1");
        if (native and path.len == 1) return false;
        const names: []const []const u8 = if (native)
            &.{ "namespaces", "keys", "raft" }
        else
            &.{ "keys", "operations", "dumps", "snapshots", "metrics", "metrics.json", "debug" };
        for (names) |name| if (std.mem.eql(u8, path[@intFromBool(native)], name)) return true;
        return false;
    }

    /// Refuses a write that only this node would know of, when there are others.
    fn onlyHere(self: *Call) !void {
        if (self.node.raft_node.enabled() and Node.changes(self.req)) return error.NotReplicated;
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
        if (self.granted != null) token = "";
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
        if (self.granted) |access| {
            try self.notForgotten();
            return access;
        }
        if (!self.outside and std.crypto.timing_safe.eql([32]u8, hash, self.node.admin_hash)) {
            const namespace = ns_header orelse default_namespace;
            return .{ .root = true, .role = .admin, .namespace = if (dupe_slices and namespace.ptr != default_namespace.ptr) try self.arena.dupe(u8, namespace) else namespace, .collections = "*" };
        }
        if (std.mem.startsWith(u8, given, scoped_prefix)) return self.scopedLocked(given[scoped_prefix.len..], key_out);
        const key = self.node.keys.get(hash) orelse {
            if (self.as_meilisearch) return meilisearch.tenantToken(self, given, key_out);
            if (self.as_typesense) return typesense.scoped(self, given, hash, key_out);
            return error.Unauthorized;
        };
        if (key.expires != 0 and Io.Timestamp.now(self.node.io, .real).toSeconds() >= key.expires) return error.Unauthorized;
        try self.within(key);
        if (!key.hasAny(self.wants)) return error.Forbidden;
        if (key_out) |slot| slot.* = key;
        return .{
            .root = false,
            .role = key.role,
            .namespace = if (dupe_slices) try self.arena.dupe(u8, key.namespace) else key.namespace,
            .collections = if (dupe_slices) try self.arena.dupe(u8, key.collections) else key.collections,
            .limits = if (dupe_slices) try key.limits.dupe(self.arena) else key.limits,
        };
    }

    /// Refuses a write that was put off in a namespace that has been dropped since: one that
    /// has its name now is another. The node's lock is held, shared or alone, for as long as
    /// what is found by the name is used.
    pub fn notForgotten(self: *Call) !void {
        if (self.later != null and self.node.meili_queue.isForgotten()) return error.NotFound;
    }

    /// Refuses the request when it does not come from where its key may be used, and otherwise
    /// notes that it was used now. Asked once it is known to be the key's own.
    pub fn within(self: *Call, key: *Key) !void {
        if (key.limits.ips.len > 0) {
            const from = self.clientIp() orelse {
                self.detail = "This key is for certain addresses, and it is not known which one this request is from.";
                return error.Forbidden;
            };
            if (!whence.inRanges(key.limits.ips, from)) {
                self.detail = try std.fmt.allocPrint(self.arena, "This key may not be used from {f}.", .{from});
                return error.Forbidden;
            }
        }
        if (key.limits.origins.len > 0) {
            // Without one it is no page that asks, and the key is for pages.
            if (!whence.inOrigins(key.limits.origins, self.req.header("Origin") orelse "")) {
                self.detail = "This key may not be used from this origin.";
                return error.Forbidden;
            }
        }
        self.node.used(key);
    }

    /// The address the request is from, as far as the operator's own proxies say.
    fn clientIp(self: *Call) ?whence.Ip {
        const peer = self.peer orelse Came.peerOf(self.ctx) orelse return null;
        return whence.client(peer, self.node.options.trusted_proxies, self.req.headers);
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
        try self.within(key);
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

    /// Counts a search for its namespace, now that there is an answer to it: a host may bill
    /// by the count, and a search that failed is not to be paid for. When it is one of many in
    /// a request, it waits until the whole of that is answered. The entry is still held.
    pub fn countSearch(self: *Call, entry: *Entry) !void {
        if (!self.in_parts) return entry.life.recordSearch(self.ctx.worker_id);
        try self.parts.ensureUnusedCapacity(self.arena, 1);
        self.parts.appendAssumeCapacity(entry.life.retain());
    }

    /// Counts the searches of a request that has many, now that it is answered.
    pub fn countParts(self: *Call) void {
        for (self.parts.items) |life| life.recordSearch(self.ctx.worker_id);
    }

    fn letGo(self: *Call) void {
        for (self.parts.items) |life| life.release(self.node.gpa);
        self.parts = .empty;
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
            }
            const resolved = namespace.resolve(name) orelse {
                try namespace.checkWhole(name);
                return error.NotFound;
            };
            if (room_for) |room| {
                room.* = self.roomIn(namespace, resolved);
                // One done later was counted when it came.
                if (self.granted == null) add(&namespace.bytes_in, self.req.body.len);
            }
            if (extras_out) |slot| {
                slot.* = if (namespace.extras) |all| all.retain() else null;
            }
            _ = resolved.refs.fetchAdd(1, .acq_rel);
            self.entered = resolved.generation.load(.acquire);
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
        self.notForgotten() catch return;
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

    /// The schema a request for a new collection describes, or why it is none.
    fn schemaOf(arena: Allocator, new: NewCollection, detail: *?[]const u8) !search.collection.Schema {
        if (new.fields.len == 0 or new.id.len == 0) return error.InvalidBody;
        for (new.fields, 0..) |field, at| for (new.fields[0..at]) |earlier| {
            if (!std.mem.eql(u8, earlier, field)) continue;
            detail.* = try std.fmt.allocPrint(arena, "The field `{s}` is named twice.", .{field});
            return error.InvalidBody;
        };
        const specs = try arena.alloc(search.columns.Spec, new.columns.len);
        for (specs, new.columns, 0..) |*spec, column, at| {
            const kind = std.meta.stringToEnum(search.columns.Kind, column.type) orelse {
                detail.* = "A column's type is one of int, float, keyword and geo.";
                return error.InvalidBody;
            };
            for (new.columns[0..at]) |earlier| {
                if (std.mem.eql(u8, earlier.name, column.name)) return error.InvalidBody;
            }
            if (column.name.len == 0) return error.InvalidBody;
            spec.* = .{ .name = column.name, .kind = kind };
        }
        const vec_specs = try arena.alloc(search.vector.Spec, new.vectors.len);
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
        try schema.checkNames();
        return schema;
    }

    fn createCollection(self: *Call, name: []const u8) !void {
        if (!validName(name)) return error.InvalidName;
        const schema = try schemaOf(self.arena, try self.body(NewCollection), &self.detail);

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
            switch (try self.replicate(.create_collection, ns_name, name, self.req.body)) {
                .forwarded => return,
                .applied => {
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
        try node.makeCollection(namespace, name, schema);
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

    const RaftOutcome = union(enum) {
        /// This node is by itself: the caller does what is to be done.
        standalone,
        /// The leader was asked, and has answered.
        forwarded,
        /// Most of the cluster has it, and this node has done it.
        applied: Node.Outcome,
    };

    /// On a node of a cluster, has a write done by all of it: a follower passes the request on
    /// to the leader and copies its answer, and the leader puts it in the log, waits until most
    /// nodes have it, and until it has been applied here. What the outcome says went wrong is
    /// an error, as when a node by itself does the write.
    fn replicate(self: *Call, kind: search.raft.CommandKind, ns_name: []const u8, col_name: []const u8, payload: []const u8) !RaftOutcome {
        const node = self.node;
        if (!node.raft_node.enabled()) return .standalone;
        const io = node.io;
        const deadline = http.io.Deadline.fromNowMs(node.options.write_wait_ms);

        var waiter = Node.Waiter{ .index = 0, .term = 0, .arena = self.arena };
        var forward_url: ?[]const u8 = null;
        {
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            if (node.raft_node.role == .leader) {
                if (node.raftBroken()) |err| return self.notApplied(err, "Nothing was written.");
                node.raft_wait_lock.lockUncancelable(io);
                defer node.raft_wait_lock.unlock(io);
                try node.raft_waiters.ensureUnusedCapacity(node.gpa, 1);
                node.raftAppendLocked(kind, ns_name, col_name, payload) catch |err| {
                    if (err == error.BodyTooLarge) self.detail = try std.fmt.allocPrint(self.arena, "One write to a cluster is at most {d} bytes: send it in parts.", .{node.raft_node.limits.max_entry_bytes});
                    return err;
                };
                waiter.index = node.raft_node.lastLogIndex();
                waiter.term = node.raft_node.current_term;
                node.raft_waiters.appendAssumeCapacity(&waiter);
            } else {
                const lurl = node.raft_node.leaderUrl() orelse return error.NoLeader;
                forward_url = try self.arena.dupe(u8, lurl);
            }
        }

        if (forward_url) |lurl| {
            // Prevent infinite forwarding loops when leadership shifts mid-flight.
            if (self.req.header("X-Raft-Forwarded") != null) return error.NoLeader;
            const addr = Node.parsePeerUrl(lurl) orelse return error.NoLeader;
            const ah = self.authHeaders();
            const auth_hdr = if (ah.token) |tok|
                try std.fmt.allocPrint(self.arena, "Bearer {s}", .{tok})
            else
                "";
            const ct = self.req.header("Content-Type") orelse "application/json";
            // Where it came from goes along, for a key that is limited to that.
            var more: std.ArrayList(u8) = .empty;
            try more.appendSlice(self.arena, "X-Raft-Forwarded: 1\r\n");
            if (self.clientIp()) |from| try more.print(self.arena, "X-Forwarded-For: {f}\r\n", .{from});
            if (self.req.header("Origin")) |origin| {
                for (origin) |byte| {
                    if (byte < 0x20) break;
                } else try more.print(self.arena, "Origin: {s}\r\n", .{origin});
            }
            const resp = Node.httpExchangeOpts(
                self.arena,
                addr,
                @tagName(self.req.method),
                self.req.target,
                auth_hdr,
                ah.namespace,
                ct,
                self.req.body,
                // Longer than the leader waits, so that it is the one to say what came of it.
                @intCast(@min(node.options.write_wait_ms + 2000 + self.req.body.len / 4000, 600_000)),
                more.items,
            ) catch |err| return switch (err) {
                error.ConnectionRefused, error.ConnectionTimedOut => error.NoLeader,
                error.OutOfMemory => error.OutOfMemory,
                else => error.Unconfirmed,
            };
            self.res.status = resp.status;
            try text(self.res, resp.body);
            return .forwarded;
        }

        switch (node.raftAwait(&waiter, deadline)) {
            .waiting, .lost => return error.Unconfirmed,
            .stuck => |err| return self.notApplied(err, "The write is in the cluster's log, and the other nodes may have done it."),
            .done => |done| {
                if (done.err) |err| {
                    self.detail = done.detail;
                    return err;
                }
                if (done.trouble) |err| return self.notApplied(err, "The write is done and kept, but searches of this node do not see it yet.");
                return .{ .applied = done };
            },
        }
    }

    fn notApplied(self: *Call, err: anyerror, what: []const u8) error{ NotApplied, OutOfMemory } {
        self.detail = try std.fmt.allocPrint(self.arena, "This node cannot do what the cluster's log says: {s}. {s}", .{ @errorName(err), what });
        return error.NotApplied;
    }

    /// Waits until this node has applied all that was committed before now, having made sure
    /// that it still is the leader and so knows of all of it.
    fn catchUp(self: *Call) !void {
        const node = self.node;
        const asked_ns = http.io.monotonicNs();
        const deadline = http.io.Deadline.fromNowMs(node.options.write_wait_ms);
        var upto: ?u64 = null;
        Node.poke(&node.raft_beat);
        while (true) {
            {
                node.raft_lock.lockUncancelable(node.io);
                defer node.raft_lock.unlock(node.io);
                const raft = &node.raft_node;
                if (raft.role != .leader) {
                    self.detail = "Only the leader answers with `consistency=linearizable`, and this node is not it. See /v1/raft/status.";
                    return error.NoLeader;
                }
                // Before it has committed something of its own a leader does not know how far
                // the one before it had come.
                if (upto == null and (raft.quorumSize() == 1 or raft.termAt(raft.commit_index) == raft.current_term)) upto = raft.commit_index;
                if (upto) |index| if (raft.heardSince(asked_ns) and node.raft_applied_durable.load(.acquire) >= index) return;
            }
            if (node.raftBroken()) |err| return self.notApplied(err, "");
            if (deadline.expired()) return error.Unconfirmed;
            http.io.sleepMs(2);
        }
    }

    fn raftStatus(self: *Call) !void {
        const node = self.node;
        const res = self.res;
        node.raft_lock.lockUncancelable(node.io);
        defer node.raft_lock.unlock(node.io);
        const st = node.raft_node.status();
        try print(res, "{{\"enabled\":{},\"node_id\":{d},\"role\":\"{s}\",\"term\":{d},\"leader_id\":", .{
            st.enabled, st.node_id, @tagName(st.role), st.term,
        });
        if (st.leader_id) |lid| try print(res, "{d}", .{lid}) else try text(res, "null");
        try text(res, ",\"leader_url\":");
        if (st.leader_url) |lurl| try string(res, lurl) else try text(res, "null");
        try print(res, ",\"commit_index\":{d},\"last_applied\":{d},\"base_index\":{d},\"log_len\":{d},\"quorum_size\":{d},\"peer_count\":{d},\"resync\":{},\"error\":", .{
            st.commit_index, st.last_applied, st.base_index, st.log_len, st.quorum_size, st.peer_count, node.raft_resync.load(.acquire),
        });
        if (node.raftBroken()) |err| try print(res, "\"{s}\"", .{@errorName(err)}) else try text(res, "null");
        // Only the leader knows how the others are.
        if (st.role == .leader) {
            try text(res, ",\"peers\":[");
            var first = true;
            for (node.raft_node.peers.items) |p| {
                if (p.id == st.node_id) continue;
                if (!first) try text(res, ",");
                first = false;
                const now = http.io.monotonicNs();
                try print(res, "{{\"id\":{d},\"learner\":{},\"match_index\":{d},\"applied\":{d},\"resync\":{},\"answered_ms_ago\":", .{ p.id, p.is_learner, p.match_index, p.applied, p.resync });
                if (p.last_ack_ns == 0) try text(res, "null") else try print(res, "{d}", .{(now -| p.last_ack_ns) / std.time.ns_per_ms});
                if (p.trouble) |err| try print(res, ",\"error\":\"{s}\"}}", .{@errorName(err)}) else try text(res, ",\"error\":null}");
            }
            try text(res, "]");
        }
        try text(res, "}\n");
    }

    fn numberOf(self: *Call, name: []const u8) !u64 {
        for (self.req.query) |one| {
            if (std.mem.eql(u8, one.key, name)) return std.fmt.parseInt(u64, one.value, 10) catch error.InvalidParameter;
        }
        return error.InvalidParameter;
    }

    /// One of the messages a node that is far behind is sent. See `Node.raftShip`.
    fn raftSnapshot(self: *Call, action: []const u8) !void {
        const node = self.node;
        const io = node.io;
        const term = try self.numberOf("term");
        const index = try self.numberOf("index");
        // One at a time: the last may still be at work when its sender has given up on it.
        if (!node.raft_incoming_lock.tryLock()) return error.Busy;
        defer node.raft_incoming_lock.unlock(io);
        {
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const heard = node.raft_node.hearLeader(term, try self.numberOf("leader"));
            try node.raft_node.save(io, node.dir);
            if (!heard) return print(self.res, "{{\"term\":{d},\"success\":false}}\n", .{node.raft_node.current_term});
        }
        node.raft_last_contact_ns.store(http.io.monotonicNs(), .monotonic);
        var done = false;
        if (std.mem.eql(u8, action, "snapshot")) {
            done = try node.raftOffered(self.req.body, index);
        } else if (std.mem.eql(u8, action, "snapshot-part")) {
            try node.raftTakePart(index, std.math.cast(usize, try self.numberOf("file")) orelse return error.InvalidParameter, try self.numberOf("offset"), self.req.body);
        } else if (std.mem.eql(u8, action, "snapshot-done")) {
            node.raftTakeUp(index) catch |err| {
                Node.raftSay("raft_snapshot_failed", err, index);
                return err;
            };
            done = true;
        } else return error.NotFound;
        node.raft_last_contact_ns.store(http.io.monotonicNs(), .monotonic);
        try print(self.res, "{{\"term\":{d},\"success\":true,\"done\":{},\"match_index\":{d}}}\n", .{ term, done, if (done) index else 0 });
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
            return self.raftStatus();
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
            const args = search.raft.decodeAppend(self.arena, self.req.body) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidMessage => return error.InvalidBody,
            };
            node.raft_lock.lockUncancelable(io);
            defer node.raft_lock.unlock(io);
            const commit_before = node.raft_node.commit_index;
            const reply = try node.raft_node.handleAppendEntries(args);
            // Nothing is acknowledged that is not on disk, whichever message brought it.
            try node.raft_node.save(io, node.dir);
            if (args.term >= node.raft_node.current_term) node.raft_last_contact_ns.store(http.io.monotonicNs(), .monotonic);
            if (node.raft_node.commit_index > commit_before) Node.poke(&node.raft_commit);
            try print(self.res, "{{\"term\":{d},\"success\":{},\"match_index\":{d},\"conflict_index\":{d},\"applied\":{d},\"resync\":{}}}\n", .{
                reply.term, reply.success, reply.match_index, reply.conflict_index, node.raft_node.last_applied, node.raft_resync.load(.acquire),
            });
            return;
        }
        if (std.mem.startsWith(u8, action, "snapshot")) return self.raftSnapshot(action);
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
            node.raftAppendLocked(kind, b.namespace, b.collection, b.payload) catch |err| switch (err) {
                error.NotLeader => {
                    self.res.status = 409;
                    try text(self.res, "{\"error\":\"not_leader\",\"leader_url\":");
                    if (node.raft_node.leaderUrl()) |lurl| try string(self.res, lurl) else try text(self.res, "null");
                    try text(self.res, "}\n");
                    return;
                },
                else => return err,
            };
            try print(self.res, "{{\"index\":{d},\"term\":{d},\"commit_index\":{d},\"role\":\"{s}\"}}\n", .{
                node.raft_node.lastLogIndex(), node.raft_node.current_term, node.raft_node.commit_index, @tagName(node.raft_node.role),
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
        const rel = try std.fmt.bufPrint(&rel_buf, snapshots_dir ++ "/{s}/{s}/{s}", .{ entry.namespace, req_body.path, entry.currentName() });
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
            switch (try self.replicate(.drop_collection, ns_name, name, "")) {
                .forwarded => return,
                .applied => {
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
        if (try node.dropAliasesTo(self.arena, namespace, name)) node.save() catch {};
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
            switch (try self.replicate(.upsert_doc, ns_name, name, self.req.body)) {
                .forwarded => return,
                .applied => |done| {
                    self.counted(ns_name, done.put, 0);
                    return self.answerPut(.{ .put = done.put, .failed = done.failed, .refused = done.refused, .notes = done.notes, .mistyped = done.mistyped });
                },
                .standalone => {},
            }
        }
        var room: u64 = 0;
        const entry = try self.enter(name, .write, &room);
        defer entry.release();
        const put = blk: {
            try self.lockWriter(entry);
            defer entry.writer.unlock(self.node.io);
            var put = try Node.putLines(self.arena, entry, self.req.body, room, false);
            try entry.collection.commit();
            try entry.collection.refresh();
            add(&entry.generation, 1);
            put.mistyped = try Node.mistypedOf(self.arena, entry);
            break :blk put;
        };
        self.counted(entry.namespace, put.put, 0);
        try self.answerPut(put);
    }

    fn answerPut(self: *Call, put: Node.Put) !void {
        if (put.put == 0 and put.refused > 0) return error.QuotaExceeded;
        try print(self.res, "{{\"put\":{d},\"failed\":{d},\"refused\":{d},\"errors\":[{s}]{s}}}\n", .{ put.put, put.failed, put.refused, put.notes, put.mistyped });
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
            switch (try self.replicate(.delete_doc, ns_name, name, id)) {
                .forwarded => return,
                .applied => {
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
        /// The fields to show the words that were found in, with commas between; `*` for those
        /// searched.
        highlight: ?[]const u8 = null,
        highlight_start: []const u8 = "<mark>",
        highlight_end: []const u8 = "</mark>",
        /// Whether the collection's synonym and curation sets, if it has any, have a say.
        synonyms: bool = true,
        curations: bool = true,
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
            } else if (std.mem.eql(u8, param.key, "synonyms")) {
                out.synonyms = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "curations")) {
                out.curations = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, param.key, "highlight")) {
                out.highlight = value;
            } else if (std.mem.eql(u8, param.key, "highlight_start")) {
                out.highlight_start = value;
            } else if (std.mem.eql(u8, param.key, "highlight_end")) {
                out.highlight_end = value;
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
        const started = http.io.monotonicNs();

        // Optional linearizable ReadIndex consistency check when Raft is enabled (`?consistency=linearizable`).
        var linearizable = false;
        for (self.req.query) |qp| {
            if (std.mem.eql(u8, qp.key, "consistency") and std.mem.eql(u8, qp.value, "linearizable")) {
                linearizable = true;
                break;
            }
        }
        if (linearizable and node.raft_node.enabled()) try self.catchUp();

        var extras: ?*typesense.Extras = null;
        const entry = try self.enterWithExtras(name, .search, null, &extras);
        defer entry.release();
        defer if (extras) |all| all.release();
        try self.searchEntry(entry, extras, linearizable, started);
        try self.countSearch(entry);
    }

    fn searchEntry(self: *Call, entry: *Entry, extras: ?*const typesense.Extras, linearizable: bool, started: u64) !void {
        const node = self.node;
        const res = self.res;
        // The same question of an unchanged collection has the same answer.
        const use_cache = node.options.cache_bytes > 0 and !linearizable;
        const generation = if (use_cache) self.entered else 0;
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
        // Which is nearest by a vector is not for a curation to say.
        var rules = try typesense.Rules.of(self, entry, extras, from.q, from.filter orelse "", from.synonyms, from.curations and from.vector == null);
        const rules_ptr: ?*typesense.Rules = if (rules) |*it| it else null;
        if (rules_ptr) |it| {
            from.q = it.q;
            const own_sort: []const u8 = from.sort orelse "";
            if (it.sort.len > 0 and own_sort.len == 0) from.sort = it.sort;
            if (it.filter.len > 0) {
                const also = std.mem.trim(u8, from.filter orelse "", &std.ascii.whitespace);
                _ = try self.filterOf(also);
                from.filter = if (also.len == 0) it.filter else try std.fmt.allocPrint(self.arena, "({s}) AND ({s})", .{ it.filter, also });
            }
        }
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
        if (rules_ptr) |it| it.apply(&options);
        try self.areFields(entry, options.search.fields);
        const shown = try self.highlighted(entry, from, options.search.fields);
        var scratch = typesense.Marks.Scratch{};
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
                const marks = try self.marksOf(entry, from, options.search, shown, true, rules_ptr);
                for (hres.hits, 0..) |hit, at| {
                    if (at > 0) try text(res, ",");
                    try text(res, "{\"document\":");
                    try text(res, hit.document);
                    try print(res, ",\"hybrid_score\":{d:.6}", .{hit.score});
                    if (hit.vector_distance) |d| try print(res, ",\"vector_distance\":{d:.6}", .{d});
                    if (marks) |*it| try it.show(res.gpa, &res.body, hit.document, &scratch);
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

        var result = try entry.collection.find(self.arena, from.q, options);
        const placed: []const []const u8 = if (rules_ptr) |it|
            try it.finish(self, entry, options, from.offset, from.limit, if (narrowed.len > 0) try self.filterOf(narrowed) else null, &result)
        else
            &.{};
        const lasting = if (rules_ptr) |it| it.lasting else true;

        const typos = for (result.hits) |hit| {
            if (hit.score.typos > 0) break true;
        } else false;
        const marks = try self.marksOf(entry, from, options.search, shown, typos, rules_ptr);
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
            if (marks) |*it| try it.show(res.gpa, &res.body, hit.document, &scratch);
            if (placed.len > 0) {
                const id = try search.document.idOf(self.arena, entry.collection.schema, hit.document) orelse "";
                for (placed) |one| if (std.mem.eql(u8, one, id)) try text(res, ",\"curated\":true");
            }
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
        if (result.partial) add(&node.metrics.partial, 1) else if (use_cache and lasting) entry.cache.put(node, hash, question, generation, res.body.items);
        const took = http.io.monotonicNs() - started;
        node.metrics.searched(self.ctx.worker_id, took);
        const us = took / 1000;
        var timing_buf: [64]u8 = undefined;
        const timing = std.fmt.bufPrint(&timing_buf, "Server-Timing: search;dur={d}.{d:0>3}", .{ us / 1000, us % 1000 }) catch "";
        if (timing.len > 0) try res.addHeader(try self.arena.dupe(u8, timing));
    }

    fn areFields(self: *Call, entry: *Entry, names: []const []const u8) !void {
        for (names) |wanted| {
            for (entry.collection.schema.fields) |known| {
                if (std.mem.eql(u8, wanted, known)) break;
            } else {
                self.detail = try std.fmt.allocPrint(self.arena, "There is no field `{s}`.", .{wanted});
                return error.InvalidParameter;
            }
        }
    }

    /// The fields to show what was found in: none when the search does not ask for it.
    fn highlighted(self: *Call, entry: *Entry, from: Asked, searched: []const []const u8) ![]const []const u8 {
        const list = std.mem.trim(u8, from.highlight orelse return &.{}, " ");
        if (std.mem.eql(u8, list, "*")) return if (searched.len > 0) searched else entry.collection.schema.fields;
        var names: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.tokenizeAny(u8, list, ", ");
        while (parts.next()) |name| try names.append(self.arena, name);
        try self.areFields(entry, names.items);
        return names.items;
    }

    fn marksOf(self: *Call, entry: *Entry, from: Asked, options: search.segment.SearchOptions, shown: []const []const u8, typos: bool, rules: ?*const typesense.Rules) !?typesense.Marks {
        if (shown.len == 0) return null;
        return try typesense.Marks.plain(self.arena, from.q, entry.collection.schema.text, options, typos, rules, shown, from.highlight_start, from.highlight_end);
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
            switch (try self.replicate(kind, ns_name, name, payload)) {
                .forwarded => return,
                .applied => {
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
        if (node.raft_node.enabled()) {
            {
                node.lock.lockSharedUncancelable(node.io);
                defer node.lock.unlockShared(node.io);
                try self.rootOnly();
            }
            if (!validName(name)) return if (new != null) error.InvalidName else error.NotFound;
            const payload = if (new) |it| try std.json.Stringify.valueAlloc(self.arena, it, .{}) else "";
            switch (try self.replicate(if (new != null) .put_namespace else .drop_namespace, name, "", payload)) {
                .forwarded => return,
                .applied => |done| {
                    if (new == null) return text(res, "{\"dropped\":true}\n");
                    if (done.made) res.status = 201;
                    node.lock.lockSharedUncancelable(node.io);
                    defer node.lock.unlockShared(node.io);
                    // Another request may have dropped it since.
                    try self.describeNamespace(node.namespaces.get(name) orelse return error.NotFound);
                    return text(res, "\n");
                },
                .standalone => {},
            }
        }
        var left: ?[]const u8 = null;
        defer if (left) |path| node.dir.deleteTree(node.io, path) catch {};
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
        if (!node.namespaces.contains(name)) {
            left = try node.setLeftSnapshotsAside(self.arena, name) orelse return error.NotFound;
            return text(res, "{\"dropped\":true}\n");
        }
        left = try node.dropNamespaceLocked(self.arena, name);
        try node.save();
        try text(res, "{\"dropped\":true}\n");
    }

    const NewKey = struct {
        namespace: []const u8 = default_namespace,
        role: []const u8 = "search",
        collections: []const u8 = "*",
        searches_per_second: u32 = 0,
        description: []const u8 = "",
        allowed_origins: []const []const u8 = &.{},
        allowed_ips: []const []const u8 = &.{},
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
        try writeLimits(res, key.limits);
        try writeUse(res, key);
    }

    pub fn writeUse(res: *http.Response, key: *const Key) !void {
        const at = key.last_used.load(.monotonic);
        if (at == 0) try text(res, ",\"last_used_at\":null") else try print(res, ",\"last_used_at\":{d}", .{at});
    }

    /// The members that say where a key may be used from, when it is not from anywhere.
    pub fn writeLimits(res: *http.Response, limits: whence.Limits) !void {
        for ([_][]const u8{ "allowed_origins", "allowed_ips" }, [_][]const u8{ limits.origins, limits.ips }) |name, list| {
            if (list.len == 0) continue;
            try print(res, ",\"{s}\":[", .{name});
            var first = true;
            var parts = std.mem.tokenizeScalar(u8, list, ',');
            while (parts.next()) |part| {
                if (!first) try text(res, ",");
                first = false;
                try string(res, part);
            }
            try text(res, "]");
        }
    }

    pub const bad_limits = "`allowed_origins` are origins like https://app.example.com or https://*.example.com, and `allowed_ips` addresses or ranges like 203.0.113.0/24, at most 100 of each.";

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
            const limits = try whence.Limits.of(self.arena, new.allowed_origins, new.allowed_ips) orelse {
                self.detail = bad_limits;
                return error.InvalidBody;
            };
            // The key is random and given once: what is kept is its hash.
            var random: [24]u8 = undefined;
            try node.io.randomSecure(&random);
            const secret = try std.fmt.allocPrint(self.arena, "zs_{s}", .{std.fmt.bytesToHex(random, .lower)});
            var hash: [32]u8 = undefined;
            Sha256.hash(secret, &hash, .{});
            const id = std.fmt.bytesToHex(hash[0..6].*, .lower);

            if (node.raft_node.enabled()) {
                {
                    node.lock.lockSharedUncancelable(node.io);
                    defer node.lock.unlockShared(node.io);
                    try self.rootOnly();
                }
                const payload = try std.json.Stringify.valueAlloc(self.arena, Node.NewClusterKey{
                    .id = &id,
                    .hash = &std.fmt.bytesToHex(hash, .lower),
                    .namespace = new.namespace,
                    .role = new.role,
                    .collections = new.collections,
                    .searches_per_second = new.searches_per_second,
                    .description = new.description,
                    .allowed_origins = limits.origins,
                    .allowed_ips = limits.ips,
                }, .{});
                switch (try self.replicate(.put_key, "", "", payload)) {
                    .forwarded => return,
                    .applied => {
                        node.lock.lockSharedUncancelable(node.io);
                        defer node.lock.unlockShared(node.io);
                        res.status = 201;
                        try self.describeKey(node.keys_by_id.get(&id) orelse return error.NotFound);
                        try text(res, ",\"key\":");
                        try string(res, secret);
                        return text(res, "}\n");
                    },
                    .standalone => {},
                }
            }
            node.lock.lockUncancelable(node.io);
            defer node.lock.unlock(node.io);
            try self.rootOnly();
            if (!node.namespaces.contains(new.namespace)) return error.NotFound;
            const key = try node.addKey(&id, hash, new.namespace, role, new.collections, new.searches_per_second, new.description);
            errdefer node.removeKey(hash);
            try key.limit(limits);
            try node.save();
            res.status = 201;
            try self.describeKey(key);
            try text(res, ",\"key\":");
            try string(res, secret);
            return text(res, "}\n");
        }
        if (rest.len == 1 and method == .DELETE) {
            if (node.raft_node.enabled()) {
                {
                    node.lock.lockSharedUncancelable(node.io);
                    defer node.lock.unlockShared(node.io);
                    try self.rootOnly();
                }
                switch (try self.replicate(.drop_key, "", rest[0], "")) {
                    .forwarded => return,
                    .applied => return text(res, "{\"dropped\":true}\n"),
                    .standalone => {},
                }
            }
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
            var behind: std.ArrayList(u8) = .empty;
            const st = blk: {
                node.raft_lock.lockUncancelable(node.io);
                defer node.raft_lock.unlock(node.io);
                const st = node.raft_node.status();
                if (st.role == .leader) for (node.raft_node.peers.items) |peer| {
                    if (peer.id == st.node_id) continue;
                    try behind.print(self.arena, "zig_search_raft_peer_behind{{peer=\"{d}\"}} {d}\n", .{ peer.id, st.log_len -| peer.match_index });
                };
                break :blk st;
            };
            if (behind.items.len > 0) {
                try text(res, "# HELP zig_search_raft_peer_behind Log entries a peer does not have yet, as its leader knows it.\n# TYPE zig_search_raft_peer_behind gauge\n");
                try text(res, behind.items);
            }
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
                \\# HELP zig_search_raft_broken 1 when this node cannot apply the log or has lost data and waits to be sent it.
                \\# TYPE zig_search_raft_broken gauge
                \\zig_search_raft_broken {d}
                \\
            , .{ role_num, st.term, st.commit_index, node.raft_applied_durable.load(.acquire), st.base_index, st.peer_count, @intFromBool(node.raftBroken() != null) });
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
    /// Whether to ask by the port that is not the owner's.
    outside: bool = false,
    /// The address to ask from.
    from: ?[]const u8 = null,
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
        self.node.take(&ctx, &req, &res, .{ .outside = self.outside, .peer = if (self.from) |ip| whence.Ip.parse(ip).? else null });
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

test "a namespace that is dropped takes its snapshots and dumps along" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options = Options{ .admin_key = "root-key", .sync = false };
    const Look = struct {
        fn there(dir: Io.Dir, path: []const u8) bool {
            dir.access(testing.io, path, .{}) catch return false;
            return true;
        }
        /// What is dropped and not deleted yet.
        fn dropped(dir: Io.Dir) !usize {
            var node_dir = try dir.openDir(testing.io, "node", .{ .iterate = true });
            defer node_dir.close(testing.io);
            var count: usize = 0;
            var all = node_dir.iterate();
            while (try all.next(testing.io)) |one| count += @intFromBool(std.mem.startsWith(u8, one.name, ".drop-"));
            return count;
        }
    };
    var before: []const u8 = "";
    {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        for ([_][]const u8{ "acme", "acme2", "default" }) |name| {
            const as = [_]http.Header{ .{ .name = "Authorization", .value = "Bearer root-key" }, .{ .name = "X-Namespace", .value = name } };
            if (!std.mem.eql(u8, name, "default")) try expectStatus(201, try t.call(.PUT, try std.fmt.allocPrint(arena, "/v1/namespaces/{s}", .{name}), "root-key", ""), &t);
            try expectStatus(201, try t.callWith(.PUT, "/v1/collections/streets", &as, streets), &t);
            try expectStatus(200, try t.callWith(.POST, "/v1/collections/streets/documents", &as, "{\"id\":\"1\",\"name\":\"Main Street\"}"), &t);
            try expectStatus(200, try t.callWith(.POST, "/v1/collections/streets/snapshot", &as, "{\"path\":\"daily\"}"), &t);
            try expectStatus(202, try t.callWith(.POST, "/dumps", &as, ""), &t);
            try testing.expect(Look.there(tmp.dir, try std.fmt.allocPrint(arena, "node/.snapshots/{s}/daily/streets/MANIFEST", .{name})));
        }
        before = try tmp.dir.readFileAlloc(io, "node/node.json", arena, .unlimited);

        // One that is made while its namespace is dropped is not left behind either.
        const entry = node.namespaces.get("acme").?.collections.get("streets").?;
        _ = entry.refs.fetchAdd(1, .acq_rel);
        {
            defer entry.release();
            try expectStatus(200, try t.call(.DELETE, "/v1/namespaces/acme", "root-key", ""), &t);
            try testing.expect(!Look.there(tmp.dir, "node/.snapshots/acme"));
            entry.writer.lockUncancelable(io);
            defer entry.writer.unlock(io);
            try testing.expectError(error.NotFound, node.snapshot(arena, entry, ".snapshots/acme/late/streets"));
        }
        node.chores.settle();
        try testing.expect(!Look.there(tmp.dir, "node/.snapshots/acme"));
        try testing.expectEqual(@as(usize, 0), try Look.dropped(tmp.dir));
        // Those of the others stay.
        for ([_][]const u8{ "acme2", "default" }) |name| {
            try testing.expect(Look.there(tmp.dir, try std.fmt.allocPrint(arena, "node/.snapshots/{s}/daily/streets/MANIFEST", .{name})));
        }
        try expectStatus(404, try t.call(.DELETE, "/v1/namespaces/acme", "root-key", ""), &t);

        // What one that is gone left behind goes when it is dropped again.
        try tmp.dir.createDirPath(io, "node/.snapshots/acme/old/streets");
        try expectStatus(401, try t.call(.DELETE, "/v1/namespaces/acme", "no-key", ""), &t);
        try testing.expect(Look.there(tmp.dir, "node/.snapshots/acme/old"));
        try expectStatus(200, try t.call(.DELETE, "/v1/namespaces/acme", "root-key", ""), &t);
        try testing.expect(!Look.there(tmp.dir, "node/.snapshots/acme"));
        // Another's are not reached by a name that is nearly its own, or that is a path.
        for ([_][]const u8{ "ACME2", "%2e%2e", "acme2%2fdaily" }) |name| {
            try expectStatus(404, try t.call(.DELETE, try std.fmt.allocPrint(arena, "/v1/namespaces/{s}", .{name}), "root-key", ""), &t);
        }
        try testing.expect(Look.there(tmp.dir, "node/.snapshots/acme2/daily/streets/MANIFEST"));
    }
    // A node that stopped in the middle: the snapshots were set aside and not deleted, and the
    // namespace was not yet written off.
    try tmp.dir.writeFile(io, .{ .sub_path = "node/node.json", .data = before });
    try tmp.dir.createDirPath(io, "node/.drop-acme-1/daily/streets");
    try tmp.dir.createDirPath(io, "node/.snapshots/acme/daily/streets");
    {
        const node = try Node.open(testing.allocator, io, tmp.dir, "node", options);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try testing.expectEqual(@as(usize, 0), try Look.dropped(tmp.dir));
        try expectStatus(200, try t.call(.DELETE, "/v1/namespaces/acme", "root-key", ""), &t);
        try testing.expect(!Look.there(tmp.dir, "node/.snapshots/acme"));
        try expectStatus(404, try t.call(.GET, "/v1/namespaces/acme", "root-key", ""), &t);
    }
}

test "only searches that were answered are counted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    const Count = struct {
        fn expect(want: u64, tester: *Tester) !void {
            const got = tester.node.namespaces.get(default_namespace).?.totalSearches();
            if (got == want) return;
            std.debug.print("{d} searches counted, not {d}, after: {s}\n", .{ got, want, tester.body });
            return error.TestUnexpectedCount;
        }
    };

    try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", "{\"id\":\"1\",\"name\":\"Main Street\",\"city\":\"Aarhus\",\"n\":3}"), &t);
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try Count.expect(1, &t);
    // An answer that was kept is an answer.
    try expectStatus(200, try t.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &t);
    try testing.expect(t.cached);
    try Count.expect(2, &t);
    try expectStatus(404, try t.call(.GET, "/v1/collections/nowhere/search?q=main", "root-key", ""), &t);
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/search?q=main&fields=nothing", "root-key", ""), &t);
    try expectStatus(400, try t.call(.GET, "/v1/collections/streets/search?q=main&filter=n%20%3E", "root-key", ""), &t);
    try expectStatus(400, try t.call(.POST, "/v1/collections/streets/search", "root-key", "{"), &t);
    try Count.expect(2, &t);

    // Typesense: each search of a multi-search is answered by itself, and a union as a whole.
    try expectStatus(201, try t.call(.POST, "/collections", "root-key", "{\"name\":\"films\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]}"), &t);
    try expectStatus(201, try t.call(.POST, "/collections/films/documents", "root-key", "{\"id\":\"1\",\"title\":\"Stalker\"}"), &t);
    try expectStatus(200, try t.call(.GET, "/collections/films/documents/search?q=stalker&query_by=title", "root-key", ""), &t);
    try Count.expect(3, &t);
    try expectStatus(404, try t.call(.GET, "/collections/nowhere/documents/search?q=stalker&query_by=title", "root-key", ""), &t);
    try testing.expectEqual(@as(u16, 404), try t.call(.GET, "/collections/films/documents/search?q=stalker&query_by=nothing", "root-key", ""));
    try Count.expect(3, &t);
    const good = "{\"collection\":\"films\",\"q\":\"stalker\",\"query_by\":\"title\"}";
    const bad = "{\"collection\":\"nowhere\",\"q\":\"stalker\",\"query_by\":\"title\"}";
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key", "{\"searches\":[" ++ good ++ "," ++ bad ++ "," ++ good ++ "]}"), &t);
    try Count.expect(5, &t);
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key", "{\"union\":true,\"searches\":[" ++ good ++ "," ++ bad ++ "]}"), &t);
    try testing.expect(t.has("\"code\":404"));
    try Count.expect(5, &t);
    try expectStatus(200, try t.call(.POST, "/multi_search", "root-key", "{\"union\":true,\"searches\":[" ++ good ++ "," ++ good ++ "]}"), &t);
    try Count.expect(7, &t);

    // Meilisearch: a multi-search is answered as a whole.
    try expectStatus(202, try t.call(.POST, "/indexes", "root-key", "{\"uid\":\"books\",\"primaryKey\":\"id\"}"), &t);
    try expectStatus(202, try t.call(.POST, "/indexes/books/documents", "root-key", "[{\"id\":1,\"title\":\"Roadside Picnic\"}]"), &t);
    for (0..2) |_| try expectStatus(200, try t.call(.POST, "/indexes/books/search", "root-key", "{\"q\":\"picnic\"}"), &t);
    try Count.expect(9, &t);
    try expectStatus(404, try t.call(.POST, "/indexes/nowhere/search", "root-key", "{\"q\":\"picnic\"}"), &t);
    try expectStatus(400, try t.call(.POST, "/indexes/books/search", "root-key", "{\"q\":\"picnic\",\"filter\":\"title = \"}"), &t);
    try expectStatus(400, try t.call(.POST, "/indexes/books/similar", "root-key", "{\"id\":1}"), &t);
    try Count.expect(9, &t);
    try expectStatus(404, try t.call(.POST, "/multi-search", "root-key", "{\"queries\":[{\"indexUid\":\"books\",\"q\":\"picnic\"},{\"indexUid\":\"nowhere\",\"q\":\"\"}]}"), &t);
    try expectStatus(404, try t.call(.POST, "/multi-search", "root-key", "{\"federation\":{},\"queries\":[{\"indexUid\":\"books\",\"q\":\"picnic\"},{\"indexUid\":\"nowhere\",\"q\":\"\"}]}"), &t);
    try Count.expect(9, &t);
    for ([_][]const u8{ "", "\"federation\":{}," }) |how| {
        var buf: [256]u8 = undefined;
        try expectStatus(200, try t.call(.POST, "/multi-search", "root-key", try std.fmt.bufPrint(&buf, "{{{s}\"queries\":[{{\"indexUid\":\"books\",\"q\":\"picnic\"}},{{\"indexUid\":\"books\",\"q\":\"road\"}}]}}", .{how})), &t);
    }
    try Count.expect(13, &t);
    try expectStatus(200, try t.call(.GET, "/v1/namespaces/default", "root-key", ""), &t);
    try testing.expect(t.has("\"searches\":13"));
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

test "a server that stops answers the write it has taken, and the next one has it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var tester = Tester.init(node);
    defer tester.deinit();
    try expectStatus(201, try tester.call(.PUT, "/v1/collections/streets", "root-key", streets), &tester);
    {
        var server = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.handler());
        try server.start();
        var stopped = false;
        defer if (!stopped) server.stop();
        const writing = try http.io.Stream.connect(http.Address.loopback(server.port));
        defer writing.close();
        const entry = node.namespaces.get(default_namespace).?.collections.get("streets").?;
        entry.writer.lockUncancelable(testing.io);
        var held = true;
        defer if (held) entry.writer.unlock(testing.io);
        const doc = "{\"id\":\"1\",\"name\":\"Main Road\",\"city\":\"Odense\",\"n\":4}";
        try writing.writeAll("POST /v1/collections/streets/documents HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer root-key\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{doc.len}) ++ "\r\n\r\n" ++ doc);
        // Until a writer has it, and waits for the collection.
        const taken = for (0..2000) |_| {
            node.writers.mutex.lock();
            const busy = std.mem.indexOfNone(u64, node.writers.active_lanes, &.{0}) != null;
            node.writers.mutex.unlock();
            if (busy) break true;
            http.io.sleepMs(1);
        } else false;
        try testing.expect(taken);

        const stopping = try std.Thread.spawn(.{}, http.Server.stop, .{&server});
        stopped = true;
        http.io.sleepMs(50);
        entry.writer.unlock(testing.io);
        held = false;
        var buf: [8192]u8 = undefined;
        const answer = readAnswer(writing, &buf);
        stopping.join();
        try testing.expect(std.mem.indexOf(u8, try answer, "\"put\":1") != null);
    }
    node.close();
    node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    tester.node = node;
    // What is open can be searched from the first request on.
    try expectStatus(200, try tester.call(.GET, "/v1/collections/streets/search?q=main", "root-key", ""), &tester);
    try testing.expect(tester.has("\"found\":1"));
    // And while it is, no other process gets as far as listening.
    try testing.expectError(error.CollectionInUse, Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false }));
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

/// Three nodes that talk to each other over real sockets, any of which can be stopped and
/// started again on what it left on disk.
const TestCluster = struct {
    const size = 3;
    const admin = "cluster-root";
    const dirs = [size][]const u8{ "node1", "node2", "node3" };

    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    ports: [size]u16,
    specs: [size]search.raft.PeerSpec,
    nodes: [size]?*Node = @splat(null),
    servers: [size]http.Server = undefined,
    raft: search.raft.Config,
    max_body: usize = 64 * 1024 * 1024,

    fn create(raft: search.raft.Config) !*TestCluster {
        const self = try testing.allocator.create(TestCluster);
        errdefer testing.allocator.destroy(self);
        self.* = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator), .ports = undefined, .specs = undefined, .raft = raft };
        var listeners: [size]http.io.Listener = undefined;
        for (0..size) |i| {
            listeners[i] = try http.io.Listener.listen(http.Address.loopback_any_port, .{});
            self.ports[i] = try listeners[i].port();
        }
        for (listeners) |l| l.close();
        for (0..size) |i| self.specs[i] = .{ .id = i + 1, .url = try std.fmt.allocPrint(self.arena.allocator(), "http://127.0.0.1:{d}", .{self.ports[i]}) };
        return self;
    }

    fn destroy(self: *TestCluster) void {
        for (0..size) |i| self.stop(i);
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn start(self: *TestCluster, i: usize) !void {
        var raft = self.raft;
        raft.node_id = i + 1;
        raft.peers = &self.specs;
        raft.election_timeout_ms = 1000;
        raft.heartbeat_interval_ms = 40;
        const node = try Node.open(testing.allocator, testing.io, self.tmp.dir, dirs[i], .{ .admin_key = admin, .sync = false, .writers = 2, .raft = raft });
        errdefer node.close();
        self.servers[i] = http.Server.init(testing.allocator, .{
            .address = http.Address.loopback(self.ports[i]),
            .threads = 2,
            .max_body_bytes = self.max_body,
            .request_timeout_ms = 10_000,
        }, node.handler());
        try self.servers[i].start();
        self.nodes[i] = node;
    }

    fn startAll(self: *TestCluster) !void {
        for (0..size) |i| try self.start(i);
    }

    fn stop(self: *TestCluster, i: usize) void {
        const node = self.nodes[i] orelse return;
        self.servers[i].stop();
        node.close();
        self.nodes[i] = null;
    }

    /// The node all that run take for the leader.
    fn leader(self: *TestCluster) !usize {
        const deadline = http.io.Deadline.fromNowMs(20_000);
        while (!deadline.expired()) : (http.io.sleepMs(20)) {
            var found: ?usize = null;
            var agree = true;
            for (self.nodes, 0..) |slot, i| if (slot) |node| {
                node.raft_lock.lockUncancelable(testing.io);
                defer node.raft_lock.unlock(testing.io);
                if (node.raft_node.role == .leader) {
                    if (found != null) agree = false;
                    found = i;
                }
            };
            const at = found orelse continue;
            for (self.nodes) |slot| if (slot) |node| {
                node.raft_lock.lockUncancelable(testing.io);
                defer node.raft_lock.unlock(testing.io);
                if (node.raft_node.leader_id != @as(u64, at + 1)) agree = false;
            };
            if (agree) return at;
        }
        return error.TestNoRaftLeader;
    }

    fn follower(self: *TestCluster) !usize {
        const at = try self.leader();
        for (self.nodes, 0..) |slot, i| if (slot != null and i != at) return i;
        return error.TestNoRaftFollower;
    }

    /// Waits until a node's log no longer has the entry at `index`.
    fn compactedPast(self: *TestCluster, i: usize, index: u64) !void {
        const node = self.nodes[i].?;
        const deadline = http.io.Deadline.fromNowMs(10_000);
        while (!deadline.expired()) : (http.io.sleepMs(20)) {
            node.raft_lock.lockUncancelable(testing.io);
            defer node.raft_lock.unlock(testing.io);
            if (node.raft_node.base_index >= index) return;
        }
        return error.TestNotCompacted;
    }

    /// The answer is good until the cluster is gone.
    fn ask(self: *TestCluster, i: usize, method: []const u8, target: []const u8, body: []const u8) !Node.PeerResponse {
        return Node.httpExchange(self.arena.allocator(), http.Address.loopback(self.ports[i]), method, target, "Bearer " ++ admin, null, "application/json", body, 10_000);
    }

    fn expect(self: *TestCluster, status: u16, i: usize, method: []const u8, target: []const u8, body: []const u8) ![]const u8 {
        const got = try self.ask(i, method, target, body);
        if (got.status != status) {
            std.debug.print("{s} {s} on node {d}: {d}, not {d}: {s}\n", .{ method, target, i + 1, got.status, status, got.body[0..@min(got.body.len, 400)] });
            return error.TestUnexpectedStatus;
        }
        return got.body;
    }

    /// The lines of an answer or the parts of a list in it, in one order whatever the node's,
    /// and without when a key was last used, which each node knows only of itself.
    fn sorted(self: *TestCluster, body: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        var lines: std.ArrayList([]const u8) = .empty;
        var split = std.mem.tokenizeAny(u8, body, "\n{}[]");
        while (split.next()) |line| if (!std.mem.eql(u8, line, ",")) {
            try lines.append(a, line[0 .. std.mem.indexOf(u8, line, ",\"last_used_at\":") orelse line.len]);
        };
        std.mem.sort([]const u8, lines.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return std.mem.join(a, "\n", lines.items);
    }

    /// Waits until every node that runs gives the same answer to each of `targets`.
    fn expectEqual(self: *TestCluster, targets: []const []const u8) !void {
        const deadline = http.io.Deadline.fromNowMs(20_000);
        for (targets) |target| next: while (true) : (http.io.sleepMs(25)) {
            var first: ?[]const u8 = null;
            var same = true;
            for (self.nodes, 0..) |slot, i| if (slot != null) {
                const got = try self.ask(i, "GET", target, "");
                const now = try std.fmt.allocPrint(self.arena.allocator(), "{d}\n{s}", .{ got.status, try self.sorted(got.body) });
                if (first) |it| {
                    if (!std.mem.eql(u8, it, now)) same = false;
                } else first = now;
            };
            if (same) break :next;
            if (deadline.expired()) {
                for (self.nodes, 0..) |slot, i| if (slot != null) {
                    const got = try self.ask(i, "GET", target, "");
                    std.debug.print("{s} on node {d}: {d}, {d} bytes: {s}\n", .{ target, i + 1, got.status, got.body.len, got.body[0..@min(got.body.len, 300)] });
                };
                return error.TestNodesDiffer;
            }
        };
    }
};

test "raft: a write that cannot be done is not said to be done" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const fi = try c.follower();
    _ = try c.expect(404, li, "POST", "/v1/collections/none/documents", "{\"id\":\"1\"}\n");
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    _ = try c.expect(409, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    _ = try c.expect(404, fi, "DELETE", "/v1/collections/books/documents/9", "");
    _ = try c.expect(404, li, "PUT", "/v1/aliases/lib", "{\"collection\":\"none\"}");
    const some = try c.expect(200, fi, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\nnot a document\n{\"title\":\"no id\"}\n");
    try testing.expect(std.mem.indexOf(u8, some, "\"put\":1,\"failed\":2") != null);
    try testing.expect(std.mem.indexOf(u8, some, "\"line\":2") != null);
    try c.expectEqual(&.{"/v1/collections/books/documents"});
}

test "raft: a write one node cannot do is not lost there" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const fi = try c.follower();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    try c.expectEqual(&.{"/v1/collections"});
    const entry = c.nodes[fi].?.namespaces.get("default").?.collections.get("books").?;
    // As a drive that went read-only.
    entry.collection.read_only = true;
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\n");
    http.io.sleepMs(500);
    _ = try c.expect(503, fi, "GET", "/ready", "");
    entry.collection.read_only = false;
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"2\",\"title\":\"Two\"}\n");
    try c.expectEqual(&.{"/v1/collections/books/documents"});
    _ = try c.expect(200, fi, "GET", "/ready", "");
}

test "raft: a node that missed writes past compaction comes back equal" {
    const c = try TestCluster.create(.{ .log_max_entries = 8, .log_keep_entries = 2 });
    defer c.destroy();
    try c.startAll();
    var li = try c.leader();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    _ = try c.expect(201, li, "PUT", "/v1/collections/gone", "{\"fields\":[\"title\"]}");
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"before\",\"title\":\"Before\"}\n");
    try c.expectEqual(&.{ "/v1/collections", "/v1/collections/books/documents" });
    const away = try c.follower();
    c.stop(away);

    li = try c.leader();
    _ = try c.expect(201, li, "PUT", "/v1/namespaces/acme", "{\"max_documents\":3}");
    const made = try c.expect(201, li, "POST", "/v1/keys", "{\"namespace\":\"acme\",\"role\":\"write\"}");
    for (0..40) |n| {
        const line = try std.fmt.allocPrint(c.arena.allocator(), "{{\"id\":\"{d}\",\"title\":\"Number {d}\"}}\n", .{ n, n });
        _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", line);
    }
    _ = try c.expect(200, li, "DELETE", "/v1/collections/books/documents/before", "");
    _ = try c.expect(200, li, "DELETE", "/v1/collections/gone", "");
    _ = try c.expect(200, li, "PUT", "/v1/aliases/lib", "{\"collection\":\"books\"}");
    try c.compactedPast(li, 30);

    // It is sent the collections themselves, and then what is written while that goes on.
    try c.start(away);
    for (40..60) |n| {
        const line = try std.fmt.allocPrint(c.arena.allocator(), "{{\"id\":\"{d}\",\"title\":\"Number {d}\"}}\n", .{ n, n });
        _ = try c.expect(200, try c.leader(), "POST", "/v1/collections/books/documents", line);
    }
    const all = [_][]const u8{ "/v1/collections/books/documents?limit=10000", "/v1/collections/lib/search?q=number&limit=100", "/v1/aliases", "/v1/keys" };
    try c.expectEqual(&all);
    try testing.expectEqual(@as(usize, 60), std.mem.count(u8, try c.expect(200, away, "GET", all[0], ""), "\n"));
    _ = try c.expect(404, away, "GET", "/v1/collections/gone", "");
    _ = try c.expect(200, away, "GET", "/v1/namespaces/acme", "");
    {
        // A key that was made meanwhile is one there too.
        const at = std.mem.indexOf(u8, made, "\"key\":\"").? + 7;
        const key = made[at..][0..std.mem.indexOfScalar(u8, made[at..], '"').?];
        const got = try Node.httpExchange(c.arena.allocator(), http.Address.loopback(c.ports[away]), "GET", "/v1/collections", try std.fmt.allocPrint(c.arena.allocator(), "Bearer {s}", .{key}), null, "", "", 5000);
        try testing.expectEqual(@as(u16, 200), got.status);
    }

    // It is as good a node as the others now: it takes writes, and has all of it when it is
    // started again.
    _ = try c.expect(200, away, "POST", "/v1/collections/books/documents", "{\"id\":\"after\",\"title\":\"After\"}\n");
    try c.expectEqual(&all);
    for (0..TestCluster.size) |i| c.stop(i);
    try c.startAll();
    _ = try c.leader();
    try c.expectEqual(&all);
    try testing.expectEqual(@as(usize, 61), std.mem.count(u8, try c.expect(200, away, "GET", all[0], ""), "\n"));
}

test "raft: a node that was stopped as it took up what it was sent goes on with it" {
    const c = try TestCluster.create(.{ .log_max_entries = 8, .log_keep_entries = 2 });
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const away = try c.follower();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    try c.expectEqual(&.{"/v1/collections"});
    c.stop(away);
    for (0..20) |n| {
        const line = try std.fmt.allocPrint(c.arena.allocator(), "{{\"id\":\"{d}\",\"title\":\"Number {d}\"}}\n", .{ n, n });
        _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", line);
    }
    const a = c.arena.allocator();
    const manifest = try c.nodes[li].?.raftShipment(a, 1);
    // All of it had come in, and some of the old was gone.
    var from = try c.tmp.dir.openDir(testing.io, TestCluster.dirs[li], .{});
    defer from.close(testing.io);
    var to = try c.tmp.dir.openDir(testing.io, TestCluster.dirs[away], .{});
    defer to.close(testing.io);
    const ship = try std.json.parseFromSliceLeaky(Node.Shipment, a, manifest, .{});
    try testing.expect(ship.files.len > 0);
    for (ship.files) |file| {
        try to.createDirPath(testing.io, try std.fmt.allocPrint(a, Node.incoming_dir ++ "/{s}", .{std.fs.path.dirname(file.path).?}));
        _ = try search.snapshot.copyFile(testing.io, from, try std.fmt.allocPrint(a, Node.ship_dir ++ "/{s}", .{file.path}), to, try std.fmt.allocPrint(a, Node.incoming_dir ++ "/{s}", .{file.path}), false);
    }
    try to.writeFile(testing.io, .{ .sub_path = Node.incoming_whole, .data = manifest });
    try to.deleteFile(testing.io, "default/books/MANIFEST");
    try c.start(away);
    try testing.expect(c.nodes[away].?.raft_node.base_index >= ship.index);
    try testing.expect(c.nodes[away].?.namespaces.get("default").?.collections.contains("books"));
    try c.expectEqual(&.{ "/v1/collections/books/documents", "/ready" });
}

test "raft: a node that lost some of what it had is sent it again" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const hurt = try c.follower();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\n");
    try c.expectEqual(&.{"/v1/collections/books/documents"});
    c.stop(hurt);
    {
        var dir = try c.tmp.dir.openDir(testing.io, TestCluster.dirs[hurt], .{});
        defer dir.close(testing.io);
        try dir.writeFile(testing.io, .{ .sub_path = "default/books/MANIFEST", .data = "rubbish" });
    }
    try c.start(hurt);
    // Nothing need be written for it to be seen to.
    try c.expectEqual(&.{ "/v1/collections/books/documents", "/ready" });
    _ = try c.expect(200, hurt, "GET", "/v1/collections/books/documents/1", "");
}

test "raft: a node takes up nothing until it has noted that it does" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const fi = try c.follower();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\n");
    try c.expectEqual(&.{"/v1/collections/books/documents"});
    // The mark cannot be made, as when the disk is full, and it says that it needs all.
    var dir = try c.tmp.dir.openDir(testing.io, TestCluster.dirs[fi], .{});
    defer dir.close(testing.io);
    try dir.createDirPath(testing.io, Node.resync_name);
    c.nodes[fi].?.raftNeedAll();
    // It was sent everything, and has refused to take it up.
    const deadline = http.io.Deadline.fromNowMs(10_000);
    while (true) : (http.io.sleepMs(20)) {
        try testing.expect(!deadline.expired());
        const node = c.nodes[li].?;
        node.raft_lock.lockUncancelable(testing.io);
        defer node.raft_lock.unlock(testing.io);
        if (node.raft_node.peer(fi + 1).?.trouble) |err| if (err == error.PeerRefused) break;
    }
    _ = try c.expect(200, fi, "GET", "/v1/collections/books/documents/1", "");
    try dir.access(testing.io, "default/books/MANIFEST", .{});
    try testing.expectError(error.FileNotFound, dir.access(testing.io, Node.incoming_whole, .{}));
    _ = try c.expect(503, fi, "GET", "/ready", "");

    try dir.deleteDir(testing.io, Node.resync_name);
    _ = try c.expect(200, try c.leader(), "POST", "/v1/collections/books/documents", "{\"id\":\"2\",\"title\":\"Two\"}\n");
    try c.expectEqual(&.{ "/v1/collections/books/documents", "/ready" });
    try testing.expectError(error.FileNotFound, dir.access(testing.io, Node.resync_name, .{}));
}

test "raft: a leader that cannot apply a write says so and lets another lead" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    const entry = c.nodes[li].?.namespaces.get("default").?.collections.get("books").?;
    entry.collection.read_only = true;
    const said = try c.expect(500, li, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\n");
    try testing.expect(std.mem.indexOf(u8, said, "not_applied") != null);
    _ = try c.expect(503, li, "GET", "/ready", "");
    try testing.expect(std.mem.indexOf(u8, try c.expect(200, li, "GET", "/v1/raft/status", ""), "\"error\":\"ReadOnly\"") != null);
    const deadline = http.io.Deadline.fromNowMs(10_000);
    var next = try c.leader();
    while (next == li and !deadline.expired()) : (next = try c.leader()) http.io.sleepMs(20);
    try testing.expect(next != li);
    _ = try c.expect(200, next, "POST", "/v1/collections/books/documents", "{\"id\":\"2\",\"title\":\"Two\"}\n");
    _ = try c.expect(200, next, "GET", "/v1/collections/books/documents/1", "");
    entry.collection.read_only = false;
    try c.expectEqual(&.{ "/v1/collections/books/documents", "/ready" });
}

test "raft: a node is not started on data that is not its cluster's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alone = Options{ .admin_key = "root-key", .sync = false, .writers = 0 };
    var clustered = alone;
    clustered.raft = .{ .node_id = 1 };
    {
        var node = try Node.open(testing.allocator, testing.io, tmp.dir, "alone", alone);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(201, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
    }
    try testing.expectError(error.NotEmptyForCluster, Node.open(testing.allocator, testing.io, tmp.dir, "alone", clustered));
    for (0..2) |round| {
        // One node is a cluster of its own, and has all it was given when it starts again.
        var node = try Node.open(testing.allocator, testing.io, tmp.dir, "clustered", clustered);
        defer node.close();
        var t = Tester.init(node);
        defer t.deinit();
        try expectStatus(if (round == 0) 201 else 409, try t.call(.PUT, "/v1/collections/streets", "root-key", streets), &t);
        try expectStatus(200, try t.call(.POST, "/v1/collections/streets/documents", "root-key", if (round == 0) "{\"id\":\"1\",\"name\":\"Main\"}" else "{\"id\":\"2\",\"name\":\"High\"}"), &t);
        try expectStatus(200, try t.call(.GET, "/v1/collections/streets", "root-key", ""), &t);
        try testing.expect(t.has(if (round == 0) "\"documents\":1" else "\"documents\":2"));
    }
    try testing.expectError(error.ClusterNode, Node.open(testing.allocator, testing.io, tmp.dir, "clustered", alone));
    clustered.raft.node_id = 2;
    try testing.expectError(error.OtherRaftNode, Node.open(testing.allocator, testing.io, tmp.dir, "clustered", clustered));
}

test "raft: writes by every API reach every node or are refused" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    try c.startAll();
    const li = try c.leader();
    const fi = try c.follower();
    _ = try c.expect(201, fi, "PUT", "/v1/namespaces/acme", "{\"max_collections\":2}");
    _ = try c.expect(201, fi, "POST", "/v1/keys", "{\"namespace\":\"acme\",\"role\":\"write\"}");
    try c.expectEqual(&.{ "/v1/keys", "/v1/namespaces" });
    _ = try c.expect(501, li, "POST", "/collections", "{\"name\":\"ts\",\"fields\":[{\"name\":\"a\",\"type\":\"string\"}]}");
    _ = try c.expect(501, li, "POST", "/indexes", "{\"uid\":\"ms\"}");
    _ = try c.expect(501, fi, "POST", "/keys", "{\"description\":\"k\",\"actions\":[\"*\"],\"collections\":[\"*\"]}");
    _ = try c.expect(501, fi, "PUT", "/aliases/a", "{\"collection_name\":\"b\"}");
    _ = try c.expect(200, fi, "GET", "/collections", "");
    try c.expectEqual(&.{ "/v1/collections", "/v1/keys", "/v1/aliases" });

    // Limits hold on every node alike, and what goes with a namespace goes from all.
    const a = c.arena.allocator();
    for ([_]u16{ 201, 201, 403 }, 0..) |want, n| {
        const got = try Node.httpExchange(a, http.Address.loopback(c.ports[n]), "PUT", try std.fmt.allocPrint(a, "/v1/collections/c{d}", .{n}), "Bearer " ++ TestCluster.admin, "acme", "application/json", "{\"fields\":[\"t\"]}", 5000);
        try testing.expectEqual(want, got.status);
    }
    _ = try c.expect(200, fi, "DELETE", "/v1/namespaces/acme", "");
    try c.expectEqual(&.{ "/v1/keys", "/v1/namespaces" });
    _ = try c.expect(404, fi, "GET", "/v1/namespaces/acme", "");
}

test "raft: no one write keeps the others from being replicated" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    c.max_body = 1024 * 1024;
    c.raft.max_entry_bytes = c.max_body - 16 * 1024;
    try c.startAll();
    const li = try c.leader();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    // What no peer could be sent is not taken on.
    const huge = try c.arena.allocator().alloc(u8, c.max_body);
    @memset(huge, '\n');
    _ = try c.expect(413, li, "POST", "/v1/collections/books/documents", huge);
    // Rubbish in the log is refused by every node, and is passed over.
    for ([_][]const u8{ "create_collection", "put_namespace", "put_key", "set_alias", "upsert_doc" }) |kind| {
        _ = try c.expect(200, li, "POST", "/v1/raft/propose", try std.fmt.allocPrint(c.arena.allocator(), "{{\"kind\":\"{s}\",\"collection\":\"../x\",\"payload\":\"rubbish\"}}", .{kind}));
    }
    // Bytes that are not text, and a body that only just fits.
    _ = try c.ask(li, "POST", "/v1/collections/books/documents", "{\"id\":\"x\",\"title\":\"\xff\xfe\"}\n");
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"1\",\"title\":\"One\"}\n");
    const big = try c.arena.allocator().alloc(u8, 1000 * 1000);
    @memset(big, '\n');
    const doc = "{\"id\":\"2\",\"title\":\"Two\"}";
    @memcpy(big[0..doc.len], doc);
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", big);
    _ = try c.expect(200, li, "POST", "/v1/collections/books/documents", "{\"id\":\"3\",\"title\":\"Three\"}\n");
    try c.expectEqual(&.{"/v1/collections/books/documents"});
}

test "raft: a node that was away is sent large writes it missed, one message at a time" {
    const c = try TestCluster.create(.{});
    defer c.destroy();
    c.max_body = 1024 * 1024;
    c.raft.max_entry_bytes = c.max_body - 16 * 1024;
    try c.startAll();
    const li = try c.leader();
    _ = try c.expect(201, li, "PUT", "/v1/collections/books", "{\"fields\":[\"title\"]}");
    try c.expectEqual(&.{"/v1/collections"});
    const away = try c.follower();
    c.stop(away);
    // Each fits in a message, and all of them do not.
    for (0..5) |n| {
        const body = try c.arena.allocator().alloc(u8, 400 * 1000);
        @memset(body, '\n');
        _ = try std.fmt.bufPrint(body, "{{\"id\":\"{d}\",\"title\":\"Large\"}}", .{n});
        _ = try c.expect(200, try c.leader(), "POST", "/v1/collections/books/documents", body);
    }
    try c.start(away);
    try c.expectEqual(&.{"/v1/collections/books/documents"});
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

/// What a collection made by the node's own API can say that no declaration can.
pub const NativeBench = struct {
    b: Bench,
    arena: std.heap.ArenaAllocator,

    pub const documents =
        \\{"sku":"k1","title":"running lanterns","kind":"a","price":3,"brand":"acme","e":[1,0]}
        \\{"sku":"k2","title":"copper pots","kind":"b","price":1,"brand":"zeta","e":[0,1]}
    ;
    /// Everything of its description but what a test changes.
    pub const made_id = "\"id\":\"sku\"";
    pub const made_vectors = "\"vectors\":[{\"name\":\"e\",\"dims\":2,\"metric\":\"dot\",\"quantization\":\"f32\",\"m\":8,\"ef_construction\":64}]";
    pub const made_text = "\"text\":{\"split\":\"whitespace\",\"separators\":\"_\",\"symbols\":\"+\",\"stem\":\"en\",\"cjk_bigrams\":true,";
    pub const kept = [_][]const u8{ made_id, made_vectors, made_text };

    pub fn init(self: *NativeBench, with_documents: bool, set: Set) !void {
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena.deinit();
        try self.b.init();
        errdefer self.b.deinit();
        try self.b.ask(201, .PUT, "/v1/collections/c",
            \\{"id":"sku","fields":["title"],"columns":[{"name":"kind","type":"keyword"},{"name":"price","type":"int"}],
            \\"vectors":[{"name":"e","dims":2,"metric":"dot","quantization":"f32","m":8,"ef_construction":64}],
            \\"text":{"split":"whitespace","separators":"_","symbols":"+","stem":"en","cjk_bigrams":true}}
        );
        if (with_documents) try self.b.ask(200, .POST, "/v1/collections/c/documents", documents);
        switch (set) {
            .none => {},
            .synonyms => {
                try self.b.ask(200, .PUT, "/synonym_sets/s", "{\"items\":[{\"id\":\"a\",\"synonyms\":[\"lamp\",\"lantern\"]}]}");
                try self.b.ask(200, .PATCH, "/collections/c", "{\"synonym_sets\":[\"s\"]}");
            },
            .curations => {
                try self.b.ask(200, .PUT, "/curation_sets/s", "{\"items\":[{\"id\":\"r\",\"rule\":{\"query\":\"lamp\",\"match\":\"exact\"},\"replace_query\":\"lantern\"}]}");
                try self.b.ask(200, .PATCH, "/collections/c", "{\"curation_sets\":[\"s\"]}");
            },
        }
    }

    pub fn deinit(self: *NativeBench) void {
        self.b.deinit();
        self.arena.deinit();
    }

    pub fn reopen(self: *NativeBench) !void {
        self.b.t.deinit();
        self.b.node.close();
        self.b.node = try Node.open(testing.allocator, testing.io, self.b.tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
        self.b.t = Tester.init(self.b.node);
    }

    /// That it is described with each of `parts`.
    pub fn described(self: *NativeBench, parts: []const []const u8) !void {
        try self.b.ask(200, .GET, "/v1/collections/c", "");
        for (parts) |part| if (!self.b.t.has(part)) {
            std.debug.print("not described with {s}\n{s}\n", .{ part, self.b.t.body });
            return error.TestUnexpectedResult;
        };
    }

    /// That documents are kept, written and found as before, and the set is still read.
    pub fn works(self: *NativeBench, with_documents: bool, set: Set) !void {
        const b = &self.b;
        if (!with_documents) {
            try b.ask(200, .GET, "/v1/collections/c", "");
            try testing.expect(b.t.has("\"documents\":0"));
            try b.ask(200, .POST, "/v1/collections/c/documents", documents);
        }
        try b.ask(200, .POST, "/v1/collections/c/documents", "{\"sku\":\"k3\",\"title\":\"glass bowl\",\"kind\":\"b\",\"price\":2,\"brand\":\"acme\",\"e\":[0.5,0.5]}");
        try b.ask(200, .GET, "/v1/collections/c", "");
        try testing.expect(b.t.has("\"documents\":3"));
        for ([_][]const u8{ "k1", "k2", "k3" }) |sku| {
            try b.ask(200, .GET, try std.fmt.allocPrint(self.arena.allocator(), "/v1/collections/c/documents/{s}", .{sku}), "");
        }
        try b.ask(200, .POST, "/v1/collections/c/search", "{\"q\":\"run\"}");
        try testing.expect(b.t.has("\"k1\"") and !b.t.has("\"k2\""));
        try b.ask(200, .POST, "/v1/collections/c/search", "{\"vector\":{\"field\":\"e\",\"values\":[0,1],\"k\":1}}");
        try testing.expect(b.t.has("\"k2\"") and !b.t.has("\"k1\""));
        try self.reads(set);
    }

    pub fn reads(self: *NativeBench, set: Set) !void {
        const b = &self.b;
        try b.ask(200, .GET, "/collections/c", "");
        switch (set) {
            .none => return,
            .synonyms => try testing.expect(b.t.has("\"synonym_sets\":[\"s\"]")),
            .curations => try testing.expect(b.t.has("\"curation_sets\":[\"s\"]")),
        }
        try b.ask(200, .GET, "/collections/c/documents/search?q=lamp&query_by=title", "");
        try testing.expect(b.t.has("\"found\":1") and b.t.has("\"k1\""));
    }

    pub const Set = enum { none, synonyms, curations };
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

test "a search after many writes has the tables of ids let go of, and every id is found after" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/c", streets);
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"first\",\"name\":\"Main\"}");
    const entry = b.node.namespaces.get("default").?.collections.get("c").?;
    try entry.collection.flush();
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(testing.allocator);
    for (0..5000) |i| try lines.print(testing.allocator, "{{\"id\":\"{d}\",\"name\":\"Road {d}\"}}\n", .{ i, i });
    try b.ask(200, .POST, "/v1/collections/c/documents", lines.items);
    try testing.expect(entry.collection.hasIdleIds());
    try b.ask(200, .GET, "/v1/collections/c/search?q=main", "");
    b.node.chores.settle();
    try testing.expect(!entry.collection.hasIdleIds());
    try entry.collection.flush();
    entry.collection.restIds();
    for ([_][]const u8{ "first", "0", "2500", "4999" }) |id| {
        var buf: [64]u8 = undefined;
        try b.ask(200, .GET, try std.fmt.bufPrint(&buf, "/v1/collections/c/documents/{s}", .{id}), "");
    }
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
    // No `commit` after this: it would take up a merge that is done already.
    try entry.collection.flush();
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

test "a key is used from where it is for and from nowhere else, by every API and with what is made of it" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.node.options.trusted_proxies = "127.0.0.1";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const memberOf = struct {
        fn memberOf(arena: Allocator, body: []const u8, name: []const u8) ![]const u8 {
            const made = try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, body), .{});
            return made.object.get(name).?.string;
        }
    }.memberOf;
    try b.ask(201, .PUT, "/v1/collections/c", "{\"fields\":[\"t\"]}");
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"t\":\"word\"}");
    for ([_][]const u8{ "{\"allowed_ips\":[\"here\"]}", "{\"allowed_ips\":[\"10.0.0.0/33\"]}", "{\"allowed_origins\":[\"*\"]}", "{\"allowed_origins\":[\"app.example.com\"]}" }) |bad| {
        try b.ask(400, .POST, "/v1/keys", bad);
        try testing.expect(b.t.has("allowed_origins"));
    }
    const search_url = "/v1/collections/c/search?q=word";

    // By address, for the node's own API.
    try b.ask(201, .POST, "/v1/keys", "{\"role\":\"write\",\"allowed_ips\":[\"203.0.113.0/24\",\"2001:db8::/32\"]}");
    try testing.expect(b.t.has("\"allowed_ips\":[\"203.0.113.0/24\",\"2001:db8::/32\"]"));
    const by_ip = try memberOf(a, b.t.body, "key");
    const Ask = struct { u16, ?[]const u8, []const u8 };
    const asks = [_]Ask{
        .{ 200, "203.0.113.9", "" },             .{ 403, "198.51.100.1", "" },
        .{ 403, "198.51.100.1", "203.0.113.9" }, .{ 200, "127.0.0.1", "203.0.113.9" },
        .{ 200, "127.0.0.1", "2001:db8::7" },    .{ 403, "127.0.0.1", "203.0.113.9, 198.51.100.1" },
        .{ 403, "127.0.0.1", "" },               .{ 403, null, "203.0.113.9" },
        .{ 403, "127.0.0.1", "unknown" },
    };
    for (0..2) |round| for (asks) |ask| {
        const token = if (round == 0) by_ip else try scopedKey(a, by_ip, "{\"filter\":\"\"}");
        const headers = [_]http.Header{ .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) }, .{ .name = "X-Forwarded-For", .value = ask[2] } };
        b.t.from = ask[1];
        try expectStatus(ask[0], try b.t.callWith(.GET, search_url, headers[0..if (ask[2].len > 0) 2 else 1], ""), &b.t);
        if (round == 0) try expectStatus(ask[0], try b.t.callWith(.POST, "/v1/collections/c/documents", headers[0..if (ask[2].len > 0) 2 else 1], "{\"id\":\"1\",\"t\":\"word\"}"), &b.t);
    };
    b.t.from = "198.51.100.1";
    try expectStatus(403, try b.t.call(.GET, search_url, by_ip, ""), &b.t);
    try testing.expect(b.t.has("This key may not be used from 198.51.100.1."));

    // By origin, for the Typesense API and what is signed with its key.
    b.t.from = null;
    try b.ask(201, .POST, "/keys", "{\"actions\":[\"documents:search\"],\"collections\":[\"*\"],\"allowed_origins\":[\"https://*.example.com\"]}");
    try testing.expect(b.t.has("\"allowed_origins\":[\"https://*.example.com\"]"));
    const by_origin = try memberOf(a, b.t.body, "value");
    const signed = try typesense.scopedKey(a, by_origin, "{\"filter_by\":\"id:=1\"}");
    for ([_][]const u8{ by_origin, signed }) |token| for ([_]struct { u16, ?[]const u8 }{
        .{ 200, "https://app.example.com" }, .{ 403, "https://example.org" }, .{ 403, "null" }, .{ 403, null },
    }) |ask| {
        const headers = [_]http.Header{ .{ .name = "X-TYPESENSE-API-KEY", .value = token }, .{ .name = "Origin", .value = ask[1] orelse "" } };
        try expectStatus(ask[0], try b.t.callWith(.GET, "/collections/c/documents/search?q=word&query_by=t", headers[0..if (ask[1] != null) 2 else 1], ""), &b.t);
    };

    // A key that is limited makes only such as are too, and sees and drops no other.
    try b.ask(201, .POST, "/keys", "{\"actions\":[\"*\"],\"collections\":[\"*\"],\"allowed_ips\":[\"203.0.113.0/24\"]}");
    const boss = try memberOf(a, b.t.body, "value");
    b.t.from = "203.0.113.5";
    try expectStatus(403, try b.t.call(.POST, "/keys", boss, "{\"actions\":[\"*\"],\"collections\":[\"*\"],\"allowed_ips\":[\"0.0.0.0/0\"]}"), &b.t);
    try expectStatus(201, try b.t.call(.POST, "/keys", boss, "{\"actions\":[\"*\"],\"collections\":[\"*\"]}"), &b.t);
    try testing.expect(b.t.has("\"allowed_ips\":[\"203.0.113.0/24\"]"));
    const made = [_]http.Header{ .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{boss}) }, .{ .name = "X-Meilisearch-Client", .value = "t" } };
    try expectStatus(201, try b.t.callWith(.POST, "/keys", &made, "{\"actions\":[\"search\"],\"indexes\":[\"*\"],\"expiresAt\":null}"), &b.t);
    const of_boss = try memberOf(a, b.t.body, "key");
    const uid = try memberOf(a, b.t.body, "uid");
    const tenant = try meilisearch.makeTenantToken(a, of_boss, try std.fmt.allocPrint(a, "{{\"apiKeyUid\":\"{s}\",\"searchRules\":[\"*\"]}}", .{uid}));
    try expectStatus(200, try b.t.call(.GET, "/keys", boss, ""), &b.t);
    try testing.expectEqual(2, std.mem.count(u8, b.t.body, "\"value_prefix\""));

    // It is still so when the node is opened again.
    b.node.close();
    b.node = try Node.open(testing.allocator, testing.io, b.tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    b.t.node = b.node;
    for ([_][]const u8{ of_boss, tenant }) |token| {
        b.t.from = "203.0.113.5";
        try expectStatus(200, try b.t.call(.GET, "/indexes/c/search?q=word", token, ""), &b.t);
        b.t.from = "203.0.114.5";
        try expectStatus(403, try b.t.call(.GET, "/indexes/c/search?q=word", token, ""), &b.t);
    }
}

test "a search shows the words it found, where that is asked for" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/c", "{\"fields\":[\"title\",\"tags\",\"body\"],\"vectors\":[{\"name\":\"e\",\"dims\":2}]}");
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"title\":\"Seven Samurai\",\"tags\":[\"drama\",\"samurai film\"],\"body\":\"one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty samurai a b c d e f g h i j k l\",\"e\":[1,0]}\n{\"id\":\"2\",\"title\":\"A \\\"samurai\\\" sword\"}");
    const url = "/v1/collections/c/search";
    try b.ask(200, .GET, url ++ "?q=samurai", "");
    try testing.expect(!b.t.has("highlight"));
    // As far as it was typed, in the fields that have it and no others.
    try b.ask(200, .GET, url ++ "?q=samu&highlight=title", "");
    try testing.expect(b.t.has("\"highlight\":{\"title\":{\"matched_tokens\":[\"Samu\"],\"snippet\":\"Seven <mark>Samu</mark>rai\"}}"));
    try testing.expect(b.t.has("\"snippet\":\"A \\\"<mark>samu</mark>rai\\\" sword\""));
    // A list has one for each of its texts, and a long text is shown around the word.
    try b.ask(200, .POST, url, "{\"q\":\"samurai\",\"prefix\":false,\"highlight\":\"*\",\"highlight_start\":\"[\",\"highlight_end\":\"]\"}");
    try testing.expect(b.t.has("{\"matched_tokens\":[],\"snippet\":\"drama\"},{\"matched_tokens\":[\"samurai\"],\"snippet\":\"[samurai] film\"}"));
    try testing.expect(b.t.has("\"snippet\":\"seventeen eighteen nineteen twenty [samurai] a b c d\""));
    // With a typo, beside another search's fields, and with a vector.
    try b.ask(200, .POST, url, "{\"q\":\"samurau\",\"fields\":\"title\",\"highlight\":\"*\"}");
    try testing.expect(b.t.has("Seven <mark>Samurai</mark>") and !b.t.has("\"tags\":[{\"matched"));
    try b.ask(200, .POST, url, "{\"q\":\"samurai\",\"highlight\":\"title\",\"vector\":{\"field\":\"e\",\"values\":[1,0]}}");
    try testing.expect(b.t.has("Seven <mark>Samurai</mark>") and b.t.has("hybrid_score"));
    try b.ask(400, .GET, url ++ "?q=a&highlight=nothing", "");
    try testing.expect(b.t.has("There is no field `nothing`."));
    // With nothing asked for there is nothing to show.
    try b.ask(200, .GET, url ++ "?q=&highlight=*", "");
    try testing.expect(b.t.has("\"highlight\":{}"));
}

test "a search by the node's own API goes by the collection's synonyms and curations" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const url = "/v1/collections/shop/search";
    try b.ask(201, .POST, "/collections", "{\"name\":\"shop\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"},{\"name\":\"brand\",\"type\":\"string\",\"facet\":true},{\"name\":\"price\",\"type\":\"int32\"}]}");
    for ([_][]const u8{
        "{\"id\":\"1\",\"title\":\"red sneakers\",\"brand\":\"a\",\"price\":30}",  "{\"id\":\"2\",\"title\":\"blue trainers\",\"brand\":\"b\",\"price\":20}",
        "{\"id\":\"3\",\"title\":\"running shoes\",\"brand\":\"a\",\"price\":10}", "{\"id\":\"4\",\"title\":\"wool socks\",\"brand\":\"b\",\"price\":5}",
    }) |doc| try b.ask(201, .POST, "/collections/shop/documents", doc);
    try b.ask(200, .GET, url ++ "?q=sneakers", "");
    try testing.expect(b.t.has("\"found\":1,"));

    // Changed sets are gone by at once, also where an answer was kept.
    try b.ask(200, .PUT, "/synonym_sets/words", "{\"items\":[{\"id\":\"s\",\"synonyms\":[\"sneakers\",\"trainers\",\"running shoes\"]}]}");
    try b.ask(200, .PATCH, "/collections/shop", "{\"synonym_sets\":[\"words\"]}");
    try b.ask(200, .GET, url ++ "?q=sneakers&highlight=title&sort=price", "");
    try testing.expect(b.t.has("\"found\":3,") and b.t.has("blue <mark>trainers</mark>") and b.t.has("<mark>running</mark> <mark>shoes</mark>"));
    try b.ask(200, .GET, url ++ "?q=sneakers&synonyms=false", "");
    try testing.expect(b.t.has("\"found\":1,"));

    try b.ask(200, .PUT, "/curation_sets/rules",
        \\{"items":[
        \\ {"id":"pin","rule":{"query":"socks","match":"exact"},"includes":[{"id":"3","position":1}]},
        \\ {"id":"hide","rule":{"query":"sneakers","match":"exact"},"excludes":[{"id":"1"}],"sort_by":"price:asc"},
        \\ {"id":"brand","rule":{"query":"{brand} brand","match":"exact"},"filter_by":"brand:={brand}","remove_matched_tokens":true,"sort_by":"price:desc"},
        \\ {"id":"new","rule":{"query":"footwear","match":"exact"},"replace_query":"trainers"}
        \\]}
    );
    try b.ask(200, .PATCH, "/collections/shop", "{\"curation_sets\":[\"rules\"]}");
    const idsOf = struct {
        fn idsOf(t: *Tester, buf: []u8) ![]const u8 {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), t.body, .{});
            var len: usize = 0;
            for (answer.object.get("hits").?.array.items) |hit| {
                const id = hit.object.get("document").?.object.get("id").?.string;
                @memcpy(buf[len..][0..id.len], id);
                len += id.len;
            }
            return buf[0..len];
        }
    }.idsOf;
    var buf: [64]u8 = undefined;
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "?q=socks", "34", 2 },
        .{ "?q=socks&limit=1", "3", 2 },
        .{ "?q=socks&limit=1&offset=1", "4", 2 },
        .{ "?q=socks&curations=false", "4", 1 },
        .{ "?q=sneakers", "32", 2 },
        .{ "?q=sneakers&sort=-price", "23", 2 },
        .{ "?q=sneakers&filter=price+%3E+15", "2", 1 },
        .{ "?q=a+brand", "13", 2 },
        .{ "?q=footwear&synonyms=false", "2", 1 },
        .{ "?q=wool", "4", 1 },
    }) |one| {
        var target: [128]u8 = undefined;
        try b.ask(200, .GET, try std.fmt.bufPrint(&target, "{s}{s}", .{ url, one[0] }), "");
        try testing.expectEqualStrings(one[1], try idsOf(&b.t, &buf));
        var found: [32]u8 = undefined;
        try testing.expect(b.t.has(try std.fmt.bufPrint(&found, "\"found\":{d},", .{one[2]})));
    }
    try b.ask(200, .GET, url ++ "?q=socks", "");
    try testing.expectEqual(1, std.mem.count(u8, b.t.body, "\"curated\":true"));
    // The groups of a page say where their documents are in it.
    try b.ask(200, .GET, url ++ "?q=socks&group_by=brand&limit=1&offset=1", "");
    try testing.expectEqualStrings("4", try idsOf(&b.t, &buf));

    // What a scoped key leaves out is not shown for being pinned.
    try b.ask(201, .POST, "/v1/keys", "{\"role\":\"search\"}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const token = try scopedKey(a, try keyOf(a, b.t.body), "{\"filter\":\"brand = b\"}");
    try expectStatus(200, try b.t.call(.GET, url ++ "?q=socks", token, ""), &b.t);
    try testing.expectEqualStrings("4", try idsOf(&b.t, &buf));

    // And the Typesense API answers as it did.
    try b.ask(200, .GET, "/collections/shop/documents/search?q=socks&query_by=title", "");
    try testing.expect(b.t.has("\"found\":2,") and b.t.has("\"curated\":true"));
}

test "when a key was last used is told, and is still known after a restart" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try b.ask(201, .PUT, "/v1/collections/c", "{\"fields\":[\"t\"]}");
    try b.ask(201, .POST, "/v1/keys", "{\"role\":\"search\",\"allowed_ips\":[\"203.0.113.1\"]}");
    try testing.expect(b.t.has("\"last_used_at\":null"));
    const key = try keyOf(a, b.t.body);
    const lastUse = struct {
        fn lastUse(bench: *Bench, arena: Allocator, target: []const u8) !?i64 {
            try bench.ask(200, .GET, target, "");
            const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, bench.t.body), .{});
            const at = listed.object.get("keys").?.array.items[0].object.get("last_used_at").?;
            return if (at == .null) null else at.integer;
        }
    }.lastUse;
    // Tried from elsewhere it was not used, and asking for the list is no use of it.
    b.t.from = "203.0.113.2";
    try expectStatus(403, try b.t.call(.GET, "/v1/collections/c/search?q=a", key, ""), &b.t);
    try testing.expectEqual(null, try lastUse(&b, a, "/v1/keys"));
    b.t.from = "203.0.113.1";
    const before = Io.Timestamp.now(testing.io, .real).toSeconds();
    // What is signed with it is a use of it.
    try expectStatus(200, try b.t.call(.GET, "/v1/collections/c/search?q=a", try scopedKey(a, key, "{\"filter\":\"\"}"), ""), &b.t);
    const at = (try lastUse(&b, a, "/v1/keys")).?;
    try testing.expect(at >= before and at <= Io.Timestamp.now(testing.io, .real).toSeconds());

    b.node.close();
    b.node = try Node.open(testing.allocator, testing.io, b.tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    b.t.node = b.node;
    try testing.expectEqual(at, (try lastUse(&b, a, "/v1/keys")).?);

    // A node that is not closed has it on disk too, some time after.
    b.node.uses_saved.store(0, .monotonic);
    var all = b.node.keys.valueIterator();
    all.next().?.*.last_used.store(1, .monotonic);
    try expectStatus(200, try b.t.call(.GET, "/v1/collections/c/search?q=b", key, ""), &b.t);
    b.node.chores.settle();
    const bytes = try b.tmp.dir.readFileAlloc(testing.io, "node/key-use.json", a, .unlimited);
    try testing.expect(std.mem.indexOf(u8, bytes, ":1}") == null and std.mem.indexOf(u8, bytes, ":") != null);

    // By the Typesense API it is told the same way.
    try b.ask(201, .POST, "/keys", "{\"actions\":[\"documents:search\"],\"collections\":[\"*\"]}");
    try b.ask(200, .GET, "/keys", "");
    try testing.expect(b.t.has("\"last_used_at\":null"));
}

test "beside an admin port, the other one answers nothing that is the owner's" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(201, .PUT, "/v1/collections/c", "{\"fields\":[\"t\"]}");
    try b.ask(200, .POST, "/v1/collections/c/documents", "{\"id\":\"1\",\"t\":\"word\"}");
    try b.ask(201, .POST, "/v1/keys", "{\"namespace\":\"default\",\"role\":\"admin\"}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const made = try std.json.parseFromSliceLeaky(std.json.Value, a, b.t.body, .{});
    const tenant = try a.dupe(u8, made.object.get("key").?.string);

    const owners = [_][]const u8{
        "/v1/namespaces", "/v1/namespaces/default", "/v1/keys",     "/v1/raft/status", "/keys",    "/operations/snapshot",
        "/dumps",         "/snapshots",             "/metrics",     "/metrics.json",   "/debug",   "//v1/keys",
        "/v1//keys",      "/v1/%6beys",             "/%76%31/keys", "/v1/keys/",       "/%6Beys/", "/metric%73?a=b",
    };
    b.t.outside = true;
    for (owners) |path| for ([_]http.Method{ .GET, .POST, .DELETE }) |method| for ([_][]const u8{ "root-key", tenant, "" }) |key| {
        try expectStatus(403, try b.t.call(method, path, key, ""), &b.t);
    };
    // The node's own key opens nothing there, in a header, in the address or in one search of many.
    try expectStatus(401, try b.t.call(.GET, "/v1/collections/c/search?q=word", "root-key", ""), &b.t);
    try expectStatus(401, try b.t.call(.POST, "/v1/collections/c/snapshot", "root-key", "{\"path\":\"s\"}"), &b.t);
    try expectStatus(401, try b.t.call(.POST, "/v1/cache/clear", "root-key", ""), &b.t);
    try expectStatus(401, try b.t.call(.GET, "/collections?x-typesense-api-key=root-key", "", ""), &b.t);
    try expectStatus(401, try b.t.call(.GET, "/indexes", "root-key", ""), &b.t);
    // A tenant's key does what it did.
    try expectStatus(200, try b.t.call(.GET, "/v1/collections/c/search?q=word", tenant, ""), &b.t);
    try testing.expect(b.t.has("\"id\":\"1\""));
    try expectStatus(200, try b.t.call(.GET, "/collections", tenant, ""), &b.t);
    try expectStatus(200, try b.t.call(.GET, "/health", "", ""), &b.t);

    b.t.outside = false;
    try b.ask(200, .GET, "/v1/namespaces", "");
    try b.ask(200, .GET, "/metrics", "");
}

test "a port that is not the owner's says so for reads and for writes, over a socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var outer = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.outsideHandler());
    try outer.start();
    defer outer.stop();
    var inner = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.handler());
    try inner.start();
    defer inner.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // A write is answered by another thread than the one that read it.
    const schema = "{\"fields\":[\"t\"]}";
    for ([_]struct { u16, u16, []const u8, []const u8, []const u8 }{
        .{ outer.port, 403, "GET", "/v1/namespaces", "" },
        .{ outer.port, 403, "PUT", "/v1/namespaces/t", "" },
        .{ outer.port, 401, "PUT", "/v1/collections/c", schema },
        .{ inner.port, 201, "PUT", "/v1/collections/c", schema },
        .{ inner.port, 201, "PUT", "/v1/namespaces/t", "" },
        .{ inner.port, 200, "GET", "/v1/namespaces", "" },
    }) |one| {
        const res = try Node.httpExchangeOpts(a, .{ .ip = .{ 127, 0, 0, 1 }, .port = one[0] }, one[2], one[3], "Bearer root-key", null, "application/json", one[4], 5000, "");
        try testing.expectEqual(one[1], res.status);
    }
}

test "over a socket a key is asked who opened the connection, for a search and for a write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const node = try Node.open(testing.allocator, testing.io, tmp.dir, "node", .{ .admin_key = "root-key", .sync = false });
    defer node.close();
    var t = Tester.init(node);
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try expectStatus(201, try t.call(.PUT, "/v1/collections/c", "root-key", "{\"fields\":[\"t\"]}"), &t);
    var server = http.Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port }, node.handler());
    try server.start();
    defer server.stop();
    for ([_]struct { []const u8, u16 }{ .{ "127.0.0.1", 200 }, .{ "127.0.0.2", 403 } }) |one| {
        try expectStatus(201, try t.call(.POST, "/v1/keys", "root-key", try std.fmt.allocPrint(a, "{{\"role\":\"write\",\"allowed_ips\":[\"{s}\"]}}", .{one[0]})), &t);
        const made = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, t.body), .{});
        const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{made.object.get("key").?.string});
        // What the client says of itself is not believed.
        const more = "X-Forwarded-For: 127.0.0.2\r\n";
        const to: http.Address = .{ .ip = .{ 127, 0, 0, 1 }, .port = server.port };
        try testing.expectEqual(one[1], (try Node.httpExchangeOpts(a, to, "GET", "/v1/collections/c/search?q=a", bearer, null, "application/json", "", 5000, more)).status);
        try testing.expectEqual(one[1], (try Node.httpExchangeOpts(a, to, "POST", "/v1/collections/c/documents", bearer, null, "application/json", "{\"id\":\"1\",\"t\":\"a\"}", 5000, more)).status);
    }
}

test "a document that no address could name is refused by every API, and so is a field named twice" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.ask(400, .PUT, "/v1/collections/n", "{\"fields\":[\"t\",\"u\",\"t\"]}");
    try testing.expect(b.t.has("The field `t` is named twice."));
    try b.ask(201, .PUT, "/v1/collections/n", "{\"fields\":[\"t\",\"u\"]}");
    // The others of the request are put, and `...` is a name like any other.
    try b.ask(200, .POST, "/v1/collections/n/documents", "{\"id\":\"..\",\"t\":\"a\"}\n{\"id\":\".\",\"t\":\"a\"}\n{\"id\":\"\\u002e.\",\"t\":\"a\"}\n{\"id\":\"...\",\"t\":\"a\"}");
    try testing.expect(b.t.has("\"put\":1") and b.t.has("\"failed\":3") and b.t.has("{\"line\":1,\"error\":\"UnaddressableId\"}"));
    try b.ask(200, .GET, "/v1/collections/n/documents/...", "");

    try b.ask(201, .POST, "/collections", "{\"name\":\"y\",\"fields\":[{\"name\":\"t\",\"type\":\"string\"}]}");
    for ([_][]const u8{ "create", "upsert", "emplace" }) |action| {
        var url: [96]u8 = undefined;
        try b.ask(400, .POST, try std.fmt.bufPrint(&url, "/collections/y/documents?action={s}", .{action}), "{\"id\":\"..\",\"t\":\"a\"}");
        try b.ask(200, .POST, try std.fmt.bufPrint(&url, "/collections/y/documents/import?action={s}", .{action}), "{\"id\":\"..\",\"t\":\"a\"}\n{\"id\":\"1\",\"t\":\"a\"}");
        try testing.expect(b.t.has("The `id` cannot be `.` or `..`") and std.mem.count(u8, b.t.body, "\"success\":false") >= 1);
    }
    try b.ask(200, .GET, "/collections/y", "");
    try testing.expect(b.t.has("\"num_documents\":1"));

    // By the Meilisearch API one such document fails the whole task, as one with no id does.
    for ([_][]const u8{ "[{\"id\":\"1\",\"t\":\"a\"},{\"id\":\"..\",\"t\":\"a\"}]", "{\"id\":\".\",\"t\":\"a\"}" }) |body| {
        try b.ask(202, .POST, "/indexes/m/documents?primaryKey=id", body);
        try b.ask(200, .GET, "/tasks?limit=1", "");
        try testing.expect(b.t.has("\"status\":\"failed\"") and b.t.has("invalid_document_id"));
    }
    try b.ask(200, .GET, "/indexes/m/documents", "");
    try testing.expect(b.t.has("\"total\":0"));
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
