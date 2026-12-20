//! A finite-state transducer: an ordered map from byte strings to u64 values, stored as a
//! minimal automaton. Keys share both their prefixes and their suffixes, so a term dictionary is
//! a small fraction of the size of its terms, and it is read in place from a byte slice with no
//! decoding step, which is what lets a segment be memory-mapped.
//!
//! Looking a key up walks one transition per byte. Searching with an automaton (a prefix, or
//! later a Levenshtein automaton for typos) walks the two together, so only keys the automaton
//! can still accept are ever visited.
//!
//! Keys must be added in sorted order. The value of a key is the sum of the outputs on its path.
//!
//! Format: nodes are written one after another, children before parents. A node is addressed by
//! its last byte, which is its header, and is read backwards from there:
//!
//!     0b11......  one transition, output 0, to the node written just before this one
//!                 bytes: label, header
//!     0b10aaaooo  one transition; `aaa` + 1 is the width of the target, `ooo` of the output
//!                 bytes: output, target, label, header
//!     0b0F.....N  any node; F marks a key ending here, N marks 256 transitions
//!                 bytes: labels, targets, outputs, [final output], count, widths, header
//!
//! Targets are stored as the distance back from the start of the node. The file ends with the
//! root's address, the number of keys and a magic number.
const std = @import("std");

/// Longest key accepted, in bytes. It bounds the depth of every walk.
pub const max_key_len = 256;

const magic: u32 = 0x3154_535A; // "ZST1"
const trailer_len = 8 + 8 + 4;

pub const Error = error{ KeyOutOfOrder, KeyTooLong, InvalidFst };

fn bytesFor(value: u64) u4 {
    return @intCast((64 - @as(u8, @clz(value)) + 7) / 8);
}

inline fn readUint(data: []const u8, pos: usize, width: u4) u64 {
    if (width == 0) return 0;
    if (pos + 8 <= data.len) {
        const w = std.mem.readInt(u64, data[pos..][0..8], .little);
        const shift: u6 = @intCast((8 - @as(u8, width)) * 8);
        return (w << shift) >> shift;
    }
    var value: u64 = 0;
    var i: usize = width;
    while (i > 0) {
        i -= 1;
        value = (value << 8) | data[pos + i];
    }
    return value;
}

fn appendUint(out: []u8, value: u64, width: u4) void {
    var v = value;
    for (out[0..width]) |*byte| {
        byte.* = @truncate(v);
        v >>= 8;
    }
}

pub const Transition = struct {
    label: u8,
    out: u64,
    target: u64,
};

/// Finds `byte` in a sorted slice of distinct transition labels using linear scan (<=8),
/// 16-byte SIMD scan (<=64), or branchless binary search (>64).
inline fn findLabel(labels: []const u8, byte: u8) ?usize {
    const count = labels.len;
    if (count <= 8) {
        for (labels, 0..) |l, i| {
            if (l == byte) return i;
            if (l > byte) return null;
        }
        return null;
    }
    if (count <= 64) {
        const needle: @Vector(16, u8) = @splat(byte);
        var pos: usize = 0;
        while (pos + 16 <= count) : (pos += 16) {
            const chunk: @Vector(16, u8) = labels[pos..][0..16].*;
            const mask: u16 = @bitCast(chunk == needle);
            if (mask != 0) return pos + @ctz(mask);
            if (labels[pos + 15] > byte) return null;
        }
        while (pos < count) : (pos += 1) {
            const l = labels[pos];
            if (l == byte) return pos;
            if (l > byte) return null;
        }
        return null;
    }
    var lo: usize = 0;
    var hi: usize = count;
    while (lo < hi) {
        const mid = lo + ((hi - lo) >> 1);
        const lt = labels[mid] < byte;
        lo = if (lt) mid + 1 else lo;
        hi = if (lt) hi else mid;
    }
    if (lo < count and labels[lo] == byte) return lo;
    return null;
}

