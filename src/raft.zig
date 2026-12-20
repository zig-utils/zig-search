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
//! - Crash-safe persistence: CRC32-verified atomic temp-file + rename to `raft.bin`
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
};

pub const LogEntry = struct {
    term: u64,
    index: u64,
    kind: CommandKind,
    namespace: []const u8,
    collection: []const u8,
    payload: []const u8,
};

pub const Peer = struct {
    id: u64,
    url: []const u8,
    next_index: u64 = 1,
    match_index: u64 = 0,
    vote_granted: bool = false,
    is_learner: bool = false,
    last_ack_ns: u64 = 0,
};

pub const Config = struct {
    node_id: u64 = 0,
    peers: []const PeerSpec = &.{},
    election_timeout_ms: u32 = 300,
    heartbeat_interval_ms: u32 = 100,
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
    /// True only when durable Raft state (term, voted_for, commit_index, or log entries) changed.
    /// Empty heartbeats leave this false so followers skip unnecessary `raft.bin` rewrites/fsyncs.
    state_changed: bool = false,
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

const state_magic_v1 = "ZSRAFT01";
const state_magic = "ZSRAFT02";
const state_name = "raft.bin";
const state_tmp = "raft.bin.tmp";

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

    pub fn init(allocator: Allocator, cfg: Config) !Node {
        var self = Node{
            .allocator = allocator,
            .node_id = cfg.node_id,
            .election_timeout_ms = cfg.election_timeout_ms,
            .heartbeat_interval_ms = cfg.heartbeat_interval_ms,
        };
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

    /// Records a successful RPC acknowledgement timestamp for `peer_id` (used by `checkQuorum`).
    pub fn recordPeerAck(self: *Node, peer_id: u64, now_ns: u64) void {
        for (self.peers.items) |*p| {
            if (p.id == peer_id) {
                p.last_ack_ns = now_ns;
                return;
            }
        }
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
        if (self.role != .leader or self.base_index == 0) return false;
        for (self.peers.items) |p| {
            if (p.id == peer_id) return p.next_index <= self.base_index;
        }
        return false;
    }

    /// Installs a snapshot boundary from the leader, discarding any superseded log prefix and
    /// advancing `base_index`/`base_term`/`commit_index`/`last_applied`.
    pub fn handleInstallSnapshot(self: *Node, args: InstallSnapshotArgs) InstallSnapshotReply {
        if (args.term < self.current_term) {
            return .{ .term = self.current_term, .success = false, .match_index = self.lastLogIndex() };
        }
        var changed = false;
        if (args.term > self.current_term) {
            self.stepDown(args.term);
            changed = true;
        } else if (self.role != .follower) {
            self.role = .follower;
        }
        self.leader_id = args.leader_id;

        if (args.last_included_index <= self.base_index) {
            return .{ .term = self.current_term, .success = true, .match_index = self.lastLogIndex(), .state_changed = changed };
        }

        // Discard entire local log if snapshot overtakes it; otherwise keep suffix after last_included_index.
        if (args.last_included_index >= self.lastLogIndex()) {
            for (self.log.items) |e| self.freeEntry(e);
            self.log.clearRetainingCapacity();
        } else {
            const drop_count: usize = @intCast(args.last_included_index - self.base_index);
            const matches_term = (self.log.items[drop_count - 1].term == args.last_included_term);
            if (matches_term) {
                for (self.log.items[0..drop_count]) |e| self.freeEntry(e);
                const rem = self.log.items.len - drop_count;
                std.mem.copyForwards(LogEntry, self.log.items[0..rem], self.log.items[drop_count..]);
                self.log.items.len = rem;
            } else {
                for (self.log.items) |e| self.freeEntry(e);
                self.log.clearRetainingCapacity();
            }
        }
        self.base_index = args.last_included_index;
        self.base_term = args.last_included_term;
        if (self.commit_index < args.last_included_index) self.commit_index = args.last_included_index;
        if (self.last_applied < args.last_included_index) self.last_applied = args.last_included_index;
        return .{ .term = self.current_term, .success = true, .match_index = self.lastLogIndex(), .state_changed = true };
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
            if (reply.match_index > p.match_index) p.match_index = reply.match_index;
            p.next_index = @max(p.match_index + 1, self.base_index + 1);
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
        const index = self.lastLogIndex() + 1;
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
            if (reply.success) {
                if (reply.match_index > p.match_index) p.match_index = reply.match_index;
                p.next_index = p.match_index + 1;
            } else {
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

    /// Discards applied log entries up through `up_to_index` (clamped to `min(commit_index, last_applied)`),
    /// keeping `raft.bin` bounded across long cluster lifetimes.
    pub fn compact(self: *Node, up_to_index: u64) void {
        const target = @min(up_to_index, @min(self.commit_index, self.last_applied));
        if (target <= self.base_index) return;
        const drop_count: usize = @min(@as(usize, @intCast(target - self.base_index)), self.log.items.len);
        if (drop_count == 0) return;
        const new_base_term = self.log.items[drop_count - 1].term;
        for (self.log.items[0..drop_count]) |entry| self.freeEntry(entry);
        const rem = self.log.items.len - drop_count;
        if (rem > 0) {
            std.mem.copyForwards(LogEntry, self.log.items[0..rem], self.log.items[drop_count..]);
        }
        self.log.items.len = rem;
        self.base_index += @as(u64, @intCast(drop_count));
        self.base_term = new_base_term;
    }

    /// Persists `current_term`, `voted_for`, `commit_index`, compaction base, and the uncompacted Raft log atomically to `raft.bin`.
    pub fn save(self: *const Node, io: Io, dir: Io.Dir) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, state_magic);
        try out.appendSlice(self.allocator, &.{ 0, 0, 0, 0 }); // CRC32 placeholder
        try putInt(self.allocator, &out, u64, self.current_term);
        try putInt(self.allocator, &out, u64, self.voted_for orelse 0);
        try putInt(self.allocator, &out, u64, self.commit_index);
        try putInt(self.allocator, &out, u64, self.base_index);
        try putInt(self.allocator, &out, u64, self.base_term);
        try putInt(self.allocator, &out, u32, @intCast(self.log.items.len));
        for (self.log.items) |e| {
            try putInt(self.allocator, &out, u64, e.term);
            try putInt(self.allocator, &out, u64, e.index);
            try out.append(self.allocator, @backingInt(e.kind));
            try putBytes(self.allocator, &out, e.namespace);
            try putBytes(self.allocator, &out, e.collection);
            try putBytes(self.allocator, &out, e.payload);
        }
        std.mem.writeInt(u32, out.items[8..12], std.hash.Crc32.hash(out.items[12..]), .little);

        {
            const file = try dir.createFile(io, state_tmp, .{ .permissions = if (comptime @import("builtin").os.tag != .windows) .fromMode(0o600) else .default_file });
            defer file.close(io);
            if (comptime @import("builtin").os.tag != .windows) {
                file.setPermissions(io, .fromMode(0o600)) catch {};
            }
            try file.writePositionalAll(io, out.items, 0);
            try power.syncFile(io, file);
        }
        try dir.rename(state_tmp, dir, state_name, io);
        power.syncDir(io, dir);
    }

    /// Restores `current_term`, `voted_for`, compaction base, and the Raft log from `raft.bin` if present.
    pub fn load(self: *Node, io: Io, dir: Io.Dir) !void {
        const bytes = dir.readFileAlloc(io, state_name, self.allocator, .limited(1024 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(bytes);
        if (bytes.len < 12) return error.CorruptRaftState;
        const is_v2 = std.mem.eql(u8, bytes[0..8], state_magic);
        const is_v1 = std.mem.eql(u8, bytes[0..8], state_magic_v1);
        if (!is_v1 and !is_v2) return error.CorruptRaftState;
        if (std.hash.Crc32.hash(bytes[12..]) != std.mem.readInt(u32, bytes[8..12], .little)) return error.CorruptRaftState;

        var pos: usize = 12;
        self.current_term = try takeInt(bytes, &pos, u64);
        const voted = try takeInt(bytes, &pos, u64);
        self.voted_for = if (voted == 0) null else voted;
        self.commit_index = try takeInt(bytes, &pos, u64);
        self.base_index = if (is_v2) try takeInt(bytes, &pos, u64) else 0;
        self.base_term = if (is_v2) try takeInt(bytes, &pos, u64) else 0;
        const count = try takeInt(bytes, &pos, u32);
        for (self.log.items) |entry| self.freeEntry(entry);
        self.log.clearRetainingCapacity();

        for (0..count) |i| {
            const term = try takeInt(bytes, &pos, u64);
            const index = try takeInt(bytes, &pos, u64);
            if (index != self.base_index + @as(u64, @intCast(i)) + 1) return error.CorruptRaftState;
            if (pos >= bytes.len) return error.CorruptRaftState;
            const kind = std.enums.fromInt(CommandKind, bytes[pos]) orelse return error.CorruptRaftState;
            pos += 1;
            const ns = try self.allocator.dupe(u8, try takeBytes(bytes, &pos));
            errdefer self.allocator.free(ns);
            const col = try self.allocator.dupe(u8, try takeBytes(bytes, &pos));
            errdefer self.allocator.free(col);
            const pay = try self.allocator.dupe(u8, try takeBytes(bytes, &pos));
            errdefer self.allocator.free(pay);
            try self.log.append(self.allocator, .{
                .term = term,
                .index = index,
                .kind = kind,
                .namespace = ns,
                .collection = col,
                .payload = pay,
            });
        }
        if (pos != bytes.len) return error.CorruptRaftState;
        if (self.commit_index < self.base_index) self.commit_index = self.base_index;
        if (self.commit_index > self.lastLogIndex()) self.commit_index = self.lastLogIndex();
        self.last_applied = self.base_index;
        self.role = if (self.enabled() and self.remotePeerCount() == 0) .leader else .follower;
        self.leader_id = if (self.role == .leader) self.node_id else null;
    }
};

fn putInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn putBytes(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    try putInt(allocator, out, u32, @intCast(data.len));
    try out.appendSlice(allocator, data);
}

fn takeInt(bytes: []const u8, pos: *usize, comptime T: type) !T {
    if (pos.* + @sizeOf(T) > bytes.len) return error.CorruptRaftState;
    const v = std.mem.readInt(T, bytes[pos.*..][0..@sizeOf(T)], .little);
    pos.* += @sizeOf(T);
    return v;
}

fn takeBytes(bytes: []const u8, pos: *usize) ![]const u8 {
    const n = try takeInt(bytes, pos, u32);
    if (pos.* + n > bytes.len) return error.CorruptRaftState;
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
