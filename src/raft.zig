//! Multi-writer Raft consensus state machine with crash-safe disk persistence.
//!
//! Enables 3-node and 5-node SearchHQ clusters where any node can accept client
//! writes: followers forward proposals to the elected leader, which appends them
//! to its replicated log, waits for a quorum (`> N/2`) of `AppendEntries`
//! acknowledgements, advances `commit_index`, and applies committed mutations
//! identically across every node in the cluster.
//!
//! Safety guarantees implemented:
//! - Election safety: at most one leader per term (`voted_for` persisted before reply)
//! - Election restriction (Section 5.4.1): voters reject candidates with stale logs
//! - Log matching & conflict backtrack: followers truncate diverging uncommitted tails
//! - Leader commit rule (Section 5.4.2): only entries from `current_term` advance quorum commit
//!
//! What a node must not forget is in two files. `raft.meta` is small and replaced whole: the
//! term, the vote, and where the log begins. `raft-<n>.log` is only added to, one frame a
//! save, so a write costs what it is long and not what the log is. A new one is begun when
//! entries at the front are compacted away or ones at the end are taken back. How far the log
//! has been applied is in a third, `raft.applied`, which the server writes after each entry.
const std = @import("std");
const power = @import("power.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Role = enum {
    follower,
    candidate,
    leader,
};

pub const CommandKind = enum(u8) {
    noop = 0,
    upsert_doc = 1,
    delete_doc = 2,
    create_collection = 3,
    drop_collection = 4,
    set_alias = 5,
    delete_alias = 6,
    put_namespace = 7,
    drop_namespace = 8,
    put_key = 9,
    drop_key = 10,
};

pub const LogEntry = struct {
    term: u64,
    index: u64,
    kind: CommandKind,
    namespace: []const u8,
    collection: []const u8,
    payload: []const u8,

    /// About what it takes, in memory, in the log and in a message.
    pub fn size(self: LogEntry) usize {
        return entry_head + self.namespace.len + self.collection.len + self.payload.len;
    }
};

/// The most a write may be: with what goes around it, it still fits the 32 MB a request to
/// another node may have.
pub const max_entry_bytes = 32 * 1024 * 1024 - 64 * 1024;

pub const Peer = struct {
    id: u64,
    url: []const u8,
    next_index: u64 = 1,
    match_index: u64 = 0,
    vote_granted: bool = false,
    is_learner: bool = false,
    /// When the last message it answered was sent.
    last_ack_ns: u64 = 0,
    /// How far it says it has applied the log.
    applied: u64 = 0,
    /// It says it has lost some of what it had, and needs all of it again.
    resync: bool = false,
    /// What went wrong the last time it was sent something, until something goes right.
    trouble: ?anyerror = null,
};

pub const Config = struct {
    node_id: u64 = 0,
    peers: []const PeerSpec = &.{},
    election_timeout_ms: u32 = 300,
    heartbeat_interval_ms: u32 = 100,
    /// No entry is larger. Every node of a cluster must take a request of this and 64 KB more.
    max_entry_bytes: usize = max_entry_bytes,
    /// Applied entries are let go of when there are more than `log_max_entries` or more than
    /// `log_max_bytes` of them, down to the last `log_keep_entries` and `log_keep_bytes`. A node
    /// that is further behind than those is sent the collections themselves.
    log_keep_entries: usize = 64,
    log_max_entries: usize = 320,
    log_keep_bytes: usize = 16 * 1024 * 1024,
    log_max_bytes: usize = 64 * 1024 * 1024,
    /// With this much not applied yet, no more is taken on.
    log_full_bytes: usize = 256 * 1024 * 1024,
};

pub const PeerSpec = struct {
    id: u64,
    url: []const u8,
};

pub const RequestVoteArgs = struct {
    term: u64,
    candidate_id: u64,
    last_log_index: u64,
    last_log_term: u64,
    /// When true, this is a Raft Pre-Vote probe: voters check term and log freshness without
    /// stepping down, incrementing their term, or recording `voted_for`.
    pre_vote: bool = false,
};

pub const RequestVoteReply = struct {
    term: u64,
    vote_granted: bool,
};

pub const AppendEntriesArgs = struct {
    term: u64,
    leader_id: u64,
    prev_log_index: u64,
    prev_log_term: u64,
    entries: []const LogEntry,
    leader_commit: u64,
};

pub const AppendEntriesReply = struct {
    term: u64,
    success: bool,
    match_index: u64,
    conflict_index: u64,
    /// True only when the term, the vote, the commit index or the log changed.
    state_changed: bool = false,
    /// How far the peer has applied the log, and whether it needs everything anew.
    applied: u64 = 0,
    resync: bool = false,
};

pub const InstallSnapshotArgs = struct {
    term: u64,
    leader_id: u64,
    last_included_index: u64,
    last_included_term: u64,
};

pub const InstallSnapshotReply = struct {
    term: u64,
    success: bool,
    match_index: u64,
    state_changed: bool = false,
};

pub const Status = struct {
    enabled: bool,
    node_id: u64,
    role: Role,
    term: u64,
    leader_id: ?u64,
    leader_url: ?[]const u8,
    commit_index: u64,
    last_applied: u64,
    base_index: u64 = 0,
    log_len: u64,
    quorum_size: usize,
    peer_count: usize,
};

/// The one file there was before, with the whole log in it.
const legacy_magic_v1 = "ZSRAFT01";
const legacy_magic_v2 = "ZSRAFT02";
pub const legacy_name = "raft.bin";

const meta_magic = "ZSRAFT03";
pub const meta_name = "raft.meta";
const meta_tmp = "raft.meta.tmp";
const meta_len = 8 + 4 + 7 * 8;

const log_magic = "ZSRLOG01";
const log_head = 16;
const frame_head = 16;
const entry_head = 8 + 8 + 1 + 3 * 4;

fn logName(buf: *[40]u8, seq: u64) []const u8 {
    return std.fmt.bufPrint(buf, "raft-{d}.log", .{seq}) catch unreachable;
}

/// A new file that no other user may read.
pub fn createPrivate(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const posix = comptime @import("builtin").os.tag != .windows;
    const file = try dir.createFile(io, name, .{ .read = true, .permissions = if (posix) .fromMode(0o600) else .default_file });
    if (posix) file.setPermissions(io, .fromMode(0o600)) catch {};
    return file;
}

/// Writes a small file so that it is there whole or not at all.
fn replaceFile(io: Io, dir: Io.Dir, tmp: []const u8, name: []const u8, bytes: []const u8) !void {
    {
        const file = try createPrivate(io, dir, tmp);
        defer file.close(io);
        try file.writePositionalAll(io, bytes, 0);
        try power.syncFile(io, file);
    }
    try dir.rename(tmp, dir, name, io);
    power.syncDir(io, dir);
}

/// What of a node's state is on disk, so that a save writes only what is not.
///
/// The log file is a head, `log_magic` and eight random bytes, and then frames: the eight
/// bytes again, the length of what follows, its CRC32, and the entries of one save. A frame is
/// synced before the next is written, so only the last can be cut short by a power cut, and
/// the random bytes tell one that was cut from damage with more after it.
const Store = struct {
    io: Io = undefined,
    file: ?Io.File = null,
    seq: u64 = 0,
    salt: [8]u8 = undefined,
    /// How much of the file is whole frames.
    end: u64 = 0,
    /// Something may follow that: a write that failed.
    unclean: bool = false,
    term: u64 = 0,
    voted_for: ?u64 = null,
    base_index: u64 = 0,
    base_term: u64 = 0,
    /// The last entry in the file.
    last_index: u64 = 0,
    /// The file has entries that are no longer in the log.
    taken_back: bool = false,

    fn close(self: *Store) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }
};

/// How far a node has applied the log, in a file of its own that is written in place: two
/// places take turns, so that one of them is whole whenever the power goes.
pub const Applied = struct {
    io: Io,
    file: Io.File,
    index: u64,
    slot: u1,

    pub const name = "raft.applied";
    const magic: u32 = 0x5a53_4150;
    /// Far enough apart not to be written by one step of the drive.
    const apart = 16 * 1024;
    const len = 16;

    fn encode(index: u64) [len]u8 {
        var out: [len]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], magic, .little);
        std.mem.writeInt(u64, out[8..16], index, .little);
        std.mem.writeInt(u32, out[4..8], std.hash.Crc32.hash(out[8..16]), .little);
        return out;
    }

    fn decode(bytes: *const [len]u8) ?u64 {
        if (std.mem.readInt(u32, bytes[0..4], .little) != magic) return null;
        if (std.mem.readInt(u32, bytes[4..8], .little) != std.hash.Crc32.hash(bytes[8..16])) return null;
        return std.mem.readInt(u64, bytes[8..16], .little);
    }

    pub fn create(io: Io, dir: Io.Dir, index: u64) !Applied {
        const file = try createPrivate(io, dir, name);
        errdefer file.close(io);
        const bytes = encode(index);
        try file.writePositionalAll(io, &bytes, 0);
        try file.writePositionalAll(io, &bytes, apart);
        try power.syncFile(io, file);
        power.syncDir(io, dir);
        return .{ .io = io, .file = file, .index = index, .slot = 0 };
    }

    /// Null when there is none.
    pub fn open(io: Io, dir: Io.Dir) !?Applied {
        const file = dir.openFile(io, name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer file.close(io);
        var best: ?u64 = null;
        var slot: u1 = 0;
        for ([_]u1{ 0, 1 }) |at| {
            var bytes: [len]u8 = undefined;
            if (try file.readPositionalAll(io, &bytes, @as(u64, at) * apart) != len) continue;
            const index = decode(&bytes) orelse continue;
            if (best == null or index > best.?) {
                best = index;
                slot = at +% 1;
            }
        }
        return .{ .io = io, .file = file, .index = best orelse return error.CorruptRaftState, .slot = slot };
    }

    pub fn close(self: *Applied) void {
        self.file.close(self.io);
    }

    pub fn write(self: *Applied, index: u64, sync: bool) !void {
        const bytes = encode(index);
        try self.file.writePositionalAll(self.io, &bytes, @as(u64, self.slot) * apart);
        if (sync) try power.syncFile(self.io, self.file);
        self.index = index;
        self.slot +%= 1;
    }

    /// Both places at once, for an index that may be lower than the last.
    pub fn reset(self: *Applied, index: u64) !void {
        const bytes = encode(index);
        try self.file.writePositionalAll(self.io, &bytes, 0);
        try self.file.writePositionalAll(self.io, &bytes, apart);
        try power.syncFile(self.io, self.file);
        self.index = index;
    }
};