/// A node read in place.
pub const Node = struct {
    final: bool,
    final_out: u64,
    count: u16,
    kind: Kind,
    labels: usize,
    targets: usize,
    outs: usize,
    addr_width: u4,
    out_width: u4,
    start: usize,

    const Kind = enum { one_next, one, any };

    pub fn read(data: []const u8, addr: u64) Node {
        const end: usize = @intCast(addr);
        const header = data[end];
        if (header & 0xC0 == 0xC0) {
            return .{
                .final = false,
                .final_out = 0,
                .count = 1,
                .kind = .one_next,
                .labels = end - 1,
                .targets = 0,
                .outs = 0,
                .addr_width = 0,
                .out_width = 0,
                .start = end - 1,
            };
        }
        if (header & 0x80 != 0) {
            const addr_width: u4 = @intCast(((header >> 3) & 7) + 1);
            const out_width: u4 = @intCast(header & 7);
            const targets = end - 1 - addr_width;
            const outs = targets - out_width;
            return .{
                .final = false,
                .final_out = 0,
                .count = 1,
                .kind = .one,
                .labels = end - 1,
                .targets = targets,
                .outs = outs,
                .addr_width = addr_width,
                .out_width = out_width,
                .start = outs,
            };
        }
        const final = header & 0x40 != 0;
        const widths = data[end - 1];
        const count: u16 = if (header & 1 != 0) 256 else data[end - 2];
        const addr_width: u4 = @intCast((widths >> 4) + 1);
        const out_width: u4 = @intCast(widths & 0xF);
        var pos = end - 2;
        var final_out: u64 = 0;
        if (final) {
            pos -= out_width;
            final_out = readUint(data, pos, out_width);
        }
        const outs = pos - @as(usize, count) * out_width;
        const targets = outs - @as(usize, count) * addr_width;
        const labels = targets - count;
        return .{
            .final = final,
            .final_out = final_out,
            .count = count,
            .kind = .any,
            .labels = labels,
            .targets = targets,
            .outs = outs,
            .addr_width = addr_width,
            .out_width = out_width,
            .start = labels,
        };
    }

    /// The transition at `index`, in label order.
    pub fn at(self: *const Node, data: []const u8, index: usize) Transition {
        const label = data[self.labels + index];
        return switch (self.kind) {
            .one_next => .{ .label = label, .out = 0, .target = self.start - 1 },
            .one, .any => .{
                .label = label,
                .out = readUint(data, self.outs + index * self.out_width, self.out_width),
                .target = self.start - readUint(data, self.targets + index * self.addr_width, self.addr_width),
            },
        };
    }

    /// The transition on `label`, if there is one.
    pub fn find(self: *const Node, data: []const u8, label: u8) ?Transition {
        const labels = data[self.labels..][0..self.count];
        const idx = findLabel(labels, label) orelse return null;
        return self.at(data, idx);
    }
};

/// Read access to a built transducer.
pub const Fst = struct {
    data: []const u8,
    root: u64,
    /// Number of keys.
    len: u64,

    pub fn init(bytes: []const u8) Error!Fst {
        if (bytes.len < trailer_len + 3) return error.InvalidFst;
        const trailer = bytes[bytes.len - trailer_len ..];
        if (std.mem.readInt(u32, trailer[16..20], .little) != magic) return error.InvalidFst;
        const root = std.mem.readInt(u64, trailer[0..8], .little);
        if (root >= bytes.len - trailer_len) return error.InvalidFst;
        return .{
            .data = bytes[0 .. bytes.len - trailer_len],
            .root = root,
            .len = std.mem.readInt(u64, trailer[8..16], .little),
        };
    }

    pub fn node(self: *const Fst, addr: u64) Node {
        return Node.read(self.data, addr);
    }

    /// The value stored for `key`, or null.
    /// Walks node headers directly without constructing 72-byte `Node` or `Transition` structs.
    pub fn get(self: *const Fst, key: []const u8) ?u64 {
        const data = self.data;
        var addr: usize = @intCast(self.root);
        var out: u64 = 0;
        for (key) |byte| {
            const header = data[addr];
            if (header & 0xC0 == 0xC0) {
                if (data[addr - 1] != byte) return null;
                addr -= 2;
                continue;
            }
            if (header & 0x80 != 0) {
                if (data[addr - 1] != byte) return null;
                const addr_width: u4 = @intCast(((header >> 3) & 7) + 1);
                const out_width: u4 = @intCast(header & 7);
                const targets = addr - 1 - addr_width;
                const outs = targets - out_width;
                if (out_width != 0) out += readUint(data, outs, out_width);
                addr = outs - @as(usize, @intCast(readUint(data, targets, addr_width)));
                continue;
            }
            const final = header & 0x40 != 0;
            const widths = data[addr - 1];
            const count: usize = if (header & 1 != 0) 256 else data[addr - 2];
            const addr_width: u4 = @intCast((widths >> 4) + 1);
            const out_width: u4 = @intCast(widths & 0xF);
            var pos = addr - 2;
            if (final) pos -= out_width;
            const outs = pos - count * out_width;
            const targets = outs - count * addr_width;
            const labels_start = targets - count;
            const labels = data[labels_start..][0..count];
            const idx = findLabel(labels, byte) orelse return null;
            if (out_width != 0) out += readUint(data, outs + idx * out_width, out_width);
            addr = labels_start - @as(usize, @intCast(readUint(data, targets + idx * addr_width, addr_width)));
        }
        const header = data[addr];
        if (header & 0x80 != 0 or header & 0x40 == 0) return null;
        const out_width: u4 = @intCast(data[addr - 1] & 0xF);
        if (out_width == 0) return out;
        return out + readUint(data, addr - 2 - out_width, out_width);
    }

    /// Every key the automaton accepts, in order. `automaton` is a pointer to any type with:
    ///
    ///     State                               the state type
    ///     start()                  State      the state before any byte
    ///     accept(State, u8)        State      the state after one more byte
    ///     isMatch(State)           bool       whether the bytes so far are accepted
    ///     canMatch(State)          bool       false once no continuation can be accepted
    pub fn search(self: *const Fst, automaton: anytype) Stream(@TypeOf(automaton)) {
        return Stream(@TypeOf(automaton)).init(self, automaton);
    }

    /// Every key, in order.
    pub fn iterator(self: *const Fst) Stream(*const Always) {
        return self.search(&always);
    }
};

/// Accepts every key.
pub const Always = struct {
    pub const State = void;
    pub fn start(_: *const Always) State {}
    pub fn accept(_: *const Always, _: State, _: u8) State {}
    pub fn isMatch(_: *const Always, _: State) bool {
        return true;
    }
    pub fn canMatch(_: *const Always, _: State) bool {
        return true;
    }
};
const always = Always{};

/// Accepts every key that starts with `prefix`.
pub const Prefix = struct {
    prefix: []const u8,

    /// Bytes of the prefix matched so far, or `dead`.
    pub const State = usize;
    const dead = std.math.maxInt(usize);

    pub fn start(_: *const Prefix) State {
        return 0;
    }
    pub fn accept(self: *const Prefix, state: State, byte: u8) State {
        if (state == dead or state >= self.prefix.len) return state;
        return if (self.prefix[state] == byte) state + 1 else dead;
    }
    pub fn isMatch(self: *const Prefix, state: State) bool {
        return state != dead and state >= self.prefix.len;
    }
    pub fn canMatch(_: *const Prefix, state: State) bool {
        return state != dead;
    }
    pub fn requiredByte(self: *const Prefix, state: State) ?u8 {
        return if (state < self.prefix.len) self.prefix[state] else null;
    }
};

/// Accepts every key that contains `needle` as a contiguous substring (KMP automaton).
pub const Substring = struct {
    needle: []const u8,
    lps: [max_key_len]u8 = @splat(0),

    pub const State = usize;

    pub fn init(needle: []const u8) Substring {
        var self = Substring{ .needle = needle };
        if (needle.len > 1 and needle.len <= max_key_len) {
            var k: usize = 0;
            for (1..needle.len) |i| {
                while (k > 0 and needle[k] != needle[i]) k = self.lps[k - 1];
                if (needle[k] == needle[i]) k += 1;
                self.lps[i] = @intCast(k);
            }
        }
        return self;
    }

    pub fn start(_: *const Substring) State {
        return 0;
    }

    pub fn accept(self: *const Substring, state: State, byte: u8) State {
        if (state >= self.needle.len) return self.needle.len;
        var k = state;
        while (k > 0 and self.needle[k] != byte) k = self.lps[k - 1];
        if (self.needle[k] == byte) k += 1;
        return k;
    }

    pub fn isMatch(self: *const Substring, state: State) bool {
        return state >= self.needle.len;
    }

    pub fn canMatch(_: *const Substring, _: State) bool {
        return true;
    }

    /// Once the substring has matched, every continuation in the FST subtree matches.
    pub inline fn matchesAll(self: *const Substring, state: State) bool {
        return state >= self.needle.len;
    }
};

/// Accepts every key matching a glob pattern (`*` matches 0+ bytes, `?` matches any 1 byte).
/// Uses a bit-parallel 64-state NFA with collapsed consecutive `*` so epsilon closure is 1 op.
pub const Wildcard = struct {
    pattern: [max_pattern_len]u8 = undefined,
    len: u6 = 0,
    star_mask: u64 = 0,
    qmark_mask: u64 = 0,
    char_masks: [256]u64 = @splat(0),
    accept_bit: u64 = 1,
    trailing_star_bit: u64 = 0,

    pub const max_pattern_len = 63;
    pub const State = u64;

    pub fn init(raw: []const u8) ?Wildcard {
        var self = Wildcard{};
        var len: usize = 0;
        for (raw) |b| {
            if (b == '*' and len > 0 and self.pattern[len - 1] == '*') continue;
            if (len >= max_pattern_len) return null;
            self.pattern[len] = b;
            const bit: u64 = @as(u64, 1) << @intCast(len);
            if (b == '*') {
                self.star_mask |= bit;
            } else if (b == '?') {
                self.qmark_mask |= bit;
            } else {
                self.char_masks[b] |= bit;
            }
            len += 1;
        }
        self.len = @intCast(len);
        self.accept_bit = @as(u64, 1) << self.len;
        if (len > 0 and self.pattern[len - 1] == '*') {
            self.trailing_star_bit = @as(u64, 1) << @intCast(len - 1);
        }
        return self;
    }

    pub fn start(self: *const Wildcard) State {
        var s: u64 = 1;
        s |= (s & self.star_mask) << 1;
        return s;
    }

    pub inline fn accept(self: *const Wildcard, state: State, byte: u8) State {
        var next = (state & self.star_mask) | ((state & (self.qmark_mask | self.char_masks[byte])) << 1);
        next |= (next & self.star_mask) << 1;
        return next;
    }

    pub inline fn isMatch(self: *const Wildcard, state: State) bool {
        return (state & self.accept_bit) != 0;
    }

    pub inline fn canMatch(_: *const Wildcard, state: State) bool {
        return state != 0;
    }

    pub inline fn matchesAll(self: *const Wildcard, state: State) bool {
        return self.trailing_star_bit != 0 and (state & self.trailing_star_bit) != 0;
    }

    pub inline fn requiredByte(self: *const Wildcard, state: State) ?u8 {
        if (state == 0 or (state & (state - 1)) != 0) return null;
        if ((state & (self.star_mask | self.qmark_mask | self.accept_bit)) != 0) return null;
        return self.pattern[@ctz(state)];
    }
};