const message_magic = "ZSRAEN01";

/// An `AppendEntries` as it goes to a peer. Payloads go as they are: a write may hold bytes
/// that are no text, and takes no more room than it has.
pub fn encodeAppend(allocator: Allocator, args: AppendEntriesArgs) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var size: usize = 64;
    for (args.entries) |e| size += e.size();
    try out.ensureTotalCapacity(allocator, size);
    try out.appendSlice(allocator, message_magic);
    try out.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    try putInt(allocator, &out, u64, args.term);
    try putInt(allocator, &out, u64, args.leader_id);
    try putInt(allocator, &out, u64, args.prev_log_index);
    try putInt(allocator, &out, u64, args.prev_log_term);
    try putInt(allocator, &out, u64, args.leader_commit);
    try putInt(allocator, &out, u32, @intCast(args.entries.len));
    for (args.entries) |e| try putEntry(allocator, &out, e);
    std.mem.writeInt(u32, out.items[8..12], std.hash.Crc32.hash(out.items[12..]), .little);
    return out.toOwnedSlice(allocator);
}

/// Reads what `encodeAppend` wrote. The entries point into `bytes`.
pub fn decodeAppend(arena: Allocator, bytes: []const u8) error{ InvalidMessage, OutOfMemory }!AppendEntriesArgs {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..8], message_magic)) return error.InvalidMessage;
    if (std.hash.Crc32.hash(bytes[12..]) != std.mem.readInt(u32, bytes[8..12], .little)) return error.InvalidMessage;
    return decodeAppendBody(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.CorruptRaftState => error.InvalidMessage,
    };
}

fn decodeAppendBody(arena: Allocator, bytes: []const u8) !AppendEntriesArgs {
    var pos: usize = 12;
    var args = AppendEntriesArgs{
        .term = try takeInt(bytes, &pos, u64),
        .leader_id = try takeInt(bytes, &pos, u64),
        .prev_log_index = try takeInt(bytes, &pos, u64),
        .prev_log_term = try takeInt(bytes, &pos, u64),
        .leader_commit = try takeInt(bytes, &pos, u64),
        .entries = &.{},
    };
    const count = try takeInt(bytes, &pos, u32);
    if (count > (bytes.len - pos) / entry_head) return error.CorruptRaftState;
    const entries = try arena.alloc(LogEntry, count);
    for (entries) |*e| e.* = try takeEntry(bytes, &pos);
    if (pos != bytes.len) return error.CorruptRaftState;
    args.entries = entries;
    return args;
}

/// Parses `--raft-peers "1=http://10.42.0.10:8108,2=http://10.42.0.11:8108,3=http://10.42.0.12:8108"`.
pub fn parsePeers(allocator: Allocator, raw: []const u8) ![]PeerSpec {
    var list: std.ArrayList(PeerSpec) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p.url);
        list.deinit(allocator);
    }
    var it = std.mem.tokenizeAny(u8, raw, ", \t\n\r");
    while (it.next()) |item| {
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse return error.InvalidArguments;
        const id = std.fmt.parseInt(u64, item[0..eq], 10) catch return error.InvalidArguments;
        const url = item[eq + 1 ..];
        if (id == 0 or url.len == 0) return error.InvalidArguments;
        try list.append(allocator, .{ .id = id, .url = try allocator.dupe(u8, url) });
    }
    return list.toOwnedSlice(allocator);
}