pub const Entry = struct {
    /// The key: valid until the next call to `next`.
    key: []const u8,
    value: u64,
};

pub fn Stream(comptime AutomatonPtr: type) type {
    const Automaton = @typeInfo(AutomatonPtr).pointer.child;
    return struct {
        fst: *const Fst,
        automaton: AutomatonPtr,
        frames: [max_key_len + 1]Frame = undefined,
        depth: usize = 0,
        key: [max_key_len]u8 = undefined,
        started: bool = false,
        last_state: Automaton.State = undefined,

        const Self = @This();
        const Frame = struct {
            node: Node,
            next: u16,
            key_len: u16,
            out: u64,
            state: Automaton.State,
        };

        fn init(fst: *const Fst, automaton: AutomatonPtr) Self {
            return .{ .fst = fst, .automaton = automaton };
        }

        /// Automaton state for the entry most recently returned by `next()`.
        pub inline fn currentState(self: *const Self) Automaton.State {
            return self.last_state;
        }

        pub fn next(self: *Self) ?Entry {
            const data = self.fst.data;
            if (!self.started) {
                self.started = true;
                var state = self.automaton.start();
                if (!self.automaton.canMatch(state)) return null;
                var node = self.fst.node(self.fst.root);
                var out: u64 = 0;
                // Prefix fast seek: jump directly to the prefix's subtree root once.
                if (Automaton == Prefix) {
                    const p = self.automaton.prefix;
                    if (p.len > max_key_len) return null;
                    for (p, 0..) |byte, i| {
                        const t = node.find(data, byte) orelse return null;
                        self.key[i] = byte;
                        out += t.out;
                        node = self.fst.node(t.target);
                        state += 1;
                    }
                    self.frames[0] = .{ .node = node, .next = 0, .key_len = @intCast(p.len), .out = out, .state = state };
                    self.depth = 1;
                    if (node.final) {
                        self.last_state = state;
                        return .{ .key = self.key[0..p.len], .value = out + node.final_out };
                    }
                } else {
                    self.frames[0] = .{ .node = node, .next = 0, .key_len = 0, .out = 0, .state = state };
                    self.depth = 1;
                    if (node.final and self.automaton.isMatch(state)) {
                        self.last_state = state;
                        return .{ .key = self.key[0..0], .value = node.final_out };
                    }
                }
            }
            if (Automaton == Prefix) {
                // Tight subtree DFS with zero automaton calls, leaf fast-return, and chain collapse.
                while (self.depth > 0) {
                    const frame = &self.frames[self.depth - 1];
                    if (frame.next >= frame.node.count or frame.key_len >= max_key_len) {
                        self.depth -= 1;
                        continue;
                    }
                    const t = frame.node.at(data, frame.next);
                    frame.next += 1;
                    var key_len: usize = frame.key_len;
                    self.key[key_len] = t.label;
                    key_len += 1;
                    var out = frame.out + t.out;
                    var child = Node.read(data, t.target);
                    // Collapse non-final single-child chains inline without pushing stack frames.
                    while (!child.final and child.count == 1 and key_len < max_key_len) {
                        const ct = child.at(data, 0);
                        self.key[key_len] = ct.label;
                        key_len += 1;
                        out += ct.out;
                        child = Node.read(data, ct.target);
                    }
                    if (child.count == 0) {
                        if (child.final) {
                            self.last_state = frame.state;
                            return .{ .key = self.key[0..key_len], .value = out + child.final_out };
                        }
                        continue;
                    }
                    self.frames[self.depth] = .{ .node = child, .next = 0, .key_len = @intCast(key_len), .out = out, .state = frame.state };
                    self.depth += 1;
                    if (child.final) {
                        self.last_state = frame.state;
                        return .{ .key = self.key[0..key_len], .value = out + child.final_out };
                    }
                }
                return null;
            }
            while (self.depth > 0) {
                const frame = &self.frames[self.depth - 1];
                if (frame.next >= frame.node.count or frame.key_len >= max_key_len) {
                    self.depth -= 1;
                    continue;
                }
                // Subtree bypass: when the automaton guarantees every descendant matches (e.g.
                // Levenshtein prefix mode once distance <= max), skip `accept()` for the subtree!
                if (comptime @hasDecl(Automaton, "matchesAll")) {
                    if (self.automaton.matchesAll(frame.state)) {
                        const t = frame.node.at(data, frame.next);
                        frame.next += 1;
                        var key_len: usize = frame.key_len;
                        self.key[key_len] = t.label;
                        key_len += 1;
                        var out = frame.out + t.out;
                        var child = Node.read(data, t.target);
                        while (!child.final and child.count == 1 and key_len < max_key_len) {
                            const ct = child.at(data, 0);
                            self.key[key_len] = ct.label;
                            key_len += 1;
                            out += ct.out;
                            child = Node.read(data, ct.target);
                        }
                        if (child.count == 0) {
                            if (child.final) {
                                self.last_state = frame.state;
                                return .{ .key = self.key[0..key_len], .value = out + child.final_out };
                            }
                            continue;
                        }
                        self.frames[self.depth] = .{ .node = child, .next = 0, .key_len = @intCast(key_len), .out = out, .state = frame.state };
                        self.depth += 1;
                        if (child.final) {
                            self.last_state = frame.state;
                            return .{ .key = self.key[0..key_len], .value = out + child.final_out };
                        }
                        continue;
                    }
                }
                if (comptime @hasDecl(Automaton, "requiredByte")) {
                    if (self.automaton.requiredByte(frame.state)) |req| {
                        frame.next = frame.node.count;
                        const t = frame.node.find(data, req) orelse {
                            self.depth -= 1;
                            continue;
                        };
                        const state = self.automaton.accept(frame.state, t.label);
                        if (!self.automaton.canMatch(state)) {
                            self.depth -= 1;
                            continue;
                        }
                        const key_len: usize = frame.key_len;
                        self.key[key_len] = t.label;
                        const next_len = key_len + 1;
                        const out = frame.out + t.out;
                        const child = Node.read(data, t.target);
                        if (child.count == 0) {
                            if (child.final and self.automaton.isMatch(state)) {
                                self.last_state = state;
                                return .{ .key = self.key[0..next_len], .value = out + child.final_out };
                            }
                            continue;
                        }
                        self.frames[self.depth] = .{ .node = child, .next = 0, .key_len = @intCast(next_len), .out = out, .state = state };
                        self.depth += 1;
                        if (child.final and self.automaton.isMatch(state)) {
                            self.last_state = state;
                            return .{ .key = self.key[0..next_len], .value = out + child.final_out };
                        }
                        continue;
                    }
                }
                const idx = frame.next;
                frame.next += 1;
                const label = data[frame.node.labels + idx];
                const state = self.automaton.accept(frame.state, label);
                if (!self.automaton.canMatch(state)) continue;

                const t = frame.node.at(data, idx);
                const key_len: usize = frame.key_len;
                self.key[key_len] = label;
                const next_len = key_len + 1;
                const out = frame.out + t.out;
                const child = Node.read(data, t.target);
                if (child.count == 0) {
                    if (child.final and self.automaton.isMatch(state)) {
                        self.last_state = state;
                        return .{ .key = self.key[0..next_len], .value = out + child.final_out };
                    }
                    continue;
                }
                self.frames[self.depth] = .{ .node = child, .next = 0, .key_len = @intCast(next_len), .out = out, .state = state };
                self.depth += 1;
                if (child.final and self.automaton.isMatch(state)) {
                    self.last_state = state;
                    return .{ .key = self.key[0..next_len], .value = out + child.final_out };
                }
            }
            return null;
        }
    };
}

/// Builds a transducer from keys added in sorted order.
pub const Builder = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    /// The path of the last key: `nodes[0]` is the root, `nodes[i + 1]` is reached from
    /// `nodes[i]` by its pending transition. Entries past `depth` are kept for their buffers.
    nodes: std.ArrayList(Pending) = .empty,
    depth: usize = 0,
    last_key: [max_key_len]u8 = undefined,
    last_len: usize = 0,
    count: u64 = 0,
    registry: []u64,

    const Pending = struct {
        final: bool = false,
        final_out: u64 = 0,
        /// Transitions whose targets are already written.
        trans: std.ArrayList(Transition) = .empty,
        /// The transition to the next node on the path, which is not written yet.
        has_last: bool = false,
        last_label: u8 = 0,
        last_out: u64 = 0,
    };

    /// Finished nodes are remembered in a table of `registry_cells` cells with two slots each,
    /// so equal subtrees are written once. A larger table finds more of them.
    const registry_slots = 2;

    pub const Options = struct {
        registry_cells: usize = 1 << 16,
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !Builder {
        const registry = try allocator.alloc(u64, options.registry_cells * registry_slots);
        @memset(registry, 0);
        var builder = Builder{ .allocator = allocator, .registry = registry };
        errdefer builder.deinit();
        try builder.push();
        return builder;
    }

    pub fn deinit(self: *Builder) void {
        for (self.nodes.items) |*pending| pending.trans.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.out.deinit(self.allocator);
        self.allocator.free(self.registry);
        self.* = undefined;
    }

    fn push(self: *Builder) !void {
        if (self.depth == self.nodes.items.len) {
            try self.nodes.append(self.allocator, .{});
        } else {
            const pending = &self.nodes.items[self.depth];
            pending.trans.clearRetainingCapacity();
            pending.final = false;
            pending.final_out = 0;
            pending.has_last = false;
        }
        self.depth += 1;
    }

    /// Adds a key. Keys must arrive in strictly increasing byte order.
    pub fn insert(self: *Builder, key: []const u8, value: u64) !void {
        if (key.len > max_key_len) return error.KeyTooLong;
        const last = self.last_key[0..self.last_len];
        const shared = @min(last.len, key.len);
        var prefix: usize = 0;
        while (prefix < shared and last[prefix] == key[prefix]) prefix += 1;
        if (self.count > 0) {
            if (prefix == shared) {
                if (last.len >= key.len) return error.KeyOutOfOrder;
            } else if (last[prefix] >= key[prefix]) {
                return error.KeyOutOfOrder;
            }
        }

        // Along the shared prefix, keep on each transition only the output both keys agree on,
        // and push what the earlier keys had beyond that one node down.
        var remaining = value;
        for (0..prefix) |i| {
            const pending = &self.nodes.items[i];
            const common = @min(pending.last_out, remaining);
            const excess = pending.last_out - common;
            if (excess != 0) {
                pending.last_out = common;
                const child = &self.nodes.items[i + 1];
                for (child.trans.items) |*t| t.out += excess;
                if (child.has_last) child.last_out += excess;
                if (child.final) child.final_out += excess;
            }
            remaining -= common;
        }

        // Everything below the shared prefix belongs to earlier keys only: write it out.
        try self.freeze(prefix + 1);

        if (key.len == 0) {
            const root = &self.nodes.items[0];
            root.final = true;
            root.final_out = remaining;
        } else {
            for (key[prefix..], prefix..) |byte, i| {
                const pending = &self.nodes.items[self.depth - 1];
                pending.has_last = true;
                pending.last_label = byte;
                pending.last_out = if (i == prefix) remaining else 0;
                try self.push();
            }
            self.nodes.items[self.depth - 1].final = true;
        }

        @memcpy(self.last_key[0..key.len], key);
        self.last_len = key.len;
        self.count += 1;
    }

    /// Writes the nodes deeper than `keep` and hooks each into its parent.
    fn freeze(self: *Builder, keep: usize) !void {
        while (self.depth > keep) {
            const addr = try self.compile(&self.nodes.items[self.depth - 1]);
            self.depth -= 1;
            const parent = &self.nodes.items[self.depth - 1];
            try parent.trans.append(self.allocator, .{ .label = parent.last_label, .out = parent.last_out, .target = addr });
            parent.has_last = false;
        }
    }

    /// Completes the transducer and returns its bytes, which the caller owns.
    pub fn finish(self: *Builder) ![]u8 {
        try self.freeze(1);
        const root = try self.compile(&self.nodes.items[0]);
        const trailer = try self.out.addManyAsSlice(self.allocator, trailer_len);
        std.mem.writeInt(u64, trailer[0..8], root, .little);
        std.mem.writeInt(u64, trailer[8..16], self.count, .little);
        std.mem.writeInt(u32, trailer[16..20], magic, .little);
        return self.out.toOwnedSlice(self.allocator);
    }

    fn hashNode(pending: *const Pending) u64 {
        var hash: u64 = 0xcbf29ce484222325;
        const prime: u64 = 0x100000001b3;
        hash = (hash ^ @intFromBool(pending.final)) *% prime;
        hash = (hash ^ pending.final_out) *% prime;
        for (pending.trans.items) |t| {
            hash = (hash ^ t.label) *% prime;
            hash = (hash ^ t.out) *% prime;
            hash = (hash ^ t.target) *% prime;
        }
        // The low bits pick the cell, so mix the high bits down into them.
        return hash ^ (hash >> 29);
    }

    fn sameNode(self: *const Builder, addr: u64, pending: *const Pending) bool {
        const existing = Node.read(self.out.items, addr);
        if (existing.final != pending.final or existing.count != pending.trans.items.len) return false;
        if (existing.final and existing.final_out != pending.final_out) return false;
        for (pending.trans.items, 0..) |t, i| {
            const other = existing.at(self.out.items, i);
            if (other.label != t.label or other.out != t.out or other.target != t.target) return false;
        }
        return true;
    }

    /// Writes a node, or finds an identical one already written, and returns its address.
    fn compile(self: *Builder, pending: *const Pending) !u64 {
        const cells = self.registry.len / registry_slots;
        const h = hashNode(pending);
        const idx = if (cells & (cells - 1) == 0) h & (cells - 1) else h % cells;
        const cell = self.registry[idx * registry_slots ..][0..registry_slots];
        // Slots hold address + 1, so 0 means empty. The most recent hit stays in front.
        for (cell, 0..) |slot, i| {
            if (slot != 0 and self.sameNode(slot - 1, pending)) {
                std.mem.swap(u64, &cell[0], &cell[i]);
                return slot - 1;
            }
        }
        const addr = try self.write(pending);
        cell[1] = cell[0];
        cell[0] = addr + 1;
        return addr;
    }

    fn write(self: *Builder, pending: *const Pending) !u64 {
        const trans = pending.trans.items;
        const start = self.out.items.len;

        if (!pending.final and trans.len == 1) {
            const t = trans[0];
            if (t.out == 0 and start > 0 and t.target == start - 1) {
                try self.out.appendSlice(self.allocator, &.{ t.label, 0xC0 });
                return self.out.items.len - 1;
            }
            const addr_width = @max(1, bytesFor(start - t.target));
            const out_width = bytesFor(t.out);
            if (out_width <= 7) {
                const bytes = try self.out.addManyAsSlice(self.allocator, @as(usize, out_width) + addr_width + 2);
                appendUint(bytes, t.out, out_width);
                appendUint(bytes[out_width..], start - t.target, addr_width);
                bytes[bytes.len - 2] = t.label;
                bytes[bytes.len - 1] = 0x80 | (@as(u8, addr_width - 1) << 3) | out_width;
                return self.out.items.len - 1;
            }
        }

        var widest_target: u64 = 0;
        var widest_out: u64 = if (pending.final) pending.final_out else 0;
        for (trans) |t| {
            widest_target = @max(widest_target, start - t.target);
            widest_out = @max(widest_out, t.out);
        }
        const addr_width = @max(1, bytesFor(widest_target));
        const out_width = bytesFor(widest_out);
        const n = trans.len;
        const size = n * (1 + @as(usize, addr_width) + out_width) + (if (pending.final) @as(usize, out_width) else 0) + 3;
        const bytes = try self.out.addManyAsSlice(self.allocator, size);
        var pos: usize = 0;
        for (trans) |t| {
            bytes[pos] = t.label;
            pos += 1;
        }
        for (trans) |t| {
            appendUint(bytes[pos..], start - t.target, addr_width);
            pos += addr_width;
        }
        for (trans) |t| {
            appendUint(bytes[pos..], t.out, out_width);
            pos += out_width;
        }
        if (pending.final) {
            appendUint(bytes[pos..], pending.final_out, out_width);
            pos += out_width;
        }
        bytes[pos] = if (n == 256) 0 else @intCast(n);
        bytes[pos + 1] = (@as(u8, addr_width - 1) << 4) | out_width;
        bytes[pos + 2] = (if (pending.final) @as(u8, 0x40) else 0) | @intFromBool(n == 256);
        return self.out.items.len - 1;
    }
};