pub const Node = struct {
    allocator: Allocator,
    node_id: u64,
    role: Role = .follower,
    current_term: u64 = 0,
    voted_for: ?u64 = null,
    leader_id: ?u64 = null,
    commit_index: u64 = 0,
    last_applied: u64 = 0,
    /// Index and term of the latest compacted snapshot prefix (`log.items[i].index == base_index + i + 1`).
    base_index: u64 = 0,
    base_term: u64 = 0,
    election_timeout_ms: u32 = 300,
    heartbeat_interval_ms: u32 = 100,
    peers: std.ArrayList(Peer) = .empty,
    /// Log entries after `base_index`: `log.items[i]` has `index == base_index + i + 1`.
    log: std.ArrayList(LogEntry) = .empty,
    limits: Config = .{},
    store: Store = .{},
    /// What `load` found.
    found: enum { nothing, legacy, state } = .nothing,
    /// Bytes of a save the power cut short, which `load` left out.
    cut_bytes: u64 = 0,

    pub fn init(allocator: Allocator, cfg: Config) !Node {
        var self = Node{
            .allocator = allocator,
            .node_id = cfg.node_id,
            .election_timeout_ms = cfg.election_timeout_ms,
            .heartbeat_interval_ms = cfg.heartbeat_interval_ms,
            .limits = cfg,
        };
        // Whose they are is not known later.
        self.limits.peers = &.{};
        errdefer self.deinit();
        for (cfg.peers) |spec| {
            try self.peers.append(allocator, .{
                .id = spec.id,
                .url = try allocator.dupe(u8, spec.url),
            });
        }
        // Single-node cluster (no remote peers) becomes leader immediately in term 1.
        if (self.node_id != 0 and self.remotePeerCount() == 0) {
            self.current_term = 1;
            self.voted_for = self.node_id;
            self.role = .leader;
            self.leader_id = self.node_id;
        }
        return self;
    }

    pub fn deinit(self: *Node) void {
        self.store.close();
        for (self.peers.items) |p| self.allocator.free(p.url);
        self.peers.deinit(self.allocator);
        for (self.log.items) |entry| self.freeEntry(entry);
        self.log.deinit(self.allocator);
    }

    fn freeEntry(self: *Node, entry: LogEntry) void {
        self.allocator.free(entry.namespace);
        self.allocator.free(entry.collection);
        self.allocator.free(entry.payload);
    }

    pub fn enabled(self: *const Node) bool {
        return self.node_id != 0;
    }

    pub fn remotePeerCount(self: *const Node) usize {
        var count: usize = 0;
        for (self.peers.items) |p| {
            if (p.id != self.node_id and !p.is_learner) count += 1;
        }
        return count;
    }

    pub fn clusterSize(self: *const Node) usize {
        return 1 + self.remotePeerCount();
    }

    pub fn quorumSize(self: *const Node) usize {
        return (self.clusterSize() / 2) + 1;
    }

    pub fn lastLogIndex(self: *const Node) u64 {
        return self.base_index + @as(u64, @intCast(self.log.items.len));
    }

    pub fn lastLogTerm(self: *const Node) u64 {
        if (self.log.items.len == 0) return self.base_term;
        return self.log.items[self.log.items.len - 1].term;
    }

    pub fn termAt(self: *const Node, index: u64) ?u64 {
        if (index == 0) return 0;
        if (index == self.base_index) return self.base_term;
        if (index < self.base_index) return null;
        const off = index - self.base_index - 1;
        if (off >= self.log.items.len) return null;
        return self.log.items[@intCast(off)].term;
    }

    pub fn leaderUrl(self: *const Node) ?[]const u8 {
        const lid = self.leader_id orelse return null;
        for (self.peers.items) |p| {
            if (p.id == lid) return p.url;
        }
        return null;
    }

    pub fn status(self: *const Node) Status {
        return .{
            .enabled = self.enabled(),
            .node_id = self.node_id,
            .role = self.role,
            .term = self.current_term,
            .leader_id = self.leader_id,
            .leader_url = self.leaderUrl(),
            .commit_index = self.commit_index,
            .last_applied = self.last_applied,
            .base_index = self.base_index,
            .log_len = self.lastLogIndex(),
            .quorum_size = self.quorumSize(),
            .peer_count = self.clusterSize(),
        };
    }

    /// Builds a Pre-Vote probe for `current_term + 1` without mutating term, role, or `voted_for`.
    pub fn startPreVote(self: *const Node) RequestVoteArgs {
        return .{
            .term = self.current_term + 1,
            .candidate_id = self.node_id,
            .last_log_index = self.lastLogIndex(),
            .last_log_term = self.lastLogTerm(),
            .pre_vote = true,
        };
    }

    /// Transitions to candidate, increments term, votes for self, and returns
    /// the `RequestVoteArgs` to send to every remote peer.
    pub fn startElection(self: *Node) RequestVoteArgs {
        self.current_term += 1;
        self.role = .candidate;
        self.voted_for = self.node_id;
        self.leader_id = null;
        for (self.peers.items) |*p| {
            p.vote_granted = (p.id == self.node_id);
        }
        if (self.votesReceived() >= self.quorumSize()) {
            self.becomeLeader();
        }
        return .{
            .term = self.current_term,
            .candidate_id = self.node_id,
            .last_log_index = self.lastLogIndex(),
            .last_log_term = self.lastLogTerm(),
        };
    }

    fn votesReceived(self: *const Node) usize {
        var votes: usize = 1; // self vote
        for (self.peers.items) |p| {
            if (p.id != self.node_id and !p.is_learner and p.vote_granted) votes += 1;
        }
        return votes;
    }

    /// Dynamic membership: adds a new peer (voter or non-voting learner) or updates its URL.
    pub fn addPeer(self: *Node, id: u64, url: []const u8, is_learner: bool) !void {
        if (id == 0 or url.len == 0) return error.InvalidArguments;
        for (self.peers.items) |*p| {
            if (p.id == id) {
                const new_url = try self.allocator.dupe(u8, url);
                self.allocator.free(p.url);
                p.url = new_url;
                p.is_learner = is_learner;
                return;
            }
        }
        try self.peers.append(self.allocator, .{
            .id = id,
            .url = try self.allocator.dupe(u8, url),
            .next_index = self.lastLogIndex() + 1,
            .match_index = 0,
            .is_learner = is_learner,
        });
    }

    /// Promotes a non-voting learner peer to a full voting member.
    pub fn promotePeer(self: *Node, id: u64) bool {
        for (self.peers.items) |*p| {
            if (p.id == id) {
                p.is_learner = false;
                return true;
            }
        }
        return false;
    }

    /// Removes a peer from the cluster configuration.
    pub fn removePeer(self: *Node, id: u64) bool {
        if (id == self.node_id) return false;
        for (self.peers.items, 0..) |p, i| {
            if (p.id == id) {
                self.allocator.free(p.url);
                _ = self.peers.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Steps down to follower so another peer can assume leadership (graceful leader transfer).
    pub fn stepDownForTransfer(self: *Node) void {
        if (self.role == .leader) {
            self.role = .follower;
            self.leader_id = null;
        }
    }

    pub fn peer(self: *Node, id: u64) ?*Peer {
        for (self.peers.items) |*p| if (p.id == id) return p;
        return null;
    }

    /// Records that `peer_id` answered a message sent at `sent_ns` (used by `checkQuorum`).
    pub fn recordPeerAck(self: *Node, peer_id: u64, sent_ns: u64) void {
        const p = self.peer(peer_id) orelse return;
        p.last_ack_ns = @max(p.last_ack_ns, sent_ns);
    }

    /// Whether a quorum has answered this leader something it sent at `since_ns` or later.
    pub fn heardSince(self: *const Node, since_ns: u64) bool {
        if (self.role != .leader) return false;
        var active: usize = 1;
        for (self.peers.items) |p| {
            if (p.id != self.node_id and !p.is_learner and p.last_ack_ns >= since_ns) active += 1;
        }
        return active >= self.quorumSize();
    }

    /// Takes note of a message from the leader of `term`. False when that term is over.
    pub fn hearLeader(self: *Node, term: u64, leader_id: u64) bool {
        if (term < self.current_term) return false;
        if (term > self.current_term) self.stepDown(term);
        self.role = .follower;
        self.leader_id = leader_id;
        return true;
    }

    /// Raft CheckQuorum (§6.2): returns true if this leader still has recent contact with a
    /// quorum of voting peers; otherwise steps down to `.follower` and returns false.
    pub fn checkQuorum(self: *Node, now_ns: u64, lease_ns: u64) bool {
        if (self.role != .leader) return false;
        const quorum = self.quorumSize();
        if (quorum <= 1) return true;
        var active: usize = 1; // leader itself
        for (self.peers.items) |p| {
            if (p.id == self.node_id or p.is_learner) continue;
            if (p.last_ack_ns != 0 and (now_ns -| p.last_ack_ns) <= lease_ns) active += 1;
        }
        if (active >= quorum) return true;
        self.role = .follower;
        self.leader_id = null;
        return false;
    }

    /// True when `peer_id` has fallen behind the leader's compaction floor (`base_index`) and
    /// must receive an `InstallSnapshot` RPC instead of `AppendEntries`.
    pub fn needsSnapshot(self: *const Node, peer_id: u64) bool {
        if (self.role != .leader) return false;
        for (self.peers.items) |p| {
            if (p.id == peer_id) return p.resync or p.next_index <= self.base_index;
        }
        return false;
    }

    /// Installs a snapshot boundary from the leader. Whoever calls this has put in place what
    /// the state was at `last_included_index`: the entries up to there are not kept.
    pub fn handleInstallSnapshot(self: *Node, args: InstallSnapshotArgs) InstallSnapshotReply {
        const term_before = self.current_term;
        if (!self.hearLeader(args.term, args.leader_id)) {
            return .{ .term = self.current_term, .success = false, .match_index = 0 };
        }
        const base_before = self.base_index;
        self.adoptSnapshot(args.last_included_index, args.last_included_term);
        return .{
            .term = self.current_term,
            .success = true,
            // Of what follows in the log here nothing is known yet: it may be another's.
            .match_index = args.last_included_index,
            .state_changed = self.current_term != term_before or self.base_index != base_before,
        };
    }

    /// The state is now what it is after the entry at `index`: the log goes on from there.
    /// Entries after it are kept when the log has that very entry.
    pub fn adoptSnapshot(self: *Node, index: u64, term: u64) void {
        if (index > self.base_index) {
            const same = if (self.termAt(index)) |have| have == term else false;
            const drop: usize = if (same) @intCast(index - self.base_index) else self.log.items.len;
            self.dropFront(drop);
            self.base_index = index;
            self.base_term = term;
        }
        self.commit_index = @max(self.commit_index, index);
        self.last_applied = @max(self.last_applied, index);
    }

    fn dropFront(self: *Node, count: usize) void {
        for (self.log.items[0..count]) |entry| self.freeEntry(entry);
        const rem = self.log.items.len - count;
        std.mem.copyForwards(LogEntry, self.log.items[0..rem], self.log.items[count..]);
        self.log.items.len = rem;
    }

    /// Processes an `InstallSnapshotReply` on the leader, advancing the peer's `match_index`/`next_index`.
    pub fn handleSnapshotReply(self: *Node, peer_id: u64, reply: InstallSnapshotReply) void {
        if (reply.term > self.current_term) {
            self.stepDown(reply.term);
            return;
        }
        if (self.role != .leader or reply.term != self.current_term or !reply.success) return;
        for (self.peers.items) |*p| {
            if (p.id != peer_id) continue;
            // What it had before counts no more: it may have been emptied.
            p.match_index = reply.match_index;
            p.next_index = p.match_index + 1;
            p.applied = reply.match_index;
            p.resync = false;
            break;
        }
    }

    fn becomeLeader(self: *Node) void {
        self.role = .leader;
        self.leader_id = self.node_id;
        const next_idx = self.lastLogIndex() + 1;
        for (self.peers.items) |*p| {
            p.next_index = next_idx;
            p.match_index = if (p.id == self.node_id) self.lastLogIndex() else 0;
            p.applied = 0;
            p.resync = false;
            p.trouble = null;
        }
    }

    fn stepDown(self: *Node, new_term: u64) void {
        self.current_term = new_term;
        self.role = .follower;
        self.voted_for = null;
        self.leader_id = null;
        for (self.peers.items) |*p| p.vote_granted = false;
    }

    /// Handles an incoming `RequestVote` (or `pre_vote`) RPC from a peer candidate.
    pub fn handleRequestVote(self: *Node, args: RequestVoteArgs) RequestVoteReply {
        return self.handleRequestVoteWithLease(args, false);
    }

    /// Like `handleRequestVote`, also enforcing the Pre-Vote leader-lease check: when
    /// `leader_active` is true (this node recently heard from a live leader), Pre-Vote probes
    /// are rejected so partitioned nodes cannot disrupt a healthy cluster.
    pub fn handleRequestVoteWithLease(self: *Node, args: RequestVoteArgs, leader_active: bool) RequestVoteReply {
        const my_last_term = self.lastLogTerm();
        const my_last_index = self.lastLogIndex();
        // Raft Section 5.4.1 Election Restriction: candidate log must be at least as up-to-date.
        const up_to_date = (args.last_log_term > my_last_term) or
            (args.last_log_term == my_last_term and args.last_log_index >= my_last_index);

        if (args.pre_vote) {
            if (leader_active) return .{ .term = self.current_term, .vote_granted = false };
            // Pre-Vote never mutates term, role, or voted_for so partitioned nodes cannot disrupt the cluster.
            const ok = args.term >= self.current_term and up_to_date;
            return .{ .term = self.current_term, .vote_granted = ok };
        }

        if (args.term < self.current_term) {
            return .{ .term = self.current_term, .vote_granted = false };
        }
        if (args.term > self.current_term) {
            self.stepDown(args.term);
        }

        const can_vote = self.voted_for == null or self.voted_for.? == args.candidate_id;
        if (can_vote and up_to_date) {
            self.voted_for = args.candidate_id;
            return .{ .term = self.current_term, .vote_granted = true };
        }
        return .{ .term = self.current_term, .vote_granted = false };
    }

    /// Processes a `RequestVoteReply` from `peer_id`. Returns `true` if this node
    /// just became leader.
    pub fn handleVoteReply(self: *Node, peer_id: u64, reply: RequestVoteReply) bool {
        if (reply.term > self.current_term) {
            self.stepDown(reply.term);
            return false;
        }
        if (self.role != .candidate or reply.term != self.current_term) return false;
        if (reply.vote_granted) {
            for (self.peers.items) |*p| {
                if (p.id == peer_id) p.vote_granted = true;
            }
            if (self.votesReceived() >= self.quorumSize()) {
                self.becomeLeader();
                return true;
            }
        }
        return false;
    }

    /// Leader-only: appends a new client mutation to the local Raft log and returns
    /// the newly assigned log index. Followers return `error.NotLeader` (caller
    /// forwards to `leaderUrl()`).
    pub fn propose(
        self: *Node,
        kind: CommandKind,
        namespace: []const u8,
        collection: []const u8,
        payload: []const u8,
    ) !u64 {
        if (self.role != .leader) return error.NotLeader;
        const new = LogEntry{ .term = self.current_term, .index = self.lastLogIndex() + 1, .kind = kind, .namespace = namespace, .collection = collection, .payload = payload };
        if (new.size() > self.limits.max_entry_bytes) return error.BodyTooLarge;
        if (self.waitingBytes() + new.size() > self.limits.log_full_bytes) return error.LogFull;
        const index = new.index;
        const ns_copy = try self.allocator.dupe(u8, namespace);
        errdefer self.allocator.free(ns_copy);
        const col_copy = try self.allocator.dupe(u8, collection);
        errdefer self.allocator.free(col_copy);
        const pay_copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(pay_copy);
        try self.log.append(self.allocator, .{
            .term = self.current_term,
            .index = index,
            .kind = kind,
            .namespace = ns_copy,
            .collection = col_copy,
            .payload = pay_copy,
        });
        // Single-node cluster commits immediately.
        if (self.quorumSize() == 1) {
            self.commit_index = index;
        }
        return index;
    }

    pub fn logBytes(self: *const Node) usize {
        var total: usize = 0;
        for (self.log.items) |e| total += e.size();
        return total;
    }

    /// How much of the log has not been applied here.
    fn waitingBytes(self: *const Node) usize {
        var total: usize = 0;
        const from = self.log.items.len - @min(self.log.items.len, self.lastLogIndex() -| self.last_applied);
        for (self.log.items[from..]) |e| total += e.size();
        return total;
    }

    /// Takes back the entry `propose` just added, when it could not be saved. It has been
    /// sent to no one: the lock this node is kept under has not been let go of since.
    pub fn takeBack(self: *Node, index: u64) void {
        if (index != self.lastLogIndex() or self.log.items.len == 0) return;
        self.freeEntry(self.log.pop().?);
        if (self.store.last_index >= index) self.store.taken_back = true;
        self.commit_index = @min(self.commit_index, self.lastLogIndex());
    }

    /// What tells `peer_id` that this node still leads, and how much of what it has is
    /// committed, whatever else is on its way to it.
    pub fn buildHeartbeat(self: *const Node, peer_id: u64) ?AppendEntriesArgs {
        if (self.role != .leader) return null;
        const p = for (self.peers.items) |*one| {
            if (one.id == peer_id) break one;
        } else return null;
        // Of an entry that is no longer in the log the term is not known.
        const prev = if (self.termAt(p.match_index) != null) p.match_index else 0;
        return .{
            .term = self.current_term,
            .leader_id = self.node_id,
            .prev_log_index = prev,
            .prev_log_term = self.termAt(prev) orelse 0,
            .entries = &.{},
            .leader_commit = @min(self.commit_index, prev),
        };
    }

    /// Processes the answer to a heartbeat. That it was taken says nothing new of the log.
    pub fn handleHeartbeatReply(self: *Node, peer_id: u64, reply: AppendEntriesReply) void {
        if (reply.term > self.current_term or !reply.success) return self.handleAppendReply(peer_id, reply);
        if (self.role != .leader or reply.term != self.current_term) return;
        const p = self.peer(peer_id) orelse return;
        p.applied = reply.applied;
        p.resync = reply.resync;
    }

    /// The first of `entries` that go in one message: some, up to about `max_bytes`, and
    /// always one however large, or it would never go.
    pub fn oneMessage(entries: []const LogEntry, max_entries: usize, max_bytes: usize) []const LogEntry {
        var bytes: usize = 0;
        for (entries, 0..) |e, i| {
            bytes += e.size();
            if (i == max_entries or (i > 0 and bytes > max_bytes)) return entries[0..i];
        }
        return entries;
    }

    /// Builds an `AppendEntriesArgs` message for `peer_id` from the leader's log.
    pub fn buildAppendEntries(self: *const Node, peer_id: u64) !AppendEntriesArgs {
        if (self.role != .leader) return error.NotLeader;
        var next_idx: u64 = self.lastLogIndex() + 1;
        for (self.peers.items) |p| {
            if (p.id == peer_id) {
                next_idx = @max(self.base_index + 1, p.next_index);
                break;
            }
        }
        const prev_index = next_idx - 1;
        const prev_term = self.termAt(prev_index) orelse self.base_term;
        const start_slice: usize = @min(@as(usize, @intCast(prev_index - self.base_index)), self.log.items.len);
        return .{
            .term = self.current_term,
            .leader_id = self.node_id,
            .prev_log_index = prev_index,
            .prev_log_term = prev_term,
            .entries = self.log.items[start_slice..],
            .leader_commit = self.commit_index,
        };
    }

    /// Handles an incoming `AppendEntries` RPC (heartbeat or log replication).
    pub fn handleAppendEntries(self: *Node, args: AppendEntriesArgs) !AppendEntriesReply {
        if (args.term < self.current_term) {
            return .{
                .term = self.current_term,
                .success = false,
                .match_index = self.lastLogIndex(),
                .conflict_index = self.lastLogIndex() + 1,
                .state_changed = false,
            };
        }
        var state_changed = false;
        if (args.term > self.current_term or self.role != .follower) {
            if (args.term > self.current_term) {
                self.stepDown(args.term);
                state_changed = true;
            } else {
                self.role = .follower;
            }
        }
        self.leader_id = args.leader_id;

        // Consistency check: log must contain entry at prev_log_index with prev_log_term.
        if (args.prev_log_index > 0) {
            if (args.prev_log_index < self.base_index) {
                // Prefix already compacted & committed; verify base_term when entries cross base_index.
                const end_idx = args.prev_log_index + @as(u64, @intCast(args.entries.len));
                if (end_idx <= self.base_index) {
                    const prev_commit = self.commit_index;
                    if (args.leader_commit > self.commit_index) {
                        self.commit_index = @min(args.leader_commit, self.base_index);
                    }
                    if (self.commit_index != prev_commit) state_changed = true;
                    return .{
                        .term = self.current_term,
                        .success = true,
                        .match_index = self.base_index,
                        .conflict_index = 0,
                        .state_changed = state_changed,
                    };
                }
                const base_off: usize = @intCast(self.base_index - args.prev_log_index - 1);
                if (args.entries[base_off].index != self.base_index or args.entries[base_off].term != self.base_term) {
                    return .{
                        .term = self.current_term,
                        .success = false,
                        .match_index = self.base_index,
                        .conflict_index = self.base_index + 1,
                        .state_changed = state_changed,
                    };
                }
            } else {
                const local_term = self.termAt(args.prev_log_index);
                if (local_term == null) {
                    return .{
                        .term = self.current_term,
                        .success = false,
                        .match_index = self.lastLogIndex(),
                        .conflict_index = self.lastLogIndex() + 1,
                        .state_changed = state_changed,
                    };
                }
                if (local_term.? != args.prev_log_term) {
                    // Fast conflict backtrack to the first index of the conflicting term (never below base_index + 1).
                    var conflict = args.prev_log_index;
                    const floor = self.base_index + 1;
                    while (conflict > floor) {
                        const prev_t = self.termAt(conflict - 1) orelse break;
                        if (prev_t != local_term.?) break;
                        conflict -= 1;
                    }
                    return .{
                        .term = self.current_term,
                        .success = false,
                        .match_index = conflict - 1,
                        .conflict_index = conflict,
                        .state_changed = state_changed,
                    };
                }
            }
        }

        // Append entries, validating contiguous log indices and truncating any conflicting suffix.
        for (args.entries, 0..) |incoming, offset| {
            const expected_index = args.prev_log_index + 1 + @as(u64, @intCast(offset));
            if (incoming.index != expected_index) {
                return .{
                    .term = self.current_term,
                    .success = false,
                    .match_index = self.lastLogIndex(),
                    .conflict_index = self.lastLogIndex() + 1,
                    .state_changed = state_changed,
                };
            }
            if (incoming.index <= self.base_index) continue;
            const slot: usize = @intCast(incoming.index - self.base_index - 1);
            if (slot < self.log.items.len) {
                const existing = self.log.items[slot];
                if (existing.term == incoming.term) continue;
                // Conflict: remove existing entry and everything after it.
                while (self.log.items.len > slot) {
                    self.freeEntry(self.log.pop().?);
                }
                if (self.store.last_index >= incoming.index) self.store.taken_back = true;
                state_changed = true;
            }
            const ns_copy = try self.allocator.dupe(u8, incoming.namespace);
            errdefer self.allocator.free(ns_copy);
            const col_copy = try self.allocator.dupe(u8, incoming.collection);
            errdefer self.allocator.free(col_copy);
            const pay_copy = try self.allocator.dupe(u8, incoming.payload);
            errdefer self.allocator.free(pay_copy);
            try self.log.append(self.allocator, .{
                .term = incoming.term,
                .index = incoming.index,
                .kind = incoming.kind,
                .namespace = ns_copy,
                .collection = col_copy,
                .payload = pay_copy,
            });
            state_changed = true;
        }

        // Raft Figure 2 Receiver Implementation Step 5:
        // commitIndex = min(leaderCommit, index of last new entry), NOT lastLogIndex().
        const last_new_index = args.prev_log_index + @as(u64, @intCast(args.entries.len));
        const prev_commit = self.commit_index;
        if (args.leader_commit > self.commit_index) {
            self.commit_index = @min(args.leader_commit, last_new_index);
        }
        if (self.commit_index != prev_commit) state_changed = true;

        return .{
            .term = self.current_term,
            .success = true,
            .match_index = last_new_index,
            .conflict_index = 0,
            .state_changed = state_changed,
        };
    }

    /// Processes an `AppendEntriesReply` from `peer_id` on the leader and advances
    /// `commit_index` whenever a quorum has replicated an entry from `current_term`.
    pub fn handleAppendReply(self: *Node, peer_id: u64, reply: AppendEntriesReply) void {
        if (reply.term > self.current_term) {
            self.stepDown(reply.term);
            return;
        }
        if (self.role != .leader or reply.term != self.current_term) return;

        for (self.peers.items) |*p| {
            if (p.id != peer_id) continue;
            p.applied = reply.applied;
            p.resync = reply.resync;
            if (reply.success) {
                if (reply.match_index > p.match_index) p.match_index = reply.match_index;
                p.next_index = p.match_index + 1;
            } else {
                // A peer that lacks what it once had has lost it, and is not counted for it.
                if (reply.conflict_index > 0) p.match_index = @min(p.match_index, reply.conflict_index - 1);
                const target = if (reply.conflict_index > 0) reply.conflict_index else (if (p.next_index > 1) p.next_index - 1 else 1);
                p.next_index = @max(@as(u64, 1), target);
            }
            break;
        }

        // Raft Section 5.4.2: advance commit_index to highest N in current_term replicated on a quorum.
        const quorum = self.quorumSize();
        var candidate = self.lastLogIndex();
        while (candidate > self.commit_index) : (candidate -= 1) {
            if ((self.termAt(candidate) orelse 0) != self.current_term) continue;
            var replicated: usize = 1; // leader itself
            for (self.peers.items) |p| {
                if (p.id != self.node_id and !p.is_learner and p.match_index >= candidate) replicated += 1;
            }
            if (replicated >= quorum) {
                self.commit_index = candidate;
                break;
            }
        }
    }

    /// Returns newly committed entries (`last_applied < index <= commit_index`) and
    /// advances `last_applied`. Caller applies them to the local storage engine.
    pub fn takeCommitted(self: *Node) []const LogEntry {
        if (self.last_applied < self.base_index) self.last_applied = self.base_index;
        if (self.last_applied >= self.commit_index) return &.{};
        const start: usize = @intCast(self.last_applied - self.base_index);
        const end: usize = @min(@as(usize, @intCast(self.commit_index - self.base_index)), self.log.items.len);
        if (start >= end) return &.{};
        self.last_applied = self.base_index + @as(u64, @intCast(end));
        return self.log.items[start..end];
    }

    /// The next committed entry to apply, or null. It stays until `markApplied`, and is not
    /// freed before: only applied entries are compacted, and only uncommitted ones taken back.
    pub fn nextCommitted(self: *Node) ?LogEntry {
        if (self.last_applied < self.base_index) self.last_applied = self.base_index;
        if (self.last_applied >= @min(self.commit_index, self.lastLogIndex())) return null;
        return self.log.items[@intCast(self.last_applied - self.base_index)];
    }

    pub fn markApplied(self: *Node, index: u64) void {
        if (index == self.last_applied + 1) self.last_applied = index;
    }

    /// Up to where the log may be let go of, when there is enough of it to be worth it.
    pub fn compactTarget(self: *const Node) ?u64 {
        const applied = @min(self.last_applied, self.commit_index);
        if (applied <= self.base_index) return null;
        const count: usize = @intCast(applied - self.base_index);
        var bytes: usize = 0;
        for (self.log.items[0..count]) |e| bytes += e.size();
        if (count <= self.limits.log_max_entries and bytes <= self.limits.log_max_bytes) return null;
        var kept: usize = 0;
        var kept_bytes: usize = 0;
        while (kept < @min(count, self.limits.log_keep_entries)) : (kept += 1) {
            kept_bytes += self.log.items[count - kept - 1].size();
            if (kept_bytes > self.limits.log_keep_bytes) break;
        }
        return if (kept == count) null else applied - kept;
    }

    /// Discards applied log entries up through `up_to_index` (clamped to `min(commit_index, last_applied)`),
    /// keeping the log bounded across long cluster lifetimes.
    pub fn compact(self: *Node, up_to_index: u64) void {
        const target = @min(up_to_index, @min(self.commit_index, self.last_applied));
        if (target <= self.base_index) return;
        const drop_count: usize = @min(@as(usize, @intCast(target - self.base_index)), self.log.items.len);
        if (drop_count == 0) return;
        const new_base_term = self.log.items[drop_count - 1].term;
        self.dropFront(drop_count);
        self.base_index += @as(u64, @intCast(drop_count));
        self.base_term = new_base_term;
    }

    /// Whether there is anything a `save` would write.
    pub fn unsaved(self: *const Node) bool {
        const st = &self.store;
        return st.file == null or st.taken_back or st.base_index != self.base_index or
            st.term != self.current_term or st.voted_for != self.voted_for or st.last_index != self.lastLogIndex();
    }

    /// Puts on disk what is not there yet of the term, the vote and the log. When this
    /// returns it is there; when it fails, the next call tries again. No vote is given and no
    /// entry acknowledged before.
    pub fn save(self: *Node, io: Io, dir: Io.Dir) !void {
        if (!self.unsaved()) return;
        const st = &self.store;
        if (st.file == null or st.taken_back or st.base_index != self.base_index) return self.saveAnew(io, dir);
        if (st.term != self.current_term or st.voted_for != self.voted_for) {
            try self.saveMeta(io, dir, st.seq);
            st.term = self.current_term;
            st.voted_for = self.voted_for;
        }
        const last = self.lastLogIndex();
        if (st.last_index == last) return;
        const file = st.file.?;
        if (st.unclean) {
            try file.setLength(io, st.end);
            st.unclean = false;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try self.putFrame(&out, st.salt, self.log.items[@intCast(st.last_index - self.base_index)..]);
        st.unclean = true;
        try file.writePositionalAll(io, out.items, st.end);
        try power.syncFile(io, file);
        st.unclean = false;
        st.end += out.items.len;
        st.last_index = last;
    }

    /// Begins a new log file with what the log is now, and then lets go of the old one.
    fn saveAnew(self: *Node, io: Io, dir: Io.Dir) !void {
        const st = &self.store;
        const seq = st.seq + 1;
        var salt: [8]u8 = undefined;
        try io.randomSecure(&salt);
        var name_buf: [40]u8 = undefined;
        const file = try createPrivate(io, dir, logName(&name_buf, seq));
        errdefer file.close(io);
        try file.writePositionalAll(io, log_magic, 0);
        try file.writePositionalAll(io, &salt, log_magic.len);
        var end: u64 = log_head;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        for (0..self.log.items.len) |i| {
            out.clearRetainingCapacity();
            try self.putFrame(&out, salt, self.log.items[i..][0..1]);
            try file.writePositionalAll(io, out.items, end);
            end += out.items.len;
        }
        try power.syncFile(io, file);
        power.syncDir(io, dir);
        try self.saveMeta(io, dir, seq);
        // From here on it is the new one that counts.
        const old = st.seq;
        const had = st.file != null;
        st.close();
        st.* = .{
            .io = io,
            .file = file,
            .seq = seq,
            .salt = salt,
            .end = end,
            .term = self.current_term,
            .voted_for = self.voted_for,
            .base_index = self.base_index,
            .base_term = self.base_term,
            .last_index = self.lastLogIndex(),
        };
        if (had) dir.deleteFile(io, logName(&name_buf, old)) catch {};
    }

    fn putFrame(self: *const Node, out: *std.ArrayList(u8), salt: [8]u8, entries: []const LogEntry) !void {
        const a = self.allocator;
        const start = out.items.len;
        try out.appendSlice(a, &salt);
        try out.appendNTimes(a, 0, frame_head - salt.len);
        for (entries) |e| try putEntry(a, out, e);
        const body = out.items[start + frame_head ..];
        const len = std.math.cast(u32, body.len) orelse return error.FileTooBig;
        std.mem.writeInt(u32, out.items[start + 8 ..][0..4], len, .little);
        std.mem.writeInt(u32, out.items[start + 12 ..][0..4], std.hash.Crc32.hash(body), .little);
    }

    fn saveMeta(self: *const Node, io: Io, dir: Io.Dir, seq: u64) !void {
        var bytes: [meta_len]u8 = undefined;
        @memcpy(bytes[0..8], meta_magic);
        for ([_]u64{ self.node_id, self.current_term, self.voted_for orelse 0, self.base_index, self.base_term, seq, 0 }, 0..) |value, i| {
            std.mem.writeInt(u64, bytes[12 + i * 8 ..][0..8], value, .little);
        }
        std.mem.writeInt(u32, bytes[8..12], std.hash.Crc32.hash(bytes[12..]), .little);
        try replaceFile(io, dir, meta_tmp, meta_name, &bytes);
    }

    /// Whether `dir` is of a node of a cluster.
    pub fn isThere(io: Io, dir: Io.Dir) bool {
        for ([_][]const u8{ meta_name, legacy_name }) |name| {
            if (dir.access(io, name, .{})) |_| return true else |_| {}
        }
        return false;
    }

    /// Restores what `save` wrote, if anything. `found` says what there was. How far the log
    /// had been applied is not known here: `last_applied` is at the log's beginning.
    pub fn load(self: *Node, io: Io, dir: Io.Dir) !void {
        const meta = dir.readFileAlloc(io, meta_name, self.allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => return self.loadLegacy(io, dir),
            else => return err,
        };
        defer self.allocator.free(meta);
        if (meta.len != meta_len or !std.mem.eql(u8, meta[0..8], meta_magic)) return error.CorruptRaftState;
        if (std.hash.Crc32.hash(meta[12..]) != std.mem.readInt(u32, meta[8..12], .little)) return error.CorruptRaftState;
        var pos: usize = 12;
        if (try takeInt(meta, &pos, u64) != self.node_id) return error.OtherRaftNode;
        self.current_term = try takeInt(meta, &pos, u64);
        const voted = try takeInt(meta, &pos, u64);
        self.voted_for = if (voted == 0) null else voted;
        self.base_index = try takeInt(meta, &pos, u64);
        self.base_term = try takeInt(meta, &pos, u64);
        const seq = try takeInt(meta, &pos, u64);
        self.dropFront(self.log.items.len);

        var name_buf: [40]u8 = undefined;
        const file = dir.openFile(io, logName(&name_buf, seq), .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return error.CorruptRaftState,
            else => return err,
        };
        errdefer file.close(io);
        const size = try file.length(io);
        var head: [log_head]u8 = undefined;
        if (try file.readPositionalAll(io, &head, 0) != log_head or !std.mem.eql(u8, head[0..8], log_magic)) return error.CorruptRaftState;
        const salt = head[8..16].*;
        var end: u64 = log_head;
        while (try self.loadFrame(io, file, salt, end, size)) |next| end = next;
        if (end < size) {
            // The end of the last save, cut short: no one was told it was done. Unless more
            // was saved after it, which is then lost to us and must not be passed over.
            if (try foundAfter(io, file, salt, end + 1, size)) return error.CorruptRaftState;
            self.cut_bytes = size - end;
            try file.setLength(io, end);
            try power.syncFile(io, file);
        }
        self.store.close();
        self.store = .{
            .io = io,
            .file = file,
            .seq = seq,
            .salt = salt,
            .end = end,
            .term = self.current_term,
            .voted_for = self.voted_for,
            .base_index = self.base_index,
            .base_term = self.base_term,
            .last_index = self.lastLogIndex(),
        };
        // What a save that was cut short, or its tidying up, left behind.
        for ([_]u64{ seq + 1, seq -| 1 }) |other| {
            if (other != seq) dir.deleteFile(io, logName(&name_buf, other)) catch {};
        }
        self.found = .state;
        self.current_term = @max(self.current_term, self.lastLogTerm());
        self.commit_index = self.base_index;
        self.afterLoad();
    }

    fn afterLoad(self: *Node) void {
        self.last_applied = self.base_index;
        const alone = self.enabled() and self.remotePeerCount() == 0;
        if (alone) self.commit_index = self.lastLogIndex();
        self.role = if (alone) .leader else .follower;
        self.leader_id = if (alone) self.node_id else null;
    }

    /// Reads one frame's entries into the log and returns where the next begins. Null when
    /// there is no whole one at `at`.
    fn loadFrame(self: *Node, io: Io, file: Io.File, salt: [8]u8, at: u64, size: u64) !?u64 {
        var head: [frame_head]u8 = undefined;
        if (size - at < frame_head) return null;
        if (try file.readPositionalAll(io, &head, at) != frame_head) return null;
        if (!std.mem.eql(u8, head[0..8], &salt)) return null;
        const len = std.mem.readInt(u32, head[8..12], .little);
        if (len > size - at - frame_head) return null;
        const body = try self.allocator.alloc(u8, len);
        defer self.allocator.free(body);
        if (try file.readPositionalAll(io, body, at + frame_head) != len) return null;
        if (std.hash.Crc32.hash(body) != std.mem.readInt(u32, head[12..16], .little)) return null;
        var pos: usize = 0;
        while (pos < body.len) {
            const e = try takeEntry(body, &pos);
            if (e.index != self.lastLogIndex() + 1) return error.CorruptRaftState;
            try self.keep(e);
        }
        return at + frame_head + len;
    }

    /// Whether another frame begins somewhere in the file from `from` on.
    fn foundAfter(io: Io, file: Io.File, salt: [8]u8, from: u64, size: u64) !bool {
        var buf: [64 * 1024]u8 = undefined;
        var at = from;
        while (at < size) {
            const got = try file.readPositionalAll(io, &buf, at);
            if (std.mem.indexOf(u8, buf[0..got], &salt) != null) return true;
            if (got < buf.len) return false;
            at += got - (salt.len - 1);
        }
        return false;
    }

    /// Adds a copy of an entry to the log.
    fn keep(self: *Node, e: LogEntry) !void {
        const ns = try self.allocator.dupe(u8, e.namespace);
        errdefer self.allocator.free(ns);
        const col = try self.allocator.dupe(u8, e.collection);
        errdefer self.allocator.free(col);
        const pay = try self.allocator.dupe(u8, e.payload);
        errdefer self.allocator.free(pay);
        try self.log.append(self.allocator, .{ .term = e.term, .index = e.index, .kind = e.kind, .namespace = ns, .collection = col, .payload = pay });
    }

    /// Reads the one file an earlier version kept, however large, and writes what is in it as
    /// this one does.
    fn loadLegacy(self: *Node, io: Io, dir: Io.Dir) !void {
        const bytes = dir.readFileAlloc(io, legacy_name, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(bytes);
        if (bytes.len < 12) return error.CorruptRaftState;
        const is_v2 = std.mem.eql(u8, bytes[0..8], legacy_magic_v2);
        if (!is_v2 and !std.mem.eql(u8, bytes[0..8], legacy_magic_v1)) return error.CorruptRaftState;
        if (std.hash.Crc32.hash(bytes[12..]) != std.mem.readInt(u32, bytes[8..12], .little)) return error.CorruptRaftState;

        var pos: usize = 12;
        self.current_term = try takeInt(bytes, &pos, u64);
        const voted = try takeInt(bytes, &pos, u64);
        self.voted_for = if (voted == 0) null else voted;
        const commit = try takeInt(bytes, &pos, u64);
        self.base_index = if (is_v2) try takeInt(bytes, &pos, u64) else 0;
        self.base_term = if (is_v2) try takeInt(bytes, &pos, u64) else 0;
        const count = try takeInt(bytes, &pos, u32);
        self.dropFront(self.log.items.len);
        for (0..count) |_| {
            const e = try takeEntry(bytes, &pos);
            if (e.index != self.lastLogIndex() + 1) return error.CorruptRaftState;
            try self.keep(e);
        }
        if (pos != bytes.len) return error.CorruptRaftState;
        self.found = .legacy;
        self.commit_index = @min(@max(commit, self.base_index), self.lastLogIndex());
        self.afterLoad();
    }
};

fn putEntry(allocator: Allocator, out: *std.ArrayList(u8), e: LogEntry) !void {
    try putInt(allocator, out, u64, e.term);
    try putInt(allocator, out, u64, e.index);
    try out.append(allocator, @backingInt(e.kind));
    try putBytes(allocator, out, e.namespace);
    try putBytes(allocator, out, e.collection);
    try putBytes(allocator, out, e.payload);
}

/// The entry points into `bytes`.
fn takeEntry(bytes: []const u8, pos: *usize) error{CorruptRaftState}!LogEntry {
    const term = try takeInt(bytes, pos, u64);
    const index = try takeInt(bytes, pos, u64);
    const kind = std.enums.fromInt(CommandKind, try takeInt(bytes, pos, u8)) orelse return error.CorruptRaftState;
    return .{ .term = term, .index = index, .kind = kind, .namespace = try takeBytes(bytes, pos), .collection = try takeBytes(bytes, pos), .payload = try takeBytes(bytes, pos) };
}

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn putBytes(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    try putInt(allocator, out, u32, @intCast(data.len));
    try out.appendSlice(allocator, data);
}

fn takeInt(bytes: []const u8, pos: *usize, comptime T: type) error{CorruptRaftState}!T {
    if (bytes.len - pos.* < @sizeOf(T)) return error.CorruptRaftState;
    const v = std.mem.readInt(T, bytes[pos.*..][0..@sizeOf(T)], .little);
    pos.* += @sizeOf(T);
    return v;
}

fn takeBytes(bytes: []const u8, pos: *usize) error{CorruptRaftState}![]const u8 {
    const n = try takeInt(bytes, pos, u32);
    if (bytes.len - pos.* < n) return error.CorruptRaftState;
    const slice = bytes[pos.* .. pos.* + n];
    pos.* += n;
    return slice;
}

// ---------------------------------------------------------------------------
// Deterministic multi-node Raft consensus tests
// ---------------------------------------------------------------------------

test "3-node Raft cluster elects leader, commits on quorum, and survives leader failover" {
    const allocator = std.testing.allocator;
    const specs = [_]PeerSpec{
        .{ .id = 1, .url = "http://10.42.0.10:8108" },
        .{ .id = 2, .url = "http://10.42.0.11:8108" },
        .{ .id = 3, .url = "http://10.42.0.12:8108" },
    };
    var n1 = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer n1.deinit();
    var n2 = try Node.init(allocator, .{ .node_id = 2, .peers = &specs });
    defer n2.deinit();
    var n3 = try Node.init(allocator, .{ .node_id = 3, .peers = &specs });
    defer n3.deinit();

    try std.testing.expectEqual(@as(usize, 2), n1.quorumSize());

    // Node 1 starts election and wins quorum with Node 2's vote.
    const req_vote = n1.startElection();
    const r2 = n2.handleRequestVote(req_vote);
    try std.testing.expect(r2.vote_granted);
    try std.testing.expect(n1.handleVoteReply(2, r2));
    try std.testing.expectEqual(Role.leader, n1.role);

    // Follower rejects direct propose with NotLeader so HTTP layer forwards to leaderUrl().
    try std.testing.expectError(error.NotLeader, n2.propose(.upsert_doc, "default", "items", "{\"id\":\"1\"}"));

    // Leader proposes two writes; uncommitted until a follower acknowledges.
    const idx1 = try n1.propose(.upsert_doc, "default", "items", "{\"id\":\"1\",\"name\":\"Trail\"}");
    const idx2 = try n1.propose(.upsert_doc, "default", "items", "{\"id\":\"2\",\"name\":\"Road\"}");
    try std.testing.expectEqual(@as(u64, 1), idx1);
    try std.testing.expectEqual(@as(u64, 2), idx2);
    try std.testing.expectEqual(@as(u64, 0), n1.commit_index);

    // Replicate to Node 2 -> reaches quorum (2 of 3) and commits both entries!
    const ae2 = try n1.buildAppendEntries(2);
    const reply2 = try n2.handleAppendEntries(ae2);
    try std.testing.expect(reply2.success);
    n1.handleAppendReply(2, reply2);
    try std.testing.expectEqual(@as(u64, 2), n1.commit_index);
    try std.testing.expectEqualStrings("http://10.42.0.10:8108", n2.leaderUrl().?);

    // Heartbeat notifies Node 2 of commit_index=2; Node 2 applies both committed entries.
    const hb2 = try n1.buildAppendEntries(2);
    _ = try n2.handleAppendEntries(hb2);
    try std.testing.expectEqual(@as(u64, 2), n2.commit_index);
    const applied2 = n2.takeCommitted();
    try std.testing.expectEqual(@as(usize, 2), applied2.len);

    // Simulate Node 1 crash: Node 3 (stale log, index 0) MUST NOT win Node 2's vote!
    const stale_vote = n3.startElection();
    const deny = n2.handleRequestVote(stale_vote);
    try std.testing.expect(!deny.vote_granted);

    // Node 2 (up-to-date log) starts election in term 3 and wins Node 3's vote!
    const valid_vote = n2.startElection();
    const grant = n3.handleRequestVote(valid_vote);
    try std.testing.expect(grant.vote_granted);
    try std.testing.expect(n2.handleVoteReply(3, grant));
    try std.testing.expectEqual(Role.leader, n2.role);

    // New leader Node 2 proposes entry 3 and catches up Node 3 completely.
    const idx3 = try n2.propose(.delete_doc, "default", "items", "1");
    try std.testing.expectEqual(@as(u64, 3), idx3);
    // First AppendEntries detects log gap on Node 3 and backtracks via conflict_index.
    const probe3 = try n2.buildAppendEntries(3);
    const fail3 = try n3.handleAppendEntries(probe3);
    try std.testing.expect(!fail3.success);
    n2.handleAppendReply(3, fail3);

    const catchup3 = try n2.buildAppendEntries(3);
    const ok3 = try n3.handleAppendEntries(catchup3);
    try std.testing.expect(ok3.success);
    n2.handleAppendReply(3, ok3);
    try std.testing.expectEqual(@as(u64, 3), n2.commit_index);
    try std.testing.expectEqual(@as(u64, 3), n3.lastLogIndex());

    // Old leader Node 1 returns from partition -> sees higher term and steps down cleanly!
    const heal1 = try n2.buildAppendEntries(1);
    const reply1 = try n1.handleAppendEntries(heal1);
    try std.testing.expect(reply1.success);
    try std.testing.expectEqual(Role.follower, n1.role);
    try std.testing.expectEqual(@as(?u64, 2), n1.leader_id);
}

test "Raft state and log survive crash-recovery save and load" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const specs = [_]PeerSpec{.{ .id = 1, .url = "http://127.0.0.1:8108" }};
    {
        var node = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
        defer node.deinit();
        _ = try node.propose(.upsert_doc, "default", "books", "{\"id\":\"42\",\"title\":\"Raft\"}");
        try node.save(io, tmp.dir);
    }
    var reloaded = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer reloaded.deinit();
    try reloaded.load(io, tmp.dir);
    try std.testing.expectEqual(@as(u64, 1), reloaded.current_term);
    try std.testing.expectEqual(@as(?u64, 1), reloaded.voted_for);
    try std.testing.expectEqual(@as(u64, 1), reloaded.lastLogIndex());
    try std.testing.expectEqualStrings("books", reloaded.log.items[0].collection);
    try std.testing.expectEqualStrings("{\"id\":\"42\",\"title\":\"Raft\"}", reloaded.log.items[0].payload);
}

test "Raft log compaction bounds memory/disk and Pre-Vote does not disrupt cluster term" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const specs = [_]PeerSpec{
        .{ .id = 1, .url = "http://127.0.0.1:9101" },
        .{ .id = 2, .url = "http://127.0.0.1:9102" },
        .{ .id = 3, .url = "http://127.0.0.1:9103" },
    };
    var n1 = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer n1.deinit();
    var n2 = try Node.init(allocator, .{ .node_id = 2, .peers = &specs });
    defer n2.deinit();
    var n3 = try Node.init(allocator, .{ .node_id = 3, .peers = &specs });
    defer n3.deinit();

    // Elect node 1 in term 1.
    const rv = n1.startElection();
    try std.testing.expect(n1.handleVoteReply(2, n2.handleRequestVote(rv)));
    try std.testing.expectEqual(Role.leader, n1.role);

    // Propose and replicate 5 entries across n1 and n2.
    for (0..5) |_| {
        _ = try n1.propose(.upsert_doc, "default", "items", "{\"id\":\"x\"}");
    }
    const ae = try n1.buildAppendEntries(2);
    const rep = try n2.handleAppendEntries(ae);
    try std.testing.expect(rep.success);
    n1.handleAppendReply(2, rep);
    try std.testing.expectEqual(@as(u64, 5), n1.commit_index);

    // Apply & compact first 4 entries on n1.
    try std.testing.expectEqual(@as(usize, 5), n1.takeCommitted().len);
    n1.compact(4);
    try std.testing.expectEqual(@as(u64, 4), n1.base_index);
    try std.testing.expectEqual(@as(u64, 1), n1.base_term);
    try std.testing.expectEqual(@as(usize, 1), n1.log.items.len);
    try std.testing.expectEqual(@as(u64, 5), n1.lastLogIndex());
    try std.testing.expectEqual(@as(?u64, 1), n1.termAt(4));
    try std.testing.expectEqual(@as(?u64, null), n1.termAt(3));

    // Persist compacted log and verify reload preserves base_index/base_term and suffix.
    try n1.save(io, tmp.dir);
    var reloaded = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer reloaded.deinit();
    try reloaded.load(io, tmp.dir);
    try std.testing.expectEqual(@as(u64, 4), reloaded.base_index);
    try std.testing.expectEqual(@as(u64, 1), reloaded.base_term);
    try std.testing.expectEqual(@as(u64, 5), reloaded.lastLogIndex());
    try std.testing.expectEqual(@as(usize, 1), reloaded.log.items.len);

    // Partitioned stale node 3 sends Pre-Vote with higher term: n1 rejects WITHOUT stepping down or bumping term!
    var pv = n3.startPreVote();
    pv.term = 99;
    const pv_reply = n1.handleRequestVote(pv);
    try std.testing.expect(!pv_reply.vote_granted);
    try std.testing.expectEqual(@as(u64, 1), n1.current_term);
    try std.testing.expectEqual(Role.leader, n1.role);
}

test "wave 7: InstallSnapshot catch-up, CheckQuorum step-down, Pre-Vote leader lease, empty heartbeat state_changed=false, dynamic membership" {
    const allocator = std.testing.allocator;
    const specs = [_]PeerSpec{
        .{ .id = 1, .url = "http://127.0.0.1:9201" },
        .{ .id = 2, .url = "http://127.0.0.1:9202" },
        .{ .id = 3, .url = "http://127.0.0.1:9203" },
    };
    var n1 = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer n1.deinit();
    var n2 = try Node.init(allocator, .{ .node_id = 2, .peers = &specs });
    defer n2.deinit();
    var n3 = try Node.init(allocator, .{ .node_id = 3, .peers = &specs });
    defer n3.deinit();

    // Elect n1, replicate 4 entries to n2, compact n1 up to 4.
    const rv = n1.startElection();
    try std.testing.expect(n1.handleVoteReply(2, n2.handleRequestVote(rv)));
    for (0..4) |_| _ = try n1.propose(.upsert_doc, "default", "items", "{\"id\":\"a\"}");
    const ae2 = try n1.buildAppendEntries(2);
    const rep2 = try n2.handleAppendEntries(ae2);
    try std.testing.expect(rep2.success and rep2.state_changed);
    n1.handleAppendReply(2, rep2);
    _ = n1.takeCommitted();
    n1.compact(4);

    // Empty heartbeat with unchanged commit_index sets state_changed = false (zero disk writes).
    const hb2_a = try n1.buildAppendEntries(2);
    _ = try n2.handleAppendEntries(hb2_a); // advances n2 commit_index to 4
    const hb2_b = try n1.buildAppendEntries(2);
    const rep_noop = try n2.handleAppendEntries(hb2_b);
    try std.testing.expect(rep_noop.success and !rep_noop.state_changed);

    // Node 3 is still at index 0 < n1.base_index (4): leader detects needsSnapshot(3) == true!
    n1.handleAppendReply(3, .{ .term = 1, .success = false, .match_index = 0, .conflict_index = 1 });
    try std.testing.expect(n1.needsSnapshot(3));
    const snap_rep = n3.handleInstallSnapshot(.{ .term = n1.current_term, .leader_id = 1, .last_included_index = n1.base_index, .last_included_term = n1.base_term });
    try std.testing.expect(snap_rep.success and snap_rep.state_changed);
    n1.handleSnapshotReply(3, snap_rep);
    try std.testing.expect(!n1.needsSnapshot(3));
    try std.testing.expectEqual(@as(u64, 4), n3.base_index);

    // Pre-Vote leader lease rejects probe when leader_active == true.
    const pv = n3.startPreVote();
    const pv_denied = n2.handleRequestVoteWithLease(pv, true);
    try std.testing.expect(!pv_denied.vote_granted);

    // CheckQuorum keeps leader while peers ack recently, steps down when lease expires.
    n1.recordPeerAck(2, 1_000_000);
    try std.testing.expect(n1.checkQuorum(1_200_000, 600_000));
    try std.testing.expect(!n1.checkQuorum(2_500_000, 600_000));
    try std.testing.expectEqual(Role.follower, n1.role);

    // Dynamic learner add -> promote -> remove.
    try n1.addPeer(4, "http://127.0.0.1:9204", true);
    try std.testing.expectEqual(@as(usize, 3), n1.clusterSize()); // learner doesn't inflate quorum
    try std.testing.expect(n1.promotePeer(4));
    try std.testing.expectEqual(@as(usize, 4), n1.clusterSize());
    try std.testing.expect(n1.removePeer(4));
    try std.testing.expectEqual(@as(usize, 3), n1.clusterSize());
}

fn onlyLog(io: Io, dir: Io.Dir, node: *const Node) !Io.File {
    var buf: [40]u8 = undefined;
    return dir.openFile(io, logName(&buf, node.store.seq), .{ .mode = .read_write });
}

test "a save adds to the log, and what was cut short or damaged is told apart" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var node = try Node.init(allocator, .{ .node_id = 1 });
    var ends: [4]u64 = undefined;
    var seq: u64 = 0;
    for (&ends, 0..) |*end, i| {
        var buf: [16]u8 = undefined;
        _ = try node.propose(.upsert_doc, "default", "books", try std.fmt.bufPrint(&buf, "write {d}", .{i}));
        try node.save(io, tmp.dir);
        end.* = node.store.end;
        if (i == 0) seq = node.store.seq;
        // One file, that only grows, by about as much as the write has.
        try std.testing.expectEqual(seq, node.store.seq);
        if (i > 0) try std.testing.expect(end.* - ends[i - 1] < 100);
    }
    const file = try onlyLog(io, tmp.dir, &node);
    defer file.close(io);
    node.deinit();
    const whole = try allocator.alloc(u8, @intCast(ends[3]));
    defer allocator.free(whole);
    try std.testing.expectEqual(whole.len, try file.readPositionalAll(io, whole, 0));

    // Cut anywhere in the last save, those before it are there, and more can be added.
    var cut = ends[2];
    while (cut < ends[3]) : (cut += 7) {
        try file.setLength(io, 0);
        try file.writePositionalAll(io, whole[0..@intCast(cut)], 0);
        for ([_]u64{ 3, 4 }) |want| {
            var again = try Node.init(allocator, .{ .node_id = 1 });
            defer again.deinit();
            try again.load(io, tmp.dir);
            try std.testing.expectEqual(want, again.lastLogIndex());
            try std.testing.expectEqualStrings("write 2", again.log.items[2].payload);
            if (want == 3) {
                _ = try again.propose(.upsert_doc, "default", "books", "after");
                try again.save(io, tmp.dir);
            }
        }
    }

    // One wrong byte in an entry with others after it: they are not passed over in silence.
    try file.setLength(io, 0);
    try file.writePositionalAll(io, whole, 0);
    try file.writePositionalAll(io, &.{whole[@intCast(ends[1] - 1)] ^ 1}, ends[1] - 1);
    var damaged = try Node.init(allocator, .{ .node_id = 1 });
    defer damaged.deinit();
    try std.testing.expectError(error.CorruptRaftState, damaged.load(io, tmp.dir));
    // Nor does another node take it for its own.
    var other = try Node.init(allocator, .{ .node_id = 2 });
    defer other.deinit();
    try std.testing.expectError(error.OtherRaftNode, other.load(io, tmp.dir));
}

test "the log is let go of by its size too, and is no larger on disk" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var node = try Node.init(allocator, .{ .node_id = 1, .log_keep_bytes = 3000, .log_max_bytes = 10_000, .log_full_bytes = 20_000, .max_entry_bytes = 5000 });
    defer node.deinit();
    const payload: []const u8 = &@as([1000]u8, @splat('x'));
    for (0..100) |_| {
        const index = try node.propose(.upsert_doc, "default", "books", payload);
        try node.save(io, tmp.dir);
        try std.testing.expectEqual(index, node.nextCommitted().?.index);
        node.markApplied(index);
        if (node.compactTarget()) |target| {
            node.compact(target);
            try node.save(io, tmp.dir);
        }
        try std.testing.expect(node.store.end < 13_000);
    }
    try std.testing.expectEqual(@as(u64, 100), node.lastLogIndex());
    // One too large is refused, and so is any when nothing is applied.
    try std.testing.expectError(error.BodyTooLarge, node.propose(.upsert_doc, "default", "books", &@as([5000]u8, @splat('x'))));
    var taken: usize = 0;
    while (node.propose(.upsert_doc, "default", "books", payload)) |_| taken += 1 else |err| try std.testing.expectEqual(error.LogFull, err);
    try std.testing.expect(taken > 10 and taken < 20);
}

test "what an earlier version kept is read, and a message comes out as it went in" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entries = [_]LogEntry{
        .{ .term = 3, .index = 8, .kind = .upsert_doc, .namespace = "default", .collection = "books", .payload = "\xff\x00\"not text\"" },
        .{ .term = 4, .index = 9, .kind = .noop, .namespace = "", .collection = "", .payload = "" },
    };
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(allocator);
    try old.appendSlice(allocator, legacy_magic_v2 ++ "\x00\x00\x00\x00");
    for ([_]u64{ 5, 2, 8, 7, 3 }) |value| try putInt(allocator, &old, u64, value);
    try putInt(allocator, &old, u32, entries.len);
    for (entries) |e| try putEntry(allocator, &old, e);
    std.mem.writeInt(u32, old.items[8..12], std.hash.Crc32.hash(old.items[12..]), .little);
    try tmp.dir.writeFile(io, .{ .sub_path = legacy_name, .data = old.items });

    const specs = [_]PeerSpec{ .{ .id = 1, .url = "http://127.0.0.1:1" }, .{ .id = 2, .url = "http://127.0.0.1:2" } };
    var node = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer node.deinit();
    try node.load(io, tmp.dir);
    try std.testing.expect(node.found == .legacy);
    try node.save(io, tmp.dir);
    var again = try Node.init(allocator, .{ .node_id = 1, .peers = &specs });
    defer again.deinit();
    try again.load(io, tmp.dir);
    try std.testing.expect(again.found == .state);
    for ([_]*Node{ &node, &again }) |one| {
        try std.testing.expectEqual(@as(u64, 5), one.current_term);
        try std.testing.expectEqual(@as(?u64, 2), one.voted_for);
        try std.testing.expectEqual(@as(u64, 7), one.base_index);
        try std.testing.expectEqual(@as(u64, 9), one.lastLogIndex());
        try std.testing.expectEqualStrings(entries[0].payload, one.log.items[0].payload);
    }

    const args = AppendEntriesArgs{ .term = 4, .leader_id = 2, .prev_log_index = 7, .prev_log_term = 3, .entries = &entries, .leader_commit = 8 };
    const bytes = try encodeAppend(allocator, args);
    defer allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const read = try decodeAppend(arena.allocator(), bytes);
    try std.testing.expectEqualDeep(args, read);
    for (0..bytes.len) |cut| try std.testing.expectError(error.InvalidMessage, decodeAppend(arena.allocator(), bytes[0..cut]));

    // One entry goes however large, and small ones together.
    try std.testing.expectEqual(@as(usize, 1), Node.oneMessage(&entries, 64, 1).len);
    try std.testing.expectEqual(@as(usize, 2), Node.oneMessage(&entries, 64, 1000).len);
    try std.testing.expectEqual(@as(usize, 1), Node.oneMessage(&entries, 1, 1000).len);
}

test "how far the log was applied outlives a write that was cut short" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(try Applied.open(io, tmp.dir) == null);
    var applied = try Applied.create(io, tmp.dir, 5);
    for (6..10) |index| try applied.write(index, false);
    const last: u64 = @as(u64, applied.slot +% 1) * Applied.apart;
    applied.close();
    var again = (try Applied.open(io, tmp.dir)).?;
    try std.testing.expectEqual(@as(u64, 9), again.index);
    try again.file.writePositionalAll(io, "rubbish", last + 4);
    again.close();
    again = (try Applied.open(io, tmp.dir)).?;
    try std.testing.expectEqual(@as(u64, 8), again.index);
    // The next goes where the rubbish is, and not over the one that is whole.
    try again.write(9, true);
    try std.testing.expectEqual(@as(u64, 9), again.index);
    again.close();
}