fn buildFrom(allocator: std.mem.Allocator, keys: []const []const u8, values: []const u64) ![]u8 {
    var builder = try Builder.init(allocator, .{ .registry_cells = 64 });
    defer builder.deinit();
    for (keys, values) |key, value| try builder.insert(key, value);
    return builder.finish();
}

test "get returns what was inserted" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{ "", "a", "ab", "abc", "b", "bcd", "main", "maine", "mains", "stream", "street" };
    const values = [_]u64{ 7, 1, 0, 99, 1 << 40, 5, 12, 12, 3, 1000, 1001 };
    const bytes = try buildFrom(allocator, &keys, &values);
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);

    try std.testing.expectEqual(@as(u64, keys.len), fst.len);
    for (keys, values) |key, value| try std.testing.expectEqual(@as(?u64, value), fst.get(key));
    for ([_][]const u8{ "m", "mai", "mainz", "streets", "c", "abcd", "\xff" }) |missing| {
        try std.testing.expectEqual(@as(?u64, null), fst.get(missing));
    }
}

test "an empty transducer" {
    const allocator = std.testing.allocator;
    const bytes = try buildFrom(allocator, &.{}, &.{});
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);
    try std.testing.expectEqual(@as(u64, 0), fst.len);
    try std.testing.expectEqual(@as(?u64, null), fst.get(""));
    try std.testing.expectEqual(@as(?u64, null), fst.get("a"));
    var it = fst.iterator();
    try std.testing.expect(it.next() == null);
}

test "keys must be sorted and unique" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, .{ .registry_cells = 64 });
    defer builder.deinit();
    try builder.insert("b", 1);
    try std.testing.expectError(error.KeyOutOfOrder, builder.insert("a", 2));
    try std.testing.expectError(error.KeyOutOfOrder, builder.insert("b", 2));
    var long: [max_key_len + 1]u8 = undefined;
    @memset(&long, 'z');
    try std.testing.expectError(error.KeyTooLong, builder.insert(&long, 2));
}

test "iteration is in key order" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{ "a", "ab", "abc", "b", "bcd", "main", "maine", "mains" };
    const values = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const bytes = try buildFrom(allocator, &keys, &values);
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);

    var it = fst.iterator();
    for (keys, values) |key, value| {
        const entry = it.next().?;
        try std.testing.expectEqualStrings(key, entry.key);
        try std.testing.expectEqual(value, entry.value);
    }
    try std.testing.expect(it.next() == null);
}

test "prefix search visits only the keys under the prefix" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{ "mai", "main", "maine", "mains", "mall", "street" };
    const values = [_]u64{ 1, 2, 3, 4, 5, 6 };
    const bytes = try buildFrom(allocator, &keys, &values);
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);

    const prefix = Prefix{ .prefix = "main" };
    var it = fst.search(&prefix);
    try std.testing.expectEqualStrings("main", it.next().?.key);
    try std.testing.expectEqualStrings("maine", it.next().?.key);
    const last = it.next().?;
    try std.testing.expectEqualStrings("mains", last.key);
    try std.testing.expectEqual(@as(u64, 4), last.value);
    try std.testing.expect(it.next() == null);

    const none = Prefix{ .prefix = "x" };
    var empty = fst.search(&none);
    try std.testing.expect(empty.next() == null);

    const all = Prefix{ .prefix = "" };
    var every = fst.search(&all);
    var n: usize = 0;
    while (every.next()) |_| n += 1;
    try std.testing.expectEqual(keys.len, n);
}

test "shared suffixes are stored once" {
    const allocator = std.testing.allocator;
    // 26 * 26 keys that all end in the same nine bytes.
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |key| allocator.free(key);
        keys.deinit(allocator);
    }
    var total: usize = 0;
    for ('a'..'z' + 1) |a| {
        for ('a'..'z' + 1) |b| {
            const key = try std.fmt.allocPrint(allocator, "{c}{c}ingstreet", .{ @as(u8, @intCast(a)), @as(u8, @intCast(b)) });
            try keys.append(allocator, key);
            total += key.len;
        }
    }
    var builder = try Builder.init(allocator, .{});
    defer builder.deinit();
    for (keys.items) |key| try builder.insert(key, 0);
    const bytes = try builder.finish();
    defer allocator.free(bytes);

    try std.testing.expect(bytes.len < total / 20);
    const fst = try Fst.init(bytes);
    try std.testing.expectEqual(@as(?u64, 0), fst.get("qzingstreet"));
    try std.testing.expectEqual(@as(?u64, null), fst.get("qzingstree"));
}

test "a node with 256 transitions" {
    const allocator = std.testing.allocator;
    var builder = try Builder.init(allocator, .{ .registry_cells = 64 });
    defer builder.deinit();
    for (0..256) |byte| try builder.insert(&.{@intCast(byte)}, byte * 3);
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);
    for (0..256) |byte| try std.testing.expectEqual(@as(?u64, byte * 3), fst.get(&.{@intCast(byte)}));
}

test "rejects bytes that are not a transducer" {
    try std.testing.expectError(error.InvalidFst, Fst.init("short"));
    try std.testing.expectError(error.InvalidFst, Fst.init("this is not a transducer at all, sorry"));
}

test "wildcard automaton matches * and ? patterns over FST" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{ "bat", "car", "cat", "coat", "cot", "cut", "database", "date", "dog" };
    const values = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const bytes = try buildFrom(allocator, &keys, &values);
    defer allocator.free(bytes);
    const fst = try Fst.init(bytes);

    // `c?t` -> cat, cot, cut
    const q1 = Wildcard.init("c?t").?;
    var s1 = fst.search(&q1);
    try std.testing.expectEqualStrings("cat", s1.next().?.key);
    try std.testing.expectEqualStrings("cot", s1.next().?.key);
    try std.testing.expectEqualStrings("cut", s1.next().?.key);
    try std.testing.expect(s1.next() == null);

    // `c*t` -> cat, coat, cot, cut
    const q2 = Wildcard.init("c*t").?;
    var s2 = fst.search(&q2);
    try std.testing.expectEqualStrings("cat", s2.next().?.key);
    try std.testing.expectEqualStrings("coat", s2.next().?.key);
    try std.testing.expectEqualStrings("cot", s2.next().?.key);
    try std.testing.expectEqualStrings("cut", s2.next().?.key);
    try std.testing.expect(s2.next() == null);

    // `*at*` -> bat, cat, coat, database, date
    const q3 = Wildcard.init("*at*").?;
    var s3 = fst.search(&q3);
    try std.testing.expectEqualStrings("bat", s3.next().?.key);
    try std.testing.expectEqualStrings("cat", s3.next().?.key);
    try std.testing.expectEqualStrings("coat", s3.next().?.key);
    try std.testing.expectEqualStrings("database", s3.next().?.key);
    try std.testing.expectEqualStrings("date", s3.next().?.key);
    try std.testing.expect(s3.next() == null);

    // Collapsed `**` behaves identically to `*`
    const q4 = Wildcard.init("da**e").?;
    var s4 = fst.search(&q4);
    try std.testing.expectEqualStrings("database", s4.next().?.key);
    try std.testing.expectEqualStrings("date", s4.next().?.key);
    try std.testing.expect(s4.next() == null);
}
